# app/controllers/api/cash_out_controller.rb
# Revisión Cash Out — tablero diario de revisión de retiros por jornada.
#
# Una fila por RETIRO (DaviplataCashOut). Combina (QueriesService::Q_CASH_OUT):
#   - Retiros dentro de la ventana (jornada o rango custom).
#   - Pre-filtro maestro por tipo + antigüedad del usuario:
#       Pasajero <1 mes  → BLOQUEAR        Piloto <1 mes → MANUAL
#       Pasajero ≥1 mes  → REVISAR ORIGEN  Piloto ≥1 mes → aplicar reglas
#       bloqueado (expulsado/suspendido) retirando → ALERTA
#   - Las 7 reglas de detección (señales) por usuario.
#   → decisión priorizada por riesgo.
#
# Jornadas (hora Bogotá, UTC-5):
#   - Bolsa Mañana (grande): último día hábil 12:00:01 → hoy 08:00 (salta finde+festivos CO).
#   - Bolsa Tarde:           hoy 08:00:01 → hoy 12:00.
#   Las ventanas encajan sin huecos: todo retiro cae en exactamente una bolsa.
#
# Filtros (params): ref (consecutivo/id_tx), user (passenger_id/nombre),
#   solo_alertas (excluye "OK"), orden (fecha|nombre|monto|consecutivo|riesgo),
#   desde+hasta (rango custom de fecha/hora que reemplaza la jornada).
#
# Acceso restringido: roles admin, monitoreo, financiero.
require "csv"
require "tempfile"
require "time"

