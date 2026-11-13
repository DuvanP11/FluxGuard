# app/controllers/api/alerta_saldos_controller.rb
# ════════════════════════════════════════════════════════════════════════
# ALERTA SALDOS — billeteras con saldo por encima del umbral de su moneda.
#
# Lee `wallet_accounts` / `wallet_account_transactions` (ver
# QueriesService::Q_ALERTA_SALDOS, que documenta por qué el saldo sale de
# wallet_accounts.balance y no de rastrear las transacciones).
#
# Escribe, en cambio, la REVISIÓN del analista (Sin Novedad / Con Novedad) con
# su comentario, en `dashboard_alerta_saldos_revisiones` — ver
# AlertaSaldos::Revisiones. De ahí salen la lista blanca/negra y los conteos
# del resumen analítico.
#
# Roles: admin / monitoreo / financiero / it_tech.
# ════════════════════════════════════════════════════════════════════════
module Api
  class AlertaSaldosController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_alerta_saldos

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze

    # Tope de filas. El umbral es configurable desde la interfaz, así que con un
    # valor bajo el resultado puede ser enorme; se corta acá y se informa el
    # total real (la query lo devuelve con count() OVER ()) para que quede claro
    # en pantalla que la vista está truncada.
    LIMITE_FILAS = 5_000

    UMBRAL_COP_DEFAULT = 1_500_000.0

    # ── Tasas de cambio: cuántos COP vale 1 unidad de cada moneda ────────────
    # El umbral de cada moneda = umbral en COP / tasa.
    #
    # ⚠ Solo COP y MXN están confirmadas por el área (1.500.000 COP ↔ 8.550,00
    #   MXN; de ahí sale la tasa 175,44). El resto son estimaciones y hay que
    #   revisarlas: quedan acá, en un solo lugar, para poder actualizarlas sin
    #   tocar la query. El módulo muestra el umbral aplicado en cada fila
    #   justamente para que se vea contra qué se comparó.
    TASAS_COP = {
      "COP" => 1.0,      # ancla
      "MXN" => 175.44,   # ancla: da 8.550,00 MXN exactos
      "USD" => 3900.0,   # estimada
      "ARS" => 2.79,     # estimada (muy volátil)
      "BOB" => 564.0,    # estimada
      "BRL" => 696.0,    # estimada
      "CLP" => 4.105,    # estimada
      "CRC" => 7.72,     # estimada
      "DOP" => 62.9,     # estimada
      "GTQ" => 506.0,    # estimada
      "HNL" => 153.0,    # estimada
      "NIO" => 106.0,    # estimada
      "PEN" => 1040.0,   # estimada
      "PYG" => 0.527,    # estimada
      "SVC" => 445.7,    # estimada
      "UYU" => 95.1,     # estimada
    }.freeze

    # País ↔ moneda. El país del módulo se deriva de la moneda de la billetera
    # (passengers.g_country está sucio: mezcla ISO con nombres en español y
    # tiene ~1,1M de registros vacíos), así que filtrar por país es filtrar por
    # su moneda.
    PAIS_A_MONEDA = {
      "Colombia"             => "COP",
      "México"               => "MXN",
      "Nicaragua"            => "NIO",
      "Guatemala"            => "GTQ",
      "Perú"                 => "PEN",
      "Brasil"               => "BRL",
      "Argentina"            => "ARS",
      "Chile"                => "CLP",
      "Paraguay"             => "PYG",
      "Uruguay"              => "UYU",
      "Bolivia"              => "BOB",
      "Costa Rica"           => "CRC",
      "República Dominicana" => "DOP",
      "Honduras"             => "HNL",
      "El Salvador"          => "SVC",
      "Ecuador / USD"        => "USD",
    }.freeze

    TIPOS_USUARIO   = ["Compañía", "Empleado", "Piloto", "Pasajero"].freeze
    TIPOS_BILLETERA = { "original" => 0, "promocional" => 1, "compania" => 2 }.freeze

    COLUMNAS = [
      ["tipo_billetera",         "Tipo de Billetera"],
      ["tipo_usuario",           "Tipo de Usuario"],
      ["pais",                   "País"],
      ["moneda",                 "Moneda"],
      ["account_id",             "ID de la Cuenta"],
      ["id_titular",             "ID Pasajero / Compañía"],
      ["titular",                "Nombre"],
      ["saldo_actual",           "Saldo Actual"],
      ["umbral",                 "Umbral"],
      ["ultimo_saldo",           "Último Saldo"],
      ["descripcion_ultimo_mov", "Descripción del Último Movimiento"],
      ["fecha_ultimo_mov",       "Fecha del Último Movimiento"],
    ].freeze

    # ── GET /api/alerta_saldos/cargar ────────────────────────────────────────
    def cargar
      res = cargar_filas

      render json: limpiar({
        ok:                     true,
        fecha_desde:            desde_param,
        fecha_hasta:            hasta_param,
        pais_filtro:            pais_param,
        umbral_cop:             umbral_cop_param,
        umbrales:               umbrales_aplicados,
        filas:                  res[:filas],
        total:                  res[:filas].size,
        total_sin_truncar:      res[:total_sin_truncar],
        truncado:               res[:truncado],
        limite:                 LIMITE_FILAS,
        estadisticas:           estadisticas_de(res[:filas]),
        revisiones_disponibles: res[:revisiones_disponibles],
        tasas:                  TASAS_COP,
        paises:                 PAIS_A_MONEDA.keys,
        tipos_usuario:          TIPOS_USUARIO,
      })
    rescue => e
      Rails.logger.error("[AlertaSaldosController#cargar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # ── POST /api/alerta_saldos/marcar ───────────────────────────────────────
    # { account_id, caso_fecha (YYYY-MM-DD), resultado: sin_novedad|con_novedad,
    #   nota?, titular?, tipo_usuario?, tipo_billetera?, pais?, moneda?, saldo? }
    #
    # Re-marcar el MISMO caso (misma billetera + misma fecha de último
    # movimiento) sobrescribe. Si la billetera se mueve otra vez, es un caso
    # nuevo y vuelve a quedar pendiente de revisión.
    def marcar
      cuenta = params[:account_id].to_s.strip
      caso   = params[:caso_fecha].to_s.strip
      resu   = params[:resultado].to_s.strip

      return error_param("ID de cuenta inválido") if cuenta.empty? || cuenta.length > 64
      return error_param("Fecha inválida")        unless caso.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      return error_param("Resultado inválido")    unless AlertaSaldos::Revisiones::RESULTADOS.include?(resu)

      AlertaSaldos::Revisiones.registrar(
        account_id:     cuenta,
        caso_fecha:     caso,
        resultado:      resu,
        usuario:        current_usuario.to_s,
        titular:        params[:titular].to_s[0, 200],
        tipo_usuario:   params[:tipo_usuario].to_s[0, 40],
        tipo_billetera: params[:tipo_billetera].to_s[0, 40],
        pais:           params[:pais].to_s[0, 60],
        moneda:         params[:moneda].to_s[0, 10],
        saldo:          params[:saldo].to_f,
        nota:           params[:nota].to_s[0, 1000],
      )

      audit!(
        tipo: "button", modulo: "alerta_saldos",
        accion: "marcó #{resu} · billetera #{cuenta} (#{caso})",
        detalles: { account_id: cuenta, caso_fecha: caso, resultado: resu },
      )

      resumen = AlertaSaldos::Revisiones.resumen_por_cuenta[cuenta] || {}
      render json: limpiar({
        ok:                true,
        resultado:         resu,
        usuario:           current_usuario.to_s,
        sin_novedad:       resumen[:sin_novedad].to_i,
        con_novedad:       resumen[:con_novedad].to_i,
        racha_sin_novedad: resumen[:racha_sin_novedad].to_i,
      })
    rescue => e
      Rails.logger.error("[AlertaSaldosController#marcar] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/alerta_saldos/listas ────────────────────────────────────────
    # Lista blanca / lista negra armadas con las revisiones.
    def listas
      historial = AlertaSaldos::Revisiones.historial
      if historial.nil?
        return render json: {
          ok: true, disponible: false, blanca: [], negra: [],
          mensaje: "Todavía no se creó la tabla de revisiones (db/clickhouse/dashboard_alerta_saldos_revisiones.sql).",
        }
      end

      l = AlertaSaldos::Revisiones.listas(AlertaSaldos::Revisiones.resumen_por_cuenta(historial))
      render json: limpiar({ ok: true, disponible: true, blanca: l[:blanca], negra: l[:negra] })
    rescue => e
      Rails.logger.error("[AlertaSaldosController#listas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/alerta_saldos/export_csv ────────────────────────────────────
    # Separador ';' porque Excel es-CO abre con ',' todo en una sola columna.
    def export_csv
      filas = cargar_filas[:filas]

      csv_str = CSV.generate(col_sep: ";", force_quotes: true) do |csv|
        csv << (COLUMNAS.map(&:last) + ["Revisión", "Revisado por", "Comentario"])
        filas.each do |f|
          csv << (COLUMNAS.map { |k, _| f[k.to_sym] } +
                  [etiqueta_revision(f[:revision]), f.dig(:revision, :usuario).to_s, f.dig(:revision, :nota).to_s])
        end
      end

      nombre = "alerta_saldos_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv"
      audit!(
        tipo: "export", modulo: "alerta_saldos",
        accion: "descargó #{nombre}",
        detalles: { filename: nombre, filas: filas.size },
      )
      # BOM para que Excel reconozca UTF-8 y no rompa los acentos. Va como
      # escape (\uFEFF) y no como carácter literal: pegado en el fuente es
      # invisible y cualquier editor se lo puede comer sin que nadie lo note.
      send_data "\uFEFF#{csv_str}", filename: nombre,
                type: "text/csv; charset=utf-8", disposition: "attachment"
    rescue => e
      Rails.logger.error("[AlertaSaldosController#export_csv] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/alerta_saldos/export ────────────────────────────────────────
    def export
      res = cargar_filas
      send_xlsx(AlertaSaldosExcelBuilder.build(
        filas:        res[:filas],
        estadisticas: estadisticas_de(res[:filas]),
        desde:        desde_param,
        hasta:        hasta_param,
        pais:         pais_param,
        umbrales:     umbrales_aplicados,
      ))
    rescue => e
      Rails.logger.error("[AlertaSaldosController#export] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── POST /api/alerta_saldos/enviar_email ─────────────────────────────────
    def enviar_email
      to  = parse_emails(params[:to])
      cc  = parse_emails(params[:cc])
      bcc = parse_emails(params[:bcc])
      return error_param("Indicá al menos un destinatario") if to.empty?

      invalidos = (to + cc + bcc).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Emails inválidos: #{invalidos.join(', ')}") if invalidos.any?

      desde, hasta, pais = desde_param, hasta_param, pais_param
      filtros = filtros_actuales

      job_id = BackgroundEmailJobsHelper.start(label: "AlertaSaldos", to: to) do |progress|
        progress.call("cargando_datos")
        res = cargar_filas(filtros)

        progress.call("construyendo_excel")
        xlsx = AlertaSaldosExcelBuilder.build(
          filas:        res[:filas],
          estadisticas: estadisticas_de(res[:filas]),
          desde:        desde, hasta: hasta, pais: pais,
          umbrales:     umbrales_aplicados(filtros),
        )

        progress.call("enviando_a_resend")
        ResendMailerService.send_email(
          to: to, cc: cc, bcc: bcc,
          subject: "Alerta Saldos — #{res[:filas].size} billeteras sobre el umbral",
          html: html_email(res, desde, hasta, pais),
          attachment_bytes: xlsx[:data],
          attachment_filename: xlsx[:filename],
        )
      end

      audit!(
        tipo: "email", modulo: "alerta_saldos",
        accion: "envió el informe a #{to.join(', ')}",
        detalles: { to: to, cc: cc, bcc: bcc },
      )
      render json: { ok: true, queued: true, job_id: job_id }, status: :accepted
    rescue => e
      Rails.logger.error("[AlertaSaldosController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/alerta_saldos/enviar_email_status/:job_id ───────────────────
    def enviar_email_status
      job = BackgroundEmailJobsHelper.get_status(params[:job_id])
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      render json: BackgroundEmailJobsHelper.serialize(job)
    end

    private

    # ── Carga y filtros ──────────────────────────────────────────────────────

    # Los filtros se capturan en un hash para poder pasárselos al thread del
    # email: dentro del block de BackgroundEmailJobsHelper ya no hay `params`.
    def filtros_actuales
      {
        desde:          desde_param,
        hasta:          hasta_param,
        pais:           pais_param,
        tipo_usuario:   params[:tipo_usuario].to_s.strip,
        tipo_billetera: params[:tipo_billetera].to_s.strip,
        umbral_cop:     umbral_cop_param,
        umbral_moneda:  params[:umbral_moneda].to_s.strip,
        sin_fecha:      params[:sin_fecha].to_s == "1",
      }
    end

    def cargar_filas(f = filtros_actuales)
      sql = QueriesService.format(
        QueriesService::Q_ALERTA_SALDOS,
        umbral_sql:             umbral_sql(f),
        filtro_pais:            filtro_pais(f),
        filtro_tipo_billetera:  filtro_tipo_billetera(f),
        filtro_fecha:           filtro_fecha(f),
        filtro_tipo_usuario:    filtro_tipo_usuario(f),
        limite:                 LIMITE_FILAS,
      )
      rows = ch.query(sql, timeout: 180)

      total = rows.first ? rows.first["total_filas"].to_i : 0
      filas = rows.map do |r|
        {
          account_id:             r["account_id"].to_s,
          id_titular:             r["id_titular"].to_s,
          tipo_billetera:         r["tipo_billetera"].to_s,
          tipo_usuario:           r["tipo_usuario"].to_s,
          pais:                   r["pais"].to_s,
          moneda:                 r["moneda"].to_s,
          titular:                r["titular"].to_s,
          saldo_actual:           r["saldo_actual"].to_f,
          umbral:                 r["umbral"].to_f,
          ultimo_saldo:           r["ultimo_saldo"].to_f,
          descripcion_ultimo_mov: r["descripcion_ultimo_mov"].to_s,
          fecha_ultimo_mov:       r["fecha_ultimo_mov"].to_s,
          fecha_ultimo_mov_iso:   r["fecha_ultimo_mov_iso"].to_s,
        }
      end

      # Marcas del analista pegadas a cada fila. Si la tabla no existe todavía,
      # `historial` devuelve nil y el módulo sigue andando sin marcas.
      historial = AlertaSaldos::Revisiones.historial
      estado    = historial ? AlertaSaldos::Revisiones.estado_de(filas, AlertaSaldos::Revisiones.resumen_por_cuenta(historial)) : {}
      filas.each do |fila|
        fila[:revision] = estado[AlertaSaldos::Revisiones.clave_caso(fila[:account_id], fila[:fecha_ultimo_mov_iso])] || {}
      end

      {
        filas:                  filas,
        total_sin_truncar:      total,
        truncado:               total > filas.size,
        revisiones_disponibles: !historial.nil?,
      }
    end

    # ── Umbrales ─────────────────────────────────────────────────────────────

    def umbral_cop_param
      v = params[:umbral_cop].to_s.gsub(/[^\d.]/, "").to_f
      v.positive? ? v : UMBRAL_COP_DEFAULT
    end

    # Umbral por moneda. Por defecto sale de convertir el umbral en COP con
    # TASAS_COP; si hay un país seleccionado y se pasó `umbral_moneda`, ese
    # valor pisa el de esa moneda (es el "o uno distinto por país").
    def umbrales_aplicados(f = filtros_actuales)
      base = f[:umbral_cop].to_f
      base = UMBRAL_COP_DEFAULT unless base.positive?

      umbrales = TASAS_COP.transform_values { |tasa| (base / tasa).round(2) }

      iso = PAIS_A_MONEDA[f[:pais].to_s]
      propio = f[:umbral_moneda].to_s.gsub(/[^\d.]/, "").to_f
      umbrales[iso] = propio.round(2) if iso && propio.positive?
      umbrales
    end

    # multiIf(w.moneda = 'MXN', 8550.0, …, <umbral COP>) — el default cubre las
    # monedas sin tasa conocida, que se miden con el umbral en COP.
    def umbral_sql(f)
      umbrales = umbrales_aplicados(f)
      ramas = umbrales.map { |iso, v| "w.moneda = '#{iso}', #{v}" }.join(", ")
      "multiIf(#{ramas}, #{umbrales.fetch('COP', UMBRAL_COP_DEFAULT)})"
    end

    # ── Filtros SQL ──────────────────────────────────────────────────────────

    def filtro_pais(f)
      iso = PAIS_A_MONEDA[f[:pais].to_s]
      iso ? "AND moneda = '#{iso}'" : ""
    end

    def filtro_tipo_billetera(f)
      cd = TIPOS_BILLETERA[f[:tipo_billetera].to_s.downcase]
      cd ? "AND type_cd = #{cd}" : ""
    end

    def filtro_tipo_usuario(f)
      tipo = f[:tipo_usuario].to_s
      return "" unless TIPOS_USUARIO.include?(tipo)
      "AND tipo_usuario = '#{esc(tipo)}'"
    end

    # El rango aplica sobre la fecha del ÚLTIMO MOVIMIENTO. `sin_fecha` lo
    # desactiva para ver todas las billeteras sobre el umbral, se hayan movido
    # cuando se hayan movido — que es el caso de uso de "no me importa cuándo,
    # mostrame la plata parada".
    def filtro_fecha(f)
      return "" if f[:sin_fecha]
      desde = f[:desde].to_s
      hasta = f[:hasta].to_s
      return "" unless desde.match?(/\A\d{4}-\d{2}-\d{2}\z/) && hasta.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      "AND toDate(ts_ultimo_mov) BETWEEN toDate('#{desde}') AND toDate('#{hasta}')"
    end

    # ── Resumen analítico ────────────────────────────────────────────────────
    # Se calcula en Ruby sobre las filas ya cargadas: son como máximo
    # LIMITE_FILAS y evita una segunda vuelta a ClickHouse.
    def estadisticas_de(filas)
      con   = filas.count { |f| f.dig(:revision, :resultado) == "con_novedad" }
      sin   = filas.count { |f| f.dig(:revision, :resultado) == "sin_novedad" }
      total = filas.size

      {
        total:            total,
        con_novedad:      con,
        sin_novedad:      sin,
        sin_revisar:      total - con - sin,
        pct_revisado:     total.positive? ? ((con + sin) * 100.0 / total).round(1) : 0.0,
        por_pais:         agrupar(filas) { |f| f[:pais] },
        por_tipo_usuario: agrupar(filas) { |f| f[:tipo_usuario] },
        por_billetera:    agrupar(filas) { |f| f[:tipo_billetera] },
        por_moneda:       agrupar(filas) { |f| f[:moneda] },
        # El saldo se suma por moneda: sumar COP con MXN no significa nada.
        saldo_por_moneda: filas.group_by { |f| f[:moneda] }
                               .transform_values { |g| g.sum { |f| f[:saldo_actual] }.round(2) }
                               .sort_by { |_, v| -v }.to_h,
        top_saldos:       filas.max_by(10) { |f| f[:saldo_actual] }.map do |f|
          { titular: f[:titular], account_id: f[:account_id], pais: f[:pais],
            moneda: f[:moneda], saldo: f[:saldo_actual], tipo_usuario: f[:tipo_usuario] }
        end,
      }
    end

    # { valor => {total:, con_novedad:, sin_novedad:, sin_revisar:} }
    def agrupar(filas)
      filas.group_by { |f| yield(f) }.transform_values { |g|
        con = g.count { |f| f.dig(:revision, :resultado) == "con_novedad" }
        sin = g.count { |f| f.dig(:revision, :resultado) == "sin_novedad" }
        { total: g.size, con_novedad: con, sin_novedad: sin, sin_revisar: g.size - con - sin }
      }.sort_by { |_, v| -v[:total] }.to_h
    end

    # ── Varios ───────────────────────────────────────────────────────────────

    def etiqueta_revision(rev)
      case rev.is_a?(Hash) ? rev[:resultado].to_s : ""
      when "con_novedad" then "Con Novedad"
      when "sin_novedad" then "Sin Novedad"
      else                    "Sin revisar"
      end
    end

    def html_email(res, desde, hasta, pais)
      st = estadisticas_de(res[:filas])
      rango = res[:filas].empty? ? "" : "#{desde} a #{hasta}"
      <<~HTML
        <div style="font-family:Arial,Helvetica,sans-serif;color:#111827">
          <h2 style="margin:0 0 12px;font-size:18px">Alerta Saldos</h2>
          <p style="margin:0 0 12px;font-size:14px;line-height:1.5">
            Billeteras cuyo saldo actual supera el umbral de su moneda.
            #{rango.empty? ? '' : "Último movimiento entre #{rango}."}
            #{pais.to_s.empty? ? 'Todos los países.' : "País: #{pais}."}
          </p>
          <table style="border-collapse:collapse;font-size:14px;margin:0 0 16px">
            <tr><td style="padding:4px 12px 4px 0">Billeteras sobre el umbral</td><td><strong>#{st[:total]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Marcadas Con Novedad</td><td><strong>#{st[:con_novedad]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Marcadas Sin Novedad</td><td><strong>#{st[:sin_novedad]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Sin revisar</td><td><strong>#{st[:sin_revisar]}</strong></td></tr>
          </table>
          #{res[:truncado] ? "<p style=\"margin:0 0 12px;font-size:13px;color:#B45309\">La vista está truncada al tope de #{LIMITE_FILAS} filas; el total real es #{res[:total_sin_truncar]}.</p>" : ''}
          <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">
            📎 <strong>Adjunto:</strong> Excel con el detalle billetera por billetera y la hoja de resumen.
          </p>
        </div>
      HTML
    end

    def parse_emails(v)
      Array(v.is_a?(String) ? v.split(/[,;\s]+/) : v).map { |e| e.to_s.strip }.reject(&:empty?)
    end

    # v3.3.170 (incidente 2026-10-01): esta función tenía su propia versión del
    # escape — `gsub("'", "''")` — que es exactamente la que el incidente probó
    # insuficiente en ClickHouse: un `\'` en la entrada reabre la inyección.
    # Había SEIS copias distintas repartidas por los controllers y arreglar una
    # no arreglaba las otras. Ahora todas delegan en el único escape auditado.
    def esc(valor) = QueriesService.lit(valor)

    def error_param(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    def validar_rol_alerta_saldos
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end