module Api
  class CashOutController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze

    # Festivos Colombia 2026 (Ley Emiliani). ⚠️ Actualizar cada año.
    FESTIVOS_CO = %w[
      2026-01-01 2026-01-12 2026-03-23 2026-04-02 2026-04-03 2026-05-01
      2026-05-18 2026-06-08 2026-06-15 2026-06-29 2026-07-20 2026-08-07
      2026-08-17 2026-10-12 2026-11-02 2026-11-16 2026-12-08 2026-12-25
    ].freeze

    # Mapa orden (whitelist → fragmento ORDER BY). Evita inyección.
    ORDENES = {
      "fecha"       => "fecha DESC",
      "nombre"      => "nombre ASC",
      "monto"       => "monto_retiro DESC",
      "consecutivo" => "toUInt64OrZero(consecutivo) DESC",
      "riesgo"      => "n_reglas DESC, monto_retiro DESC",
    }.freeze

    # Persistencia de revisiones (patrón cronograma: tabla CH + ReplacingMergeTree,
    # INSERT = upsert, FINAL = última versión por id_tx). Se crea sola en el primer
    # uso (lazy); si el usuario del portal no tiene permiso CREATE, correr el DDL a mano.
    TABLA_REVISIONES = "picapmongoprod.cash_out_revisiones".freeze
    DDL_REVISIONES = <<~SQL.freeze
      CREATE TABLE IF NOT EXISTS #{TABLA_REVISIONES} (
        id_tx String, consecutivo String, account_id String, passenger_id String,
        nombre String, monto_retiro Float64, reglas String,
        decision String, nota String, revisado_por String, revisado_en DateTime
      ) ENGINE = ReplacingMergeTree(revisado_en) ORDER BY id_tx
    SQL
    DECISIONES_REVISION = %w[sin_novedad con_novedad].freeze

    # Informe de gerencia (Excel). Se arma en un thread y se descarga después
    # con ?download=1&job_id=… (mismo patrón que Consolidado Cash Out).
    @@informe_jobs       = {}
    @@informe_jobs_mutex = Mutex.new
    INFORME_JOB_TTL_SEC  = 1_800

    # GET /api/cash_out
    #   bolsa=manana|tarde  |  desde=&hasta= (rango custom 'YYYY-MM-DD HH:MM:SS')
    #   ref= user= solo_alertas=1 orden=fecha|nombre|monto|consecutivo|riesgo
    def index
      d = cargar_datos

      render json: limpiar({
        ok:           true,
        bolsa:        d[:bolsa],
        ventana:      { desde: d[:desde], hasta: d[:hasta] },
        total:        d[:filas].size,
        estadisticas: d[:estadisticas],
        automatizacion: d[:automatizacion],
        resumen:      resumen(d[:filas]),
        filas:        d[:filas],
        # v3.3.146: hasta dónde llegó la réplica. Va acá y no en un endpoint
        # aparte para que el aviso describa SIEMPRE los datos que se están
        # mostrando, no otra consulta hecha en otro momento.
        frescura:     frescura_replica,
      })
    rescue => e
      Rails.logger.error("[CashOutController#index] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # POST /api/cash_out/enviar_email
    # Body: { email|to (string|array), cc?, bcc?, asunto?, mensaje?,
    #         bolsa|desde+hasta, ref?, user?, solo_alertas?, orden? }
    # Reúsa los mismos filtros que index. Envío async (patrón MoviiRed) → 202.
    def enviar_email
      to_list  = BackgroundMailerHelper.parse_email_list(params[:email] || params[:to])
      cc_list  = BackgroundMailerHelper.parse_email_list(params[:cc])
      bcc_list = BackgroundMailerHelper.parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      usuario  = current_usuario.to_s

      if to_list.empty?
        return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request)
      end

      _validos, invalidos = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      if invalidos.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalidos.join(', ')}" }, status: :bad_request)
      end

      # Capturar los datos de la ventana ANTES del thread (params no viven en el thread).
      req = filtros_request

      BackgroundMailerHelper.run("CashOut") do
        d        = cargar_datos(req)
        csv_bytes = construir_csv(d[:filas])
        filename  = "Picap_CashOut_#{d[:bolsa]}_#{d[:desde].to_s.tr(' :', '__')}_#{d[:hasta].to_s.tr(' :', '__')}.csv"
        subject_default = "Revisión Cash Out · #{d[:bolsa]} · #{d[:desde]} → #{d[:hasta]} (#{d[:filas].size} retiros)"
        html = construir_html_email(d, mensaje, usuario)
        ResendMailerService.send_email(
          to:                  to_list,
          cc:                  cc_list,
          bcc:                 bcc_list,
          subject:             asunto.empty? ? subject_default : asunto,
          html:                html,
          attachment_bytes:    csv_bytes,
          attachment_filename: filename,
        )
      end

      render json: {
        ok:            true,
        queued:        true,
        destinatarios: to_list,
        cc:            cc_list,
        bcc:           bcc_list,
        mensaje:       "Reporte en proceso. El email con el CSV adjunto llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[CashOutController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/cash_out/revisar
    # Body: { id_tx, decision (sin_novedad|con_novedad), nota?, + snapshot:
    #         consecutivo, account_id, passenger_id, nombre, monto_retiro, reglas }
    # Guarda la revisión de un retiro. Alimenta la black/white list por pasajero.
    def revisar
      id_tx    = params[:id_tx].to_s.strip
      decision = params[:decision].to_s.strip.downcase
      if id_tx.empty?
        return render(json: { ok: false, error: "Falta id_tx." }, status: :bad_request)
      end
      unless DECISIONES_REVISION.include?(decision)
        return render(json: { ok: false, error: "decision debe ser sin_novedad o con_novedad." }, status: :bad_request)
      end

      esc  = ->(v) { QueriesService.lit(v) }
      monto = params[:monto_retiro].to_f
      asegurar_tabla_revisiones!
      ch.query(<<~SQL)
        INSERT INTO #{TABLA_REVISIONES}
          (id_tx, consecutivo, account_id, passenger_id, nombre, monto_retiro,
           reglas, decision, nota, revisado_por, revisado_en)
        VALUES
          ('#{esc.(id_tx)}', '#{esc.(params[:consecutivo])}', '#{esc.(params[:account_id])}',
           '#{esc.(params[:passenger_id])}', '#{esc.(params[:nombre])}', #{monto},
           '#{esc.(params[:reglas])}', '#{decision}', '#{esc.(params[:nota].to_s[0, 1000])}',
           '#{esc.(current_usuario)}', now())
      SQL

      render json: {
        ok:       true,
        id_tx:    id_tx,
        decision: decision,
        revision: { decision: decision, nota: params[:nota].to_s[0, 1000],
                    por: current_usuario.to_s, en: Time.now.getlocal("-05:00").strftime("%Y-%m-%d %H:%M") },
      }
    rescue => e
      Rails.logger.error("[CashOutController#revisar] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_error_tabla(e) }, status: :internal_server_error
    end

    # GET /api/cash_out/listas?tipo=blacklist|whitelist&q=texto
    # Black/white list agregada por pasajero (derivada de las revisiones).
    #   blacklist = ≥1 retiro "Con Novedad" (última por retiro).
    #   whitelist = revisado y todo "Sin Novedad" (pasó las revisiones).
    def listas
      tipo = params[:tipo].to_s.strip.downcase
      q    = params[:q].to_s.strip
      esc  = ->(v) { QueriesService.lit(v) }

      having_tipo = case tipo
                    when "blacklist" then "AND lista = 'blacklist'"
                    when "whitelist" then "AND lista = 'whitelist'"
                    else ""
                    end
      having_q = q.length >= 1 ? "AND (passenger_id ILIKE '%#{esc.(q)}%' OR nombre ILIKE '%#{esc.(q)}%')" : ""

      sql = <<~SQL
        SELECT passenger_id, nombre, n_con, n_sin, lista, ultima, ultimo_revisor, monto_total, observaciones
        FROM (
          SELECT passenger_id,
                 any(nombre)                                        AS nombre,
                 countIf(decision = 'con_novedad')                  AS n_con,
                 countIf(decision = 'sin_novedad')                  AS n_sin,
                 if(countIf(decision = 'con_novedad') > 0, 'blacklist', 'whitelist') AS lista,
                 formatDateTime(toTimeZone(max(revisado_en), 'America/Bogota'), '%Y-%m-%d %H:%i') AS ultima,
                 argMax(revisado_por, revisado_en)                  AS ultimo_revisor,
                 round(sum(monto_retiro))                           AS monto_total,
                 -- Detalle de cada revisión que dejó una observación (nota no vacía).
                 -- Tupla: (nota, decision, revisor, fecha_bogota, monto, id_tx, consecutivo)
                 arrayFilter(x -> x.1 != '',
                   groupArray((
                     ifNull(nota, ''),
                     decision,
                     revisado_por,
                     formatDateTime(toTimeZone(revisado_en, 'America/Bogota'), '%Y-%m-%d %H:%i'),
                     round(monto_retiro),
                     id_tx,
                     consecutivo
                   ))
                 )                                                  AS observaciones
          FROM #{TABLA_REVISIONES} FINAL
          WHERE passenger_id != ''
          GROUP BY passenger_id
        )
        WHERE 1=1 #{having_tipo} #{having_q}
        ORDER BY lista ASC, ultima DESC
        LIMIT 2000
      SQL
      filas = begin
        ch.query(sql).map { |r| limpiar(normalizar_observaciones(r)) }
      rescue => e
        Rails.logger.warn("[CashOutController#listas] #{e.message}")
        []
      end

      render json: {
        ok: true,
        total: filas.size,
        blacklist: filas.count { |f| f["lista"] == "blacklist" },
        whitelist: filas.count { |f| f["lista"] == "whitelist" },
        filas: filas,
      }
    rescue => e
      Rails.logger.error("[CashOutController#listas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/cash_out/vision_general?desde=&hasta=
    # De TODOS los usuarios distintos que han pedido cash out en COP, cuántos ya
    # retiran solos vs cuántos siguen en revisión manual, desglosado por tipo
    # (Piloto/Pasajero/Empleado/Compañía). Cuenta USUARIOS, no retiros.
    #   Automático/Manual = misma lógica del motor Q_CASH_OUT a nivel de usuario
    #   (Piloto ≥30d = auto; Pasajero = auto solo si whitelist; Empleado/Compañía
    #   = auto salvo bloqueo/blacklist), SIN el eje de alertas por inflows (ese va
    #   retiro por retiro en el tablero). Ver Q_CASH_OUT_VISION_GENERAL.
    # Siempre EXCLUYE usuarios expulsados (la query filtra expelled != true).
    # Sin desde/hasta = histórico completo. Con rango = usuarios que retiraron en
    # ese período (el front abre por defecto en el último mes). Cambia lento →
    # cache 30 min por rango. Query pesada → timeout alto.
    ORDEN_TIPOS = %w[Piloto Pasajero Empleado Compañía].freeze

    def vision_general
      desde = params[:desde].to_s.strip
      hasta = params[:hasta].to_s.strip
      # Solo se aceptan fechas YYYY-MM-DD (evita inyección); si falta una, histórico.
      rango_ok = desde =~ /\A\d{4}-\d{2}-\d{2}\z/ && hasta =~ /\A\d{4}-\d{2}-\d{2}\z/
      filtro_fecha = rango_ok ?
        "AND created_at BETWEEN toDateTime('#{desde} 00:00:00','America/Bogota') " \
        "AND toDateTime('#{hasta} 23:59:59','America/Bogota')" : ""
      cache_key = "cash_out_vision_general_v4|#{rango_ok ? "#{desde}_#{hasta}" : 'todo'}"

      payload = Rails.cache.fetch(cache_key, expires_in: 30.minutes) do
        sql = QueriesService.format(QueriesService::Q_CASH_OUT_VISION_GENERAL, filtro_fecha: filtro_fecha)
        filas = ch.query(sql, timeout: 300)
        por_tipo = filas.each_with_object({}) do |r, h|
          h[r["tipo"].to_s] = {
            total:      r["total"].to_i,
            automatico: r["auto"].to_i,
            manual:     r["manual"].to_i,
          }
        end
        tipos = ORDEN_TIPOS.map do |t|
          b = por_tipo[t] || { total: 0, automatico: 0, manual: 0 }
          armar_bloque_usuarios(t, b)
        end
        total_g = tipos.reduce({ total: 0, automatico: 0, manual: 0 }) do |acc, t|
          { total: acc[:total] + t[:total], automatico: acc[:automatico] + t[:automatico], manual: acc[:manual] + t[:manual] }
        end
        {
          ok:          true,
          rango:       rango_ok ? { desde: desde, hasta: hasta } : nil,
          por_tipo:    tipos,
          total:       armar_bloque_usuarios("TOTAL", total_g),
          generado_en: Time.now.getlocal("-05:00").strftime("%Y-%m-%d %H:%M"),
        }
      end
      render json: limpiar(payload)
    rescue => e
      Rails.logger.error("[CashOutController#vision_general] #{e.class}: #{e.message}")
      render_error_publico(e)
    end


    # GET /api/cash_out/rechazos?id_tx=&consecutivo=&desde=&hasta=&por=rechazo|retiro
    # v3.3.173: retiros rechazados con su reembolso (modal "Rechazos").
    # Con id_tx o consecutivo busca en todo el histórico (la tabla está ordenada
    # por _id y responde en ~1 s); sin ellos usa el rango desde/hasta
    # (YYYY-MM-DD), por defecto los últimos 30 días.
    # v3.3.174: `por` elige sobre qué fecha se aplica el rango. Default
    # "rechazo" = mismo criterio que la hoja RECHAZOS del Informe Excel (antes
    # el modal filtraba por fecha del retiro y no cuadraba con el informe: el
    # retiro se pide días antes de que Daviplata lo rechace).
    # Ver Q_CASH_OUT_RECHAZOS para de dónde sale cada fecha.
    RECHAZOS_DIAS_DEFAULT = 30
    RECHAZOS_DIAS_MAX     = 366
    # Un retiro puede rechazarse bastante después de pedido: al filtrar por
    # fecha de rechazo, el scan de retiros arranca este tanto antes del rango.
    RECHAZOS_LOOKBACK_DIAS = 60

    def rechazos
      id_tx       = params[:id_tx].to_s.strip
      consecutivo = params[:consecutivo].to_s.strip
      # Solo se aceptan ids hex de Mongo y consecutivos numéricos: evita inyección
      # y un filtro raro que devolviera cualquier cosa.
      if id_tx.present? && id_tx !~ /\A[0-9a-fA-F]{1,24}\z/
        return render(json: { ok: false, error: "Id_tx inválido: debe ser el id hexadecimal de la transacción." }, status: :bad_request)
      end
      if consecutivo.present? && consecutivo !~ /\A\d{1,12}\z/
        return render(json: { ok: false, error: "Consecutivo inválido: debe ser un número." }, status: :bad_request)
      end

      hoy   = Time.now.getlocal("-05:00").to_date
      desde = params[:desde].to_s.strip
      hasta = params[:hasta].to_s.strip
      desde = (hoy - RECHAZOS_DIAS_DEFAULT).to_s unless desde =~ /\A\d{4}-\d{2}-\d{2}\z/
      hasta = hoy.to_s                           unless hasta =~ /\A\d{4}-\d{2}-\d{2}\z/
      desde, hasta = hasta, desde if desde > hasta
      if (Date.parse(hasta) - Date.parse(desde)).to_i > RECHAZOS_DIAS_MAX
        return render(json: { ok: false, error: "El rango máximo es de #{RECHAZOS_DIAS_MAX} días." }, status: :bad_request)
      end

      por_id = id_tx.present? || consecutivo.present?
      por    = params[:por].to_s == "retiro" ? "retiro" : "rechazo"
      ini    = "toDateTime('#{desde} 00:00:00','America/Bogota')"
      fin    = "toDateTime('#{hasta} 23:59:59','America/Bogota')"
      filtro_final = ""
      filtro = if por_id
                 f = []
                 # 24 caracteres = id completo → igualdad (usa la clave de orden);
                 # menos → búsqueda parcial.
                 f << (id_tx.length == 24 ? "AND _id = '#{id_tx.downcase}'" : "AND _id ILIKE '%#{id_tx}%'") if id_tx.present?
                 f << "AND consecutive = '#{consecutivo}'" if consecutivo.present?
                 f.join(" ")
               elsif por == "retiro"
                 "AND created_at BETWEEN #{ini} AND #{fin}"
               else
                 filtro_final = "AND #{QueriesService::RECHAZO_FECHA_SQL} BETWEEN #{ini} AND #{fin}"
                 "AND created_at BETWEEN #{ini} - INTERVAL #{RECHAZOS_LOOKBACK_DIAS} DAY AND #{fin}"
               end

      sql   = QueriesService.format(QueriesService::Q_CASH_OUT_RECHAZOS, filtro: filtro, filtro_final: filtro_final)
      filas = ch.query(sql, timeout: 120).map do |r|
        {
          "id_tx"           => r["id_tx"].to_s,
          "consecutivo"     => r["consecutivo"].to_s,
          "fecha_retiro"    => r["fecha_retiro"].to_s,
          "fecha_rechazo"   => r["fecha_rechazo"].to_s,
          "fecha_reembolso" => r["fecha_reembolso"].to_s,
          "tipo"            => r["tipo"].to_s,
          "nombre"          => r["nombre"].to_s,
          "valor_tx"        => r["valor_tx"].to_f.round,
          "motivo"          => r["motivo"].to_s,
        }
      end

      render json: limpiar({
        ok:          true,
        por_id:      por_id,
        por:         por,
        rango:      por_id ? nil : { desde: desde, hasta: hasta },
        total:       filas.size,
        valor_total: filas.sum { |f| f["valor_tx"] },
        filas:       filas,
      })
    rescue => e
      Rails.logger.error("[CashOutController#rechazos] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/cash_out/informe_async
    #   Genera el informe de gerencia (Excel) con los retiros de la ventana que
    #   se está revisando. Mismos filtros de ventana que index: bolsa=manana|tarde
    #   o desde=&hasta= (rango custom).
    #
    #   Si se pide la bolsa de la TARDE, el libro trae también la bolsa de la
    #   MAÑANA de ese mismo día (histórico del día completo en un solo archivo).
    #
    #   Arranca async y responde 202 con job_id; el archivo se baja después con
    #   ?download=1&job_id=…
    # ──────────────────────────────────────────────────────────────────────
    def informe_async
      return _descargar_informe(params[:job_id].to_s) if params[:download].to_s == "1" && params[:job_id].present?

      desde, hasta, bolsa = resolver_ventana
      job_id = SecureRandom.hex(16)
      t0 = Time.now
      @@informe_jobs_mutex.synchronize do
        @@informe_jobs[job_id] = { status: :running, t0: t0, bolsa: bolsa, desde: desde, hasta: hasta }
      end
      usuario = current_usuario.to_s
      # Con 2 réplicas el polling y la descarga caen la mitad de las veces en el
      # pod que NO armó el informe → "Job no encontrado o expirado" (2026-10-20).
      # El estado y el .xlsx se dejan también en dashboard_jobs (JobsCompartidos).
      meta = { modulo: "cash_out", kind: "informe", cache_key: "", t0: t0 }
      JobsCompartidos.registrar(job_id, **meta)

      Thread.new do
        begin
          Rails.logger.info("[CashOut informe #{job_id}] START #{bolsa} #{desde} → #{hasta}")
          informe = InformeCashOutService.generar(bolsa: bolsa, desde: desde, hasta: hasta)
          tmp = Tempfile.new(["informe_cash_out_#{job_id}_", ".xlsx"], binmode: true)
          tmp.write(informe[:bytes])
          tmp.flush
          tmp.close
          GC.start

          @@informe_jobs_mutex.synchronize do
            job = @@informe_jobs[job_id]
            job[:status]    = :done
            job[:file_path] = tmp.path
            job[:filename]  = informe[:filename]
            job[:resumen]   = informe[:resumen]
            # v3.3.142: qué trajo la hoja "Origen del Dinero", para que el
            # tablero pueda decir si el consolidado vino vacío sin abrir el libro.
            job[:consolidado] = informe[:consolidado]
            job[:t_elapsed] = Time.now - job[:t0]
            job[:size_kb]   = (File.size(tmp.path).to_f / 1024).round
          end
          Rails.logger.info("[CashOut informe #{job_id}] DONE en #{(Time.now - @@informe_jobs[job_id][:t0]).round(1)}s")
          JobsCompartidos.terminar(job_id, **meta, resultado: _informe_compartido(job_id, informe[:bytes]))
        rescue => e
          Rails.logger.error("[CashOut informe #{job_id}] #{e.class}: #{e.message}")
          Rails.logger.error(e.backtrace.first(8).join("\n"))
          @@informe_jobs_mutex.synchronize do
            @@informe_jobs[job_id][:status] = :error
            @@informe_jobs[job_id][:error]  = ApplicationController.error_publico(e)
          end
          JobsCompartidos.fallar(job_id, **meta, error: ApplicationController.error_publico(e))
        end
      end

      render json: { ok: true, async: true, status: "queued", job_id: job_id,
                     bolsa: bolsa, ventana: { desde: desde, hasta: hasta } }, status: :accepted
    rescue => e
      Rails.logger.error("[CashOutController#informe_async] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/cash_out/informe_status/:job_id
    def informe_status
      job_id = params[:job_id].to_s
      _cleanup_informe_jobs
      job = @@informe_jobs_mutex.synchronize { @@informe_jobs[job_id]&.dup } || _informe_job_de_otro_pod(job_id)
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?

      case job[:status]
      when :done
        render json: { ok: true, status: "done", listo_para_descargar: true, job_id: job_id,
                       size_kb: job[:size_kb], t_elapsed: job[:t_elapsed].to_f.round(1),
                       filename: job[:filename], resumen: job[:resumen],
                       consolidado: job[:consolidado] }
      when :error
        render json: { ok: false, error: job[:error], job_id: job_id }, status: :internal_server_error
      else
        render json: { ok: true, async: true, status: "running",
                       elapsed_sec: (Time.now - job[:t0]).round(1), job_id: job_id }, status: :accepted
      end
    end

    private

    # Normaliza un conteo de usuarios (total/automatico/manual) agregando %.
    def armar_bloque_usuarios(tipo, b)
      tot  = b[:total].to_i
      auto = b[:automatico].to_i
      man  = b[:manual].to_i
      {
        tipo:       tipo,
        total:      tot,
        automatico: auto,
        manual:     man,
        pct_auto:   tot.positive? ? (auto.to_f / tot * 100).round(1) : 0.0,
        pct_manual: tot.positive? ? (man.to_f  / tot * 100).round(1) : 0.0,
      }
    end

    # ClickHouse (JSONCompact) devuelve `observaciones` como array de tuplas
    # (array de arrays). Lo convertimos a array de hashes legibles y lo ordenamos
    # por fecha descendente (la observación más reciente primero).
    def normalizar_observaciones(row)
      raw = row["observaciones"]
      obs = Array(raw).map do |o|
        {
          "nota"        => o[0].to_s,
          "decision"    => o[1].to_s,
          "por"         => o[2].to_s,
          "en"          => o[3].to_s,
          "monto"       => o[4],
          "id_tx"       => o[5].to_s,
          "consecutivo" => o[6].to_s,
        }
      end
      row["observaciones"] = obs.sort_by { |o| o["en"] }.reverse
      row
    end

    # Intenta crear la tabla si no existe (best-effort). Si el usuario del portal no tiene
    # permiso CREATE pero la tabla ya existe (creada por Fernando), swallow el
    # error y seguimos: el INSERT funcionará igual. Si NO existe y no se puede
    # crear, el INSERT fallará con mensaje claro (mensaje_error_tabla).
    def asegurar_tabla_revisiones!
      ch.query(DDL_REVISIONES)
    rescue => e
      Rails.logger.warn("[CashOut asegurar_tabla_revisiones] no se pudo CREATE (puede ya existir): #{e.message}")
    end

    # Mensaje claro si el error es por falta de la tabla / permisos DDL.
    def mensaje_error_tabla(e)
      if e.message.to_s =~ /doesn't exist|Unknown table|not enough privileges|ACCESS_DENIED/i
        "No se pudo guardar la revisión: falta crear la tabla #{TABLA_REVISIONES}. " \
          "Pedir a Fernando ejecutar el DDL (ReplacingMergeTree, ver DDL_REVISIONES en el controller)."
      else
        ApplicationController.error_publico(e)
      end
    end

    # Agrega a cada fila su estado de revisión (revision), el estado de lista
    # del pasajero (lista) y cuántas revisiones acumula el pasajero por decisión
    # (rev_con / rev_sin, una por retiro: FINAL deja la última versión de cada
    # id_tx). Best-effort: si la tabla no existe aún, no rompe.
    def enriquecer_revisiones(filas)
      return filas if filas.empty?
      ids  = filas.map { |f| f["id_tx"] }.reject(&:empty?).uniq
      pids = filas.map { |f| f["passenger_id"] }.reject(&:empty?).uniq
      rev_map, lista_map = {}, {}
      begin
        unless ids.empty?
          in_ids = ids.map { |i| "'#{QueriesService.lit(i)}'" }.join(",")
          ch.query(<<~SQL).each { |r| rev_map[r["id_tx"]] = r }
            SELECT id_tx, decision, nota, revisado_por,
                   formatDateTime(toTimeZone(revisado_en, 'America/Bogota'), '%Y-%m-%d %H:%i') AS revisado_en
            FROM #{TABLA_REVISIONES} FINAL WHERE id_tx IN (#{in_ids})
          SQL
        end
        unless pids.empty?
          in_pids = pids.map { |i| "'#{QueriesService.lit(i)}'" }.join(",")
          ch.query(<<~SQL).each { |r| lista_map[r["passenger_id"]] = r }
            SELECT passenger_id,
                   if(countIf(decision = 'con_novedad') > 0, 'blacklist', 'whitelist') AS lista,
                   countIf(decision = 'con_novedad') AS rev_con,
                   countIf(decision = 'sin_novedad') AS rev_sin
            FROM #{TABLA_REVISIONES} FINAL WHERE passenger_id IN (#{in_pids})
            GROUP BY passenger_id
          SQL
        end
      rescue => e
        Rails.logger.warn("[CashOut enriquecer_revisiones] #{e.message}")
      end
      filas.each do |f|
        rv = rev_map[f["id_tx"]]
        f["revision"] = rv ? { "decision" => rv["decision"], "nota" => rv["nota"].to_s,
                               "por" => rv["revisado_por"].to_s, "en" => rv["revisado_en"].to_s } : nil
        lm = lista_map[f["passenger_id"]] || {}
        f["lista"]   = lm["lista"].to_s
        f["rev_con"] = lm["rev_con"].to_i   # retiros del pasajero marcados Con Novedad
        f["rev_sin"] = lm["rev_sin"].to_i   # retiros del pasajero marcados Sin Novedad
      end
      filas
    end

    # v3.3.124 — AUTOMATIZACIÓN CON BLACK/WHITE LIST.
    # Sobre la decisión base que calcula la query (gate antigüedad + tipo + las 7
    # reglas), aplica las listas consolidadas del primer mes de operación para
    # decidir qué retiros se aprueban solos y cuáles siguen en revisión manual.
    # La lista de cada pasajero ya viene resuelta por enriquecer_revisiones
    # (f["lista"] = blacklist | whitelist | '') a partir de cash_out_revisiones.
    #
    # Prioridad (de mayor a menor) — el primer criterio que aplica manda:
    #   1. Bloqueado (expulsado/suspendido)        → ALERTA (nunca se toca).
    #   2. Cuenta nueva (<1 mes)                    → manual/bloqueo SIEMPRE,
    #      independientemente de listas (jamás se aprueba sola).
    #   3. Blacklist                                → se mantiene en revisión.
    #   4. Cualquier alerta de riesgo activa        → revisión manual, aunque sea
    #      whitelist (una alerta pesa más que la lista).
    #   5. Whitelist + sin alertas + cuenta ≥1 mes  → APROBADO AUTO (puede retirar).
    #   6. Resto                                    → decisión base sin cambios.
    #
    # Solo re-decide Piloto/Pasajero; Compañía (B2B) y Empleado (nómina) conservan
    # su decisión base (tienen sus propias reglas). Marca:
    #   f["puede_retirar"] = true  → NO hay problema para que el piloto/pasajero retire.
    #   f["auto_aprobado"] = true  → lo aprobó la whitelist sin intervención manual.
    #   f["decision_base"]         → la decisión de la query, para trazabilidad.
    def aplicar_automatizacion_listas(filas)
      filas.each do |f|
        base  = f["decision"].to_s
        lista = f["lista"].to_s
        tipo  = f["tipo"].to_s
        n     = f["n_reglas"].to_i
        nueva = f["dias_antiguedad"].to_i < 30
        auto  = false

        final =
          if base.start_with?("ALERTA")                        # 1. bloqueado
            base
          elsif tipo != "Piloto" && tipo != "Pasajero"         # Compañía/Empleado: sin cambio
            base
          elsif nueva                                          # 2. cuenta nueva
            base                                               #    (BLOQUEAR/MANUAL nuevo)
          elsif lista == "blacklist"                           # 3. blacklist
            n.positive? ? "REVISAR: blacklist + alertas" : "REVISAR: en blacklist"
          elsif n.positive?                                    # 4. tiene alertas
            base                                               #    (base ya es REVISAR/…)
          elsif lista == "whitelist"                           # 5. whitelist limpia
            auto = true
            "APROBADO AUTO: whitelist — puede retirar"
          else                                                 # 6. resto
            base
          end

        f["decision_base"] = base
        f["decision"]      = final
        f["auto_aprobado"] = auto
        f["puede_retirar"] = auto || final.start_with?("OK:") || final.start_with?("APROBADO")
      end
      filas
    end

    # v3.3.146 — Qué tan atrás viene la réplica Mongo → ClickHouse.
    #
    # El pipeline corre cada 30 minutos (ver Q_FRESCURA_REPLICA), así que un
    # atraso de 0 a ~40 min es lo NORMAL y avisar ahí sería ruido puro. El
    # umbral se pone arriba de eso: pasados 45 minutos ya se saltó por lo menos
    # una corrida y la bolsa que se está revisando puede estar incompleta.
    #
    # Nunca revienta el módulo: si la sonda falla, se devuelve ok:false y el
    # tablero se dibuja igual, sin aviso. Un banner que no se puede calcular no
    # es motivo para dejar a Monitoreo sin su bolsa.
    CADENCIA_PIPELINE_MIN = 30
    UMBRAL_FRESCURA_MIN   = 45

    def frescura_replica
      r = ch.query(QueriesService::Q_FRESCURA_REPLICA, timeout: 30).first || {}
      atraso = r["atraso_min"]
      return { "ok" => false } if atraso.nil?

      atraso = atraso.to_i
      {
        "ok"            => true,
        "ultimo_batch"  => r["ultimo_batch"],
        "ahora_ch"      => r["ahora_ch"],
        "atraso_min"    => atraso,
        "atrasada"      => atraso > UMBRAL_FRESCURA_MIN,
        "umbral_min"    => UMBRAL_FRESCURA_MIN,
        "cadencia_min"  => CADENCIA_PIPELINE_MIN,
      }
    rescue => e
      Rails.logger.warn("[CashOut frescura] #{e.class}: #{e.message}")
      { "ok" => false }
    end

    # Snapshot de los params de filtro (para pasar al thread de background).
    def filtros_request
      {
        desde:        params[:desde].to_s.strip,
        hasta:        params[:hasta].to_s.strip,
        bolsa:        params[:bolsa].to_s.strip.downcase,
        ref:          params[:ref].to_s.strip,
        user:         params[:user].to_s.strip,
        solo_alertas: solo_alertas?,
        orden:        params[:orden].to_s.strip,
      }
    end

    # Corre la query maestra + stats con los filtros dados (default: params del
    # request). Devuelve { desde, hasta, bolsa, filas, estadisticas }.
    # Reusado por index (GET) y enviar_email (background thread).
    def cargar_datos(req = filtros_request)
      desde, hasta, bolsa = resolver_ventana(req)
      esc = ->(v) { QueriesService.lit(v) }

      filtro_ref     = req[:ref].to_s.length  >= 1 ? "AND (toString(r.consecutivo) ILIKE '%#{esc.(req[:ref])}%' OR r.id_tx ILIKE '%#{esc.(req[:ref])}%')" : ""
      filtro_user    = req[:user].to_s.length >= 1 ? "AND (u.passenger_id ILIKE '%#{esc.(req[:user])}%' OR u.company_id ILIKE '%#{esc.(req[:user])}%' OR u.nombre ILIKE '%#{esc.(req[:user])}%')" : ""
      # v3.3.124: "solo_alertas" ya NO se filtra en SQL. La decisión final se
      # recalcula en Ruby con las black/white list (aplicar_automatizacion_listas),
      # así que "lo que amerita revisión" = NOT puede_retirar y se filtra abajo.
      filtro_alertas = ""
      orden          = ORDENES[req[:orden].to_s] || ORDENES["riesgo"]

      sql = QueriesService.format(
        QueriesService::Q_CASH_OUT,
        desde: desde, hasta: hasta,
        filtro_ref: filtro_ref, filtro_user: filtro_user,
        filtro_alertas: filtro_alertas, orden: orden,
      )
      filas = ch.query(sql, timeout: 300).map { |r| normalizar(r) }
      enriquecer_revisiones(filas)
      aplicar_automatizacion_listas(filas)
      # % de automatización: se mide sobre TODAS las filas de la ventana (antes de
      # ocultar las que ya pasan solas con "solo_alertas"), si no el porcentaje se
      # calcularía sobre un universo recortado y daría siempre ~0% automático.
      automatizacion = calcular_automatizacion(filas)
      # solo_alertas = ocultar los retiros que ya se pueden aprobar solos.
      filas = filas.reject { |f| f["puede_retirar"] } if req[:solo_alertas]

      stats_sql = QueriesService.format(QueriesService::Q_CASH_OUT_STATS, desde: desde, hasta: hasta)
      st        = ch.query(stats_sql, timeout: 120).first || {}

      {
        desde: desde, hasta: hasta, bolsa: bolsa, filas: filas,
        automatizacion: automatizacion,
        estadisticas: {
          pilotos:         st["pilotos"].to_i,
          pasajeros:       st["pasajeros"].to_i,
          empleados:       st["empleados"].to_i,
          companias:       st["companias"].to_i,
          monto_pilotos:   st["monto_pilotos"].to_f.round(2),
          monto_pasajeros: st["monto_pasajeros"].to_f.round(2),
          monto_empleados: st["monto_empleados"].to_f.round(2),
          monto_companias: st["monto_companias"].to_f.round(2),
          n_retiros:       st["n_retiros"].to_i,
          total_bolsa:     st["total_bolsa"].to_f.round(2),
          # Lo que Trump todavía tiene en "Pendiente por enviar" (status_cd=0).
          # La bolsa de arriba es la jornada completa y no encoge con el correr
          # del día; esto es el subconjunto que aún no se ha dispersado.
          n_pendientes:    st["n_pendientes"].to_i,
          total_pendiente: st["total_pendiente"].to_f.round(2),
        },
      }
    end

    def validar_rol
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    def solo_alertas?
      %w[1 true si sí on].include?(params[:solo_alertas].to_s.strip.downcase)
    end

    # Rango custom (desde+hasta) o ventana de la jornada (bolsa).
    #
    # v3.3.147: un rango escrito a mano que COINCIDE con una jornada se resuelve
    # como esa jornada, no como "custom". Ver jornada_equivalente.
    def resolver_ventana(req = filtros_request)
      if req[:desde].to_s.length.positive? && req[:hasta].to_s.length.positive?
        desde = req[:desde].to_s.strip
        hasta = req[:hasta].to_s.strip
        if (bolsa = jornada_equivalente(desde, hasta))
          d, h = ventana_jornada(bolsa, fecha_de(hasta))
          return [d, h, bolsa]
        end
        # v3.3.170: la rama "custom" devolvía desde/hasta solo con .strip, y de
        # ahí entraban crudos a toDateTime('%{desde}') en Q_CASH_OUT. #vision_general
        # y #rechazos ya validaban; este camino se había quedado sin cubrir.
        return [QueriesService.fecha_hora!(desde, campo: "desde"),
                QueriesService.fecha_hora!(hasta, campo: "hasta"), "custom"]
      end
      bolsa = req[:bolsa].to_s.strip.downcase
      bolsa = "manana" unless %w[manana tarde].include?(bolsa)
      desde, hasta = ventana_jornada(bolsa)
      [desde, hasta, bolsa]
    end

    # ¿El rango que escribieron a mano ES una jornada? Devuelve "manana",
    # "tarde" o nil (rango custom de verdad).
    #
    # ⚠️ El <input type="datetime-local"> tiene precisión de MINUTOS: nadie
    # puede escribir el 08:00:01 con el que arranca la Bolsa Tarde, lo más cerca
    # que se llega es 08:00 u 08:01. Quien tipeaba "08:01 → 12:00" para revisar
    # la tarde caía en "custom", y el Informe Excel de custom dibuja UNA sección
    # ("RANGO REVISADO") en el bloque de la mañana y deja la Bolsa Tarde en $0
    # con el cartel de "pendiente" — encima sin la Bolsa Mañana del día, que es
    # justo lo que el informe de la tarde tiene que llevar (es la última bolsa
    # que se envía). Ver InformeCashOutService.ventanas.
    #
    # La tolerancia es de 60s a cada lado: alcanza para el redondeo del input y
    # no se come un rango custom real, que difiere en minutos u horas.
    JORNADA_TOLERANCIA_SEG = 60

    def jornada_equivalente(desde, hasta)
      fin = parse_hora_bogota(hasta)
      return nil unless fin
      dia = fin.to_date
      %w[tarde manana].find do |b|
        d, h = ventana_jornada(b, dia)
        misma_hora?(desde, d) && misma_hora?(hasta, h)
      end
    end

    def misma_hora?(a, b)
      ta = parse_hora_bogota(a)
      tb = parse_hora_bogota(b)
      return false unless ta && tb
      (ta - tb).abs <= JORNADA_TOLERANCIA_SEG
    end

    def parse_hora_bogota(s)
      Time.strptime("#{s} -05:00", "%Y-%m-%d %H:%M:%S %z")
    rescue ArgumentError, TypeError
      nil
    end

    # Día (Date) de un 'YYYY-MM-DD HH:MM:SS'.
    def fecha_de(ts)
      Date.strptime(ts.to_s[0, 10], "%Y-%m-%d")
    end

    # Ventana de la jornada (hora Bogotá, UTC-5 sin horario de verano).
    # ⚠️ Las jornadas arrancan en :00:01, NO en :01:00. Con 08:01:00 / 12:01:00
    # quedaban dos huecos de 59 segundos (08:00:01–08:00:59 y 12:00:01–12:00:59)
    # que no pertenecían a ninguna bolsa: un retiro creado ahí no aparecía en
    # ningún lado. Pasa de verdad — el 11/07/2026 hubo uno a las 12:00:59.
    # El BETWEEN de ClickHouse es inclusivo en ambos extremos y la resolución es
    # de segundos, así que [.., 12:00:00] y [12:00:01, ..] encajan sin solaparse.
    # `dia` permite pedir la ventana de una fecha pasada (la usa
    # jornada_equivalente para reconocer el rango de una jornada de ayer).
    def ventana_jornada(bolsa, dia = Time.now.getlocal("-05:00").to_date)
      if bolsa == "tarde"
        ["#{dia} 08:00:01", "#{dia} 12:00:00"]
      else # manana (bolsa grande)
        inicio = ultimo_dia_habil(dia)
        ["#{inicio} 12:00:01", "#{dia} 08:00:00"]
      end
    end

    # Último día hábil estrictamente anterior a `fecha` (salta finde + festivos).
    def ultimo_dia_habil(fecha)
      d = fecha - 1
      d -= 1 until dia_habil?(d)
      d
    end

    def dia_habil?(d)
      return false if d.saturday? || d.sunday?
      !FESTIVOS_CO.include?(d.strftime("%Y-%m-%d"))
    end

    def normalizar(r)
      {
        "consecutivo"     => r["consecutivo"].to_s,
        "id_tx"           => r["id_tx"].to_s,
        "fecha"           => r["fecha"].to_s,
        "account_id"      => r["account_id"].to_s,
        "passenger_id"    => r["passenger_id"].to_s,   # id del piloto/usuario (revisión manual)
        "company_id"      => r["company_id"].to_s,     # v3.3.118: id de la compañía (cliente B2B)
        "nombre"          => r["nombre"].to_s,
        "tipo"            => r["tipo"].to_s,
        "dias_antiguedad" => r["dias_antiguedad"].to_i,
        "monto_retiro"    => r["monto_retiro"].to_f.round(2),
        # Estado de la dispersión: 0 pendiente por enviar / 2 ya dispersado.
        # El retiro sigue en la bolsa de la jornada aunque ya se haya dispersado.
        "estado_cd"       => r["estado_cd"].to_i,
        "estado"          => r["estado"].to_s,
        "n_reglas"        => r["n_reglas"].to_i,
        "reglas"          => r["reglas"].to_s,
        "decision"        => r["decision"].to_s,
        # v3.3.124: se completan en aplicar_automatizacion_listas (post-enrich).
        "decision_base"   => r["decision"].to_s,   # decisión de la query, sin listas
        "auto_aprobado"   => false,                 # true = whitelist aprobó solo
        "puede_retirar"   => false,                 # true = no hay problema para retirar
      }
    end

    # v3.3.125 — % DE AUTOMATIZACIÓN DEL CASH OUT.
    # "Automático" = el retiro NO necesita intervención humana (f["puede_retirar"]):
    #   base OK (sin reglas disparadas) + whitelist auto-aprobada + APROBADO.
    # "Manual"     = todo lo que sigue en revisión (REVISAR / ALERTA / BLOQUEAR /
    #   cuenta nueva / blacklist…). El objetivo del módulo es que este % baje.
    # Se reporta el global y el desglose por Piloto/Pasajero (los tipos que el
    # motor re-decide; Compañía/Empleado conservan su decisión base).
    def calcular_automatizacion(filas)
      bloque = lambda do |subset|
        tot    = subset.size
        auto   = subset.count { |f| f["puede_retirar"] }
        wl     = subset.count { |f| f["auto_aprobado"] }         # whitelist lo aprobó solo
        limpio = auto - wl                                        # base OK, sin reglas
        manual = tot - auto
        {
          total:          tot,
          automatico:     auto,
          manual:         manual,
          auto_whitelist: wl,
          auto_limpio:    limpio,
          pct_auto:       tot.positive? ? (auto.to_f   / tot * 100).round(1) : 0.0,
          pct_manual:     tot.positive? ? (manual.to_f / tot * 100).round(1) : 0.0,
          monto_auto:     subset.select { |f| f["puede_retirar"] }.sum { |f| f["monto_retiro"].to_f }.round(2),
          monto_manual:   subset.reject { |f| f["puede_retirar"] }.sum { |f| f["monto_retiro"].to_f }.round(2),
        }
      end
      {
        global:    bloque.call(filas),
        pilotos:   bloque.call(filas.select { |f| f["tipo"] == "Piloto" }),
        pasajeros: bloque.call(filas.select { |f| f["tipo"] == "Pasajero" }),
        empleados: bloque.call(filas.select { |f| f["tipo"] == "Empleado" }),
        companias: bloque.call(filas.select { |f| f["tipo"] == "Compañía" }),
      }
    end

    # Conteo y monto retirado por decisión (resumen del tablero).
    def resumen(filas)
      filas.group_by { |f| f["decision"] }
           .map { |decision, grupo|
             {
               decision:       decision,
               cant:           grupo.size,
               total_retirado: grupo.sum { |g| g["monto_retiro"].to_f }.round(2),
             }
           }
           .sort_by { |h| -h[:cant] }
    end

    # CSV del tablero (una fila por retiro). Separador ';' → Excel es-CO abre
    # en columnas por default (con ',' cae todo en una sola). Monto entero.
    def construir_csv(filas)
      CSV.generate(col_sep: ";", force_quotes: true) do |csv|
        csv << %w[CONSECUTIVO ID_TX FECHA NOMBRE TIPO DIAS_ANTIGUEDAD MONTO_RETIRO ESTADO N_REGLAS REGLAS DECISION PUEDE_RETIRAR PASSENGER_ID COMPANY_ID]
        filas.each do |f|
          csv << [
            f["consecutivo"], f["id_tx"], f["fecha"], f["nombre"], f["tipo"],
            f["dias_antiguedad"], f["monto_retiro"].to_f.round, f["estado"], f["n_reglas"],
            f["reglas"], f["decision"], (f["puede_retirar"] ? "SI" : "NO"),
            f["passenger_id"], f["company_id"],
          ]
        end
      end
    end

    # Email HTML con resumen ejecutivo (stats de la bolsa + desglose por decisión).
    def construir_html_email(d, mensaje_usuario, usuario)
      fmt_num   = ->(n) { (n || 0).to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\1.').reverse }
      fmt_money = ->(n) { "$ #{fmt_num.((n || 0).abs.round)}" }
      st        = d[:estadisticas] || {}
      filas     = d[:filas] || []
      alertas   = filas.reject { |f| f["decision"].to_s.start_with?("OK:") }.size
      auto      = (d[:automatizacion] || {})[:global] || {}
      msj_html  = MensajeEmailService.bloque(mensaje_usuario)

      auto_html = auto[:total].to_i.zero? ? "" : <<~AUTO
        <h3 style="color:#065F46;margin:24px 0 10px;font-size:15px">⚙️ Automatización del retiro</h3>
        <table cellpadding="0" cellspacing="0" border="0" width="100%" style="border:1px solid #A7F3D0;border-radius:8px;overflow:hidden;background:#ECFDF5">
          <tr><td style="padding:14px 16px">
            <div style="font-size:13px;color:#065F46;font-weight:700;margin-bottom:8px">
              #{auto[:pct_auto]}% pasa en automático · #{auto[:pct_manual]}% en revisión manual
            </div>
            <div style="height:14px;border-radius:7px;overflow:hidden;background:#E5E7EB;font-size:0;line-height:0">
              <span style="display:inline-block;height:14px;width:#{auto[:pct_auto]}%;background:#22C55E"></span><span style="display:inline-block;height:14px;width:#{auto[:pct_manual]}%;background:#F59E0B"></span>
            </div>
            <div style="font-size:11px;color:#047857;margin-top:8px">
              De <strong>#{fmt_num.(auto[:total])}</strong> retiros: <strong>#{fmt_num.(auto[:automatico])}</strong> se aprueban solos
              (#{fmt_num.(auto[:auto_whitelist])} por whitelist, #{fmt_num.(auto[:auto_limpio])} sin reglas) y
              <strong>#{fmt_num.(auto[:manual])}</strong> siguen revisión manual.
            </div>
          </td></tr>
        </table>
      AUTO

      filas_resumen = resumen(filas).map { |x|
        <<~ROW
          <tr>
            <td style="padding:8px 10px;border-bottom:1px solid #E5E7EB;font-size:13px">#{ERB::Util.h(x[:decision])}</td>
            <td style="padding:8px 10px;border-bottom:1px solid #E5E7EB;font-size:13px;text-align:right;font-weight:700">#{fmt_num.(x[:cant])}</td>
            <td style="padding:8px 10px;border-bottom:1px solid #E5E7EB;font-size:13px;text-align:right">#{fmt_money.(x[:total_retirado])}</td>
          </tr>
        ROW
      }.join

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#F5F3FF;color:#1F2937;">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#F5F3FF;padding:20px 0">
            <tr><td align="center">
              <table cellpadding="0" cellspacing="0" border="0" width="660" style="background:#ffffff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
                <tr><td style="background:linear-gradient(90deg,#6B21A8 0%,#7C3AED 100%);padding:24px 28px;color:#ffffff">
                  <div style="font-size:22px;font-weight:700;letter-spacing:-0.5px">🇨🇴 Revisión Cash Out — Colombia</div>
                  <div style="font-size:13px;margin-top:6px;opacity:0.92">Jornada <strong>#{ERB::Util.h(d[:bolsa].to_s)}</strong> · #{ERB::Util.h(d[:desde].to_s)} → #{ERB::Util.h(d[:hasta].to_s)}</div>
                </td></tr>
                <tr><td style="padding:28px">
                  <p style="margin:0 0 12px;font-size:14px">Hola,</p>
                  <p style="margin:0 0 12px;font-size:14px;line-height:1.5">Te compartimos el tablero de revisión de retiros (cash out) de la jornada indicada. El detalle completo, retiro por retiro, está en el archivo CSV adjunto.</p>
                  #{msj_html}
                  <h3 style="color:#6B21A8;margin:24px 0 12px;font-size:15px">📊 Resumen de la bolsa</h3>
                  <table cellpadding="0" cellspacing="6" border="0" width="100%" style="margin:0 -6px">
                    <tr>
                      <td style="background:#EDE9F5;border-top:3px solid #6B21A8;padding:12px;border-radius:6px;width:33%">
                        <div style="font-size:22px;font-weight:700;color:#1F2937">#{fmt_num.(st[:n_retiros])}</div>
                        <div style="font-size:11px;color:#6B7280;margin-top:4px">Retiros en la jornada</div>
                      </td>
                      <td style="background:#DCFCE7;border-top:3px solid #22C55E;padding:12px;border-radius:6px;width:34%">
                        <div style="font-size:22px;font-weight:700;color:#166534">#{fmt_money.(st[:total_bolsa])}</div>
                        <div style="font-size:11px;color:#166534;margin-top:4px">Total bolsa · #{fmt_money.(st[:total_pendiente])} sin dispersar</div>
                      </td>
                      <td style="background:#FEF2F2;border-top:3px solid #EF4444;padding:12px;border-radius:6px;width:33%">
                        <div style="font-size:22px;font-weight:700;color:#B91C1C">#{fmt_num.(alertas)}</div>
                        <div style="font-size:11px;color:#B91C1C;margin-top:4px">Ameritan revisión</div>
                      </td>
                    </tr>
                    <tr>
                      <td style="background:#FAFAFA;border:1px solid #E5E7EB;padding:12px;border-radius:6px">
                        <div style="font-size:11px;color:#6B7280">🏍️ Pilotos</div>
                        <div style="font-size:18px;font-weight:700;color:#6B21A8;margin-top:4px">#{fmt_num.(st[:pilotos])}</div>
                      </td>
                      <td style="background:#FAFAFA;border:1px solid #E5E7EB;padding:12px;border-radius:6px">
                        <div style="font-size:11px;color:#6B7280">🧍 Pasajeros</div>
                        <div style="font-size:18px;font-weight:700;color:#6B21A8;margin-top:4px">#{fmt_num.(st[:pasajeros])}</div>
                      </td>
                      <td style="background:#FAFAFA;border:1px solid #E5E7EB;padding:12px;border-radius:6px">
                        <div style="font-size:11px;color:#6B7280">👔 Empleados</div>
                        <div style="font-size:18px;font-weight:700;color:#6B21A8;margin-top:4px">#{fmt_num.(st[:empleados])}</div>
                      </td>
                    </tr>
                  </table>
                  #{auto_html}
                  <h3 style="color:#6B21A8;margin:24px 0 12px;font-size:15px">🧭 Desglose por decisión</h3>
                  <table cellpadding="0" cellspacing="0" border="0" width="100%" style="border:1px solid #E5E7EB;border-radius:6px;border-collapse:separate;overflow:hidden">
                    <tr style="background:#F3F0FA">
                      <td style="padding:8px 10px;font-size:11px;color:#6B21A8;font-weight:700">Decisión</td>
                      <td style="padding:8px 10px;font-size:11px;color:#6B21A8;font-weight:700;text-align:right">Retiros</td>
                      <td style="padding:8px 10px;font-size:11px;color:#6B21A8;font-weight:700;text-align:right">Monto</td>
                    </tr>
                    #{filas_resumen}
                  </table>
                  <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 <strong>Adjunto:</strong> archivo CSV (.csv) con el detalle completo — una fila por retiro (consecutivo, ID tx, usuario, monto, reglas disparadas, decisión).</p>
                </td></tr>
                <tr><td style="background:#F9FAFB;padding:16px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                  Generado automáticamente · <strong style="color:#6B21A8">Picap Monitoreo</strong> · #{Time.now.getlocal('-05:00').strftime('%d/%m/%Y %H:%M')} (Bogotá)<br>
                  Por: #{ERB::Util.h(usuario.to_s.empty? ? 'sistema' : usuario)}
                </td></tr>
              </table>
            </td></tr>
          </table>
        </body></html>
      HTML
    end

    # ── Informe de gerencia: descarga y limpieza de temporales ──
    def _descargar_informe(job_id)
      _cleanup_informe_jobs
      job = @@informe_jobs_mutex.synchronize { @@informe_jobs[job_id]&.dup } || _informe_job_de_otro_pod(job_id)
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      return render(json: { ok: false, error: "Job aún corriendo o falló" }, status: :unprocessable_entity) unless job[:status] == :done

      local = job[:file_path] && File.exist?(job[:file_path])
      unless local || job[:xlsx_b64].present?
        return render(json: { ok: false, error: "Archivo temporal no disponible" }, status: :gone)
      end

      audit!(tipo: "export", modulo: "cash_out",
             accion: "descargó el informe #{job[:filename]}",
             detalles: { filename: job[:filename], bolsa: job[:bolsa],
                         desde: job[:desde], hasta: job[:hasta] })
      tipo = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
      if local
        send_file job[:file_path], filename: job[:filename], type: tipo, disposition: "attachment"
      else
        send_data Base64.strict_decode64(job[:xlsx_b64]), filename: job[:filename], type: tipo,
                  disposition: "attachment"
      end
    end

    # El .xlsx viaja en base64 dentro del JSON del resultado. Tope por debajo
    # de CLICKHOUSE_MAX_SQL_BYTES (8 MB): si el libro es más grande se guarda
    # solo el estado, y la descarga solo funciona en el pod que lo armó.
    INFORME_COMPARTIDO_MAX_B64 = 6 * 1024 * 1024

    def _informe_compartido(job_id, bytes)
      job = @@informe_jobs_mutex.synchronize { @@informe_jobs[job_id].dup }
      b64 = Base64.strict_encode64(bytes.to_s)
      if b64.bytesize > INFORME_COMPARTIDO_MAX_B64
        Rails.logger.warn("[CashOut informe #{job_id}] #{b64.bytesize} bytes en base64: no se comparte el archivo")
        b64 = nil
      end
      job.slice(:filename, :resumen, :consolidado, :size_kb, :t_elapsed, :bolsa, :desde, :hasta)
         .merge(xlsx_b64: b64)
    end

    # Job que este pod no tiene en memoria: lo armó el otro pod (o este se
    # reinició). Devuelve un hash con las mismas claves que @@informe_jobs.
    def _informe_job_de_otro_pod(job_id)
      j = JobsCompartidos.leer(job_id)
      return nil if j.nil?
      base = { status: j[:status], t0: j[:t0], error: j[:error] }
      return base unless j[:status] == :done
      base.merge(j[:result].to_h.transform_keys(&:to_sym))
    end

    def _cleanup_informe_jobs
      ahora = Time.now
      @@informe_jobs_mutex.synchronize do
        @@informe_jobs.delete_if do |_, j|
          vencido = (ahora - j[:t0]) > INFORME_JOB_TTL_SEC
          if vencido && j[:file_path] && File.exist?(j[:file_path])
            begin
              File.delete(j[:file_path])
            rescue => e
              Rails.logger.warn("[CashOut informe cleanup] no pude borrar #{j[:file_path]}: #{e.message}")
            end
          end
          vencido
        end
      end
    end

  end
end
