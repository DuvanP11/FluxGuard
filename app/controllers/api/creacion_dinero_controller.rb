# app/controllers/api/creacion_dinero_controller.rb
# ════════════════════════════════════════════════════════════════════════
# CREACIÓN DE DINERO — transacciones de billetera creadas desde Trump.
#
# Lee `wallet_account_transactions` con `from_trump = 'true'` (ver
# QueriesService::Q_CREACION_DINERO, que documenta el dedup por _id, de dónde
# sale cada identificador del usuario y por qué el país se deriva de la
# moneda).
#
# Escribe, en cambio, la REVISIÓN del analista (Sin Novedad / Con Novedad) con
# su comentario, en `dashboard_creacion_dinero_revisiones` — ver
# CreacionDinero::Revisiones. De ahí salen la lista blanca/negra: un usuario
# con una "Con Novedad" queda en lista negra y TODAS sus creaciones de dinero
# salen con la alerta puesta, aunque la transacción puntual no esté revisada.
#
# Roles: admin / financiero / monitoreo (pedido explícito del área).
# ════════════════════════════════════════════════════════════════════════
module Api
  class CreacionDineroController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_creacion_dinero

    ROLES_PERMITIDOS = %w[admin financiero monitoreo].freeze

    # Tope de filas. La query devuelve el total real con count() OVER () para
    # que en pantalla quede claro cuando la vista está truncada.
    LIMITE_FILAS = 5_000

    ISODATE  = /\A\d{4}-\d{2}-\d{2}\z/.freeze
    HEX24    = /\A[0-9a-f]{24}\z/i.freeze
    MAX_LARGO = 120

    # Tipos de búsqueda soportados → etiqueta (auditoría y front).
    TIPOS_BUSQUEDA = {
      "id_usuario" => "ID de usuario (pasajero / piloto)",
      "documento"  => "Número de documento",
      "celular"    => "Número de celular",
      "correo"     => "Correo electrónico",
      "imei"       => "IMEI",
    }.freeze

    # Mismo catálogo que Alerta Saldos: el país se deriva de la moneda.
    PAISES = [
      "Colombia", "México", "Nicaragua", "Guatemala", "Perú", "Brasil", "Argentina",
      "Chile", "Paraguay", "Uruguay", "Bolivia", "Costa Rica", "República Dominicana",
      "Honduras", "El Salvador", "Ecuador / USD", "Sin identificar",
    ].freeze

    COLUMNAS = [
      ["fecha",                "Fecha"],
      ["tx_id",                "ID Transacción"],
      ["passenger_id",         "ID Usuario"],
      ["nombre",               "Nombre"],
      ["tipo_usuario",         "Tipo de Usuario"],
      ["documento",            "Documento"],
      ["telefono",             "Celular"],
      ["email",                "Correo"],
      ["imei",                 "IMEI"],
      ["pais",                 "País"],
      ["moneda",               "Moneda"],
      ["tipo_tx",              "Tipo de Transacción"],
      ["transaction_restored", "Restaurada"],
      ["from_trump",           "Desde Trump"],
      ["descripcion",          "Descripción"],
      ["valor_tx",             "Valor"],
    ].freeze

    # ── GET /api/creacion_dinero/cargar ──────────────────────────────────────
    def cargar
      f = filtros_actuales
      return error_param(f[:error]) if f[:error]
      res = cargar_filas(f)

      audit!(
        tipo: "api_call", modulo: "creacion_dinero",
        accion: "consultó creación de dinero#{f[:tipo].to_s.empty? ? '' : " por #{TIPOS_BUSQUEDA[f[:tipo]]}"}",
        detalles: { desde: f[:desde], hasta: f[:hasta], pais: f[:pais], tipo: f[:tipo],
                    valor: f[:valor], filas: res[:filas].size },
      )

      render json: limpiar({
        ok:                     true,
        fecha_desde:            f[:desde],
        fecha_hasta:            f[:hasta],
        pais_filtro:            f[:pais],
        filas:                  res[:filas],
        total:                  res[:filas].size,
        total_sin_truncar:      res[:total_sin_truncar],
        truncado:               res[:truncado],
        limite:                 LIMITE_FILAS,
        estadisticas:           estadisticas_de(res[:filas]),
        revisiones_disponibles: res[:revisiones_disponibles],
        paises:                 PAISES,
        tipos_busqueda:         TIPOS_BUSQUEDA,
      })
    rescue => e
      Rails.logger.error("[CreacionDineroController#cargar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # ── GET /api/creacion_dinero/historico?meses=3|6|12 ──────────────────────
    # Tendencia de valor mes a mes, independiente del rango de fechas de arriba
    # (el gráfico tiene su propio filtro de 3/6/12 meses). Una serie por moneda:
    # sumar COP con MXN no significa nada. Las monedas salen ordenadas por
    # cantidad de transacciones, para que el gráfico abra en la principal.
    def historico
      m     = params[:meses].to_i
      meses = [3, 6, 12].include?(m) ? m : 6
      hoy   = Date.today
      lista = (0...meses).map { |i| (hoy << (meses - 1 - i)).strftime("%Y-%m") }
      f     = { desde: "#{lista.first}-01", hasta: hoy.strftime("%Y-%m-%d") }

      sql  = QueriesService.format(QueriesService::Q_CREACION_DINERO_HISTORICO, filtro_fecha: filtro_fecha(f))
      rows = ch.query(sql, timeout: 120)

      por_moneda = rows.reject { |r| r["moneda"].to_s.empty? }.group_by { |r| r["moneda"].to_s }
      monedas    = por_moneda.sort_by { |_, g| -g.sum { |r| r["cantidad"].to_i } }.map(&:first)
      series     = monedas.to_h do |mon|
        idx = por_moneda[mon].index_by { |r| r["mes"].to_s }
        [mon, lista.map { |mes|
          r = idx[mes] || {}
          { mes: mes, creado: r["creado"].to_f.round(2), debitado: r["debitado"].to_f.round(2),
            cantidad: r["cantidad"].to_i }
        }]
      end

      render json: limpiar({ ok: true, meses: meses, desde: f[:desde], hasta: f[:hasta],
                             monedas: monedas, series: series })
    rescue => e
      Rails.logger.error("[CreacionDineroController#historico] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── POST /api/creacion_dinero/marcar ─────────────────────────────────────
    # { sujeto_id, tx_id, tx_fecha (YYYY-MM-DD), resultado: sin_novedad|con_novedad,
    #   nota?, nombre?, tipo_usuario?, documento?, telefono?, email?, imei?,
    #   pais?, moneda?, tipo_tx?, valor? }
    #
    # Re-marcar la MISMA transacción sobrescribe.
    def marcar
      sujeto = params[:sujeto_id].to_s.strip
      tx     = params[:tx_id].to_s.strip
      fecha  = params[:tx_fecha].to_s.strip
      resu   = params[:resultado].to_s.strip

      return error_param("ID de usuario inválido")     if sujeto.empty? || sujeto.length > 64
      return error_param("ID de transacción inválido") if tx.empty? || tx.length > 64
      return error_param("Fecha inválida")             unless fecha.match?(ISODATE)
      return error_param("Resultado inválido")         unless CreacionDinero::Revisiones::RESULTADOS.include?(resu)

      CreacionDinero::Revisiones.registrar(
        sujeto_id:    sujeto,
        tx_id:        tx,
        tx_fecha:     fecha,
        resultado:    resu,
        usuario:      current_usuario.to_s,
        nombre:       params[:nombre].to_s[0, 200],
        tipo_usuario: params[:tipo_usuario].to_s[0, 40],
        documento:    params[:documento].to_s[0, 40],
        telefono:     params[:telefono].to_s[0, 40],
        email:        params[:email].to_s[0, 120],
        imei:         params[:imei].to_s[0, 40],
        pais:         params[:pais].to_s[0, 60],
        moneda:       params[:moneda].to_s[0, 10],
        tipo_tx:      params[:tipo_tx].to_s[0, 120],
        valor:        params[:valor].to_f,
        nota:         params[:nota].to_s[0, 1000],
      )

      audit!(
        tipo: "button", modulo: "creacion_dinero",
        accion: "marcó #{resu} · tx #{tx} · usuario #{sujeto}",
        detalles: { sujeto_id: sujeto, tx_id: tx, tx_fecha: fecha, resultado: resu },
      )

      resumen = CreacionDinero::Revisiones.resumen_por_sujeto[sujeto] || {}
      render json: limpiar({
        ok:                true,
        resultado:         resu,
        usuario:           current_usuario.to_s,
        sin_novedad:       resumen[:sin_novedad].to_i,
        con_novedad:       resumen[:con_novedad].to_i,
        racha_sin_novedad: resumen[:racha_sin_novedad].to_i,
        lista:             resumen.empty? ? "" : CreacionDinero::Revisiones.lista_de(resumen),
      })
    rescue => e
      Rails.logger.error("[CreacionDineroController#marcar] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/creacion_dinero/listas ──────────────────────────────────────
    # Lista blanca / lista negra armadas con las revisiones.
    def listas
      historial = CreacionDinero::Revisiones.historial
      if historial.nil?
        return render json: {
          ok: true, disponible: false, blanca: [], negra: [],
          mensaje: "Todavía no se creó la tabla de revisiones (db/clickhouse/dashboard_creacion_dinero_revisiones.sql).",
        }
      end

      l = CreacionDinero::Revisiones.listas(CreacionDinero::Revisiones.resumen_por_sujeto(historial))
      render json: limpiar({ ok: true, disponible: true, blanca: l[:blanca], negra: l[:negra] })
    rescue => e
      Rails.logger.error("[CreacionDineroController#listas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/creacion_dinero/export ──────────────────────────────────────
    def export
      f = filtros_actuales
      return error_param(f[:error]) if f[:error]
      res = cargar_filas(f)
      send_xlsx(CreacionDineroExcelBuilder.build(
        filas:        res[:filas],
        estadisticas: estadisticas_de(res[:filas]),
        filtros:      f,
      ))
    rescue => e
      Rails.logger.error("[CreacionDineroController#export] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── POST /api/creacion_dinero/enviar_email ───────────────────────────────
    def enviar_email
      to  = parse_emails(params[:email] || params[:to])
      cc  = parse_emails(params[:cc])
      bcc = parse_emails(params[:bcc])
      return error_param("Indicá al menos un destinatario") if to.empty?

      invalidos = (to + cc + bcc).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Emails inválidos: #{invalidos.join(', ')}") if invalidos.any?

      f = filtros_actuales
      return error_param(f[:error]) if f[:error]
      asunto  = params[:asunto].to_s.strip
      mensaje = MensajeEmailService.normalizar(params[:mensaje])
      usuario = current_usuario.to_s

      job_id = BackgroundEmailJobsHelper.start(label: "CreacionDinero", to: to) do |progress|
        progress.call("cargando_datos")
        res = cargar_filas(f)

        progress.call("construyendo_excel")
        xlsx = CreacionDineroExcelBuilder.build(
          filas:        res[:filas],
          estadisticas: estadisticas_de(res[:filas]),
          filtros:      f,
        )

        progress.call("enviando_a_resend")
        ResendMailerService.send_email(
          to: to, cc: cc, bcc: bcc,
          subject: asunto.empty? ? "Creación de Dinero — #{res[:filas].size} transacciones desde Trump · #{f[:desde]} → #{f[:hasta]}" : asunto,
          html: html_email(res, f, mensaje, usuario),
          attachment_bytes: xlsx[:data],
          attachment_filename: xlsx[:filename],
          progress: progress,
        )
      end

      audit!(
        tipo: "email", modulo: "creacion_dinero",
        accion: "envió el informe a #{to.join(', ')}",
        detalles: { to: to, cc: cc, bcc: bcc, desde: f[:desde], hasta: f[:hasta], job_id: job_id },
      )
      render json: { ok: true, queued: true, job_id: job_id, destinatarios: to, cc: cc, bcc: bcc }, status: :accepted
    rescue => e
      Rails.logger.error("[CreacionDineroController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/creacion_dinero/enviar_email_status/:job_id ─────────────────
    def enviar_email_status
      job = BackgroundEmailJobsHelper.get_status(params[:job_id])
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      render json: BackgroundEmailJobsHelper.serialize(job)
    end

    private

    # ── Carga y filtros ──────────────────────────────────────────────────────

    # Los filtros se capturan en un hash para poder pasárselos al thread del
    # email: dentro del block de BackgroundEmailJobsHelper ya no hay `params`.
    # Devuelve {error:} si algo viene mal formado.
    def filtros_actuales
      desde = params[:desde].to_s.strip
      hasta = params[:hasta].to_s.strip
      hoy   = Date.today
      # Por defecto todo el año en curso: son pocas transacciones (24 entre
      # enero y septiembre de 2026), y el mes solo mostraría un par.
      desde = hoy.strftime("%Y-01-01") if desde.empty?
      hasta = hoy.strftime("%Y-%m-%d") if hasta.empty?
      return { error: "Fecha inválida: usá YYYY-MM-DD" } unless desde.match?(ISODATE) && hasta.match?(ISODATE)
      return { error: "El rango de fechas está invertido" } if desde > hasta

      tipo  = params[:tipo].to_s.strip.downcase
      valor = params[:valor].to_s.strip
      tipo  = "" if valor.empty?
      return { error: "Tipo de búsqueda inválido. Opciones: #{TIPOS_BUSQUEDA.keys.join(', ')}" } if !tipo.empty? && !TIPOS_BUSQUEDA.key?(tipo)
      return { error: "El valor es demasiado largo (máx. #{MAX_LARGO} caracteres)" } if valor.length > MAX_LARGO

      pais = params[:pais].to_s.strip
      pais = "" unless PAISES.include?(pais)

      { desde: desde, hasta: hasta, tipo: tipo, valor: valor, pais: pais }
    end

    def cargar_filas(f)
      sql = QueriesService.format(
        QueriesService::Q_CREACION_DINERO,
        filtro_fecha: filtro_fecha(f),
        filtros:      filtros_sql(f),
        limite:       LIMITE_FILAS,
      )
      rows = ch.query(sql, timeout: 180)

      total = rows.first ? rows.first["total_filas"].to_i : 0
      filas = rows.map do |r|
        {
          fecha:                r["fecha"].to_s,
          fecha_iso:            r["fecha_iso"].to_s,
          tx_id:                r["tx_id"].to_s,
          account_id:           r["account_id"].to_s,
          passenger_id:         r["passenger_id"].to_s,
          sujeto_id:            r["sujeto_id"].to_s,
          tipo_usuario:         r["tipo_usuario"].to_s,
          nombre:               r["nombre"].to_s,
          documento:            r["documento"].to_s,
          telefono:             r["telefono"].to_s,
          email:                r["email"].to_s,
          imei:                 r["imei"].to_s,
          moneda:               r["moneda"].to_s,
          pais:                 r["pais"].to_s,
          pais_perfil:          r["pais_perfil"].to_s,
          tipo_tx:              r["tipo_tx"].to_s,
          transaction_restored: r["transaction_restored"].to_s,
          from_trump:           r["from_trump"].to_s,
          descripcion:          r["descripcion"].to_s,
          valor_tx:             r["valor_tx"].to_f,
        }
      end

      # Marcas del analista pegadas a cada fila. Si la tabla no existe todavía,
      # `historial` devuelve nil y el módulo sigue andando sin marcas.
      historial = CreacionDinero::Revisiones.historial
      estado    = historial ? CreacionDinero::Revisiones.estado_de(filas, CreacionDinero::Revisiones.resumen_por_sujeto(historial)) : {}
      filas.each { |fila| fila[:revision] = estado[fila[:tx_id]] || {} }

      {
        filas:                  filas,
        total_sin_truncar:      total,
        truncado:               total > filas.size,
        revisiones_disponibles: !historial.nil?,
      }
    end

    # Rango sobre wat.created_at en hora Bogotá, `hasta` inclusive.
    def filtro_fecha(f)
      "AND created_at >= toDateTime('#{f[:desde]} 00:00:00', 'America/Bogota') " \
      "AND created_at <  toDateTime('#{f[:hasta]} 00:00:00', 'America/Bogota') + INTERVAL 1 DAY"
    end

    # Condiciones sobre las columnas ya armadas (van al WHERE final de la query).
    def filtros_sql(f)
      conds = []
      conds << "AND pais = '#{esc(f[:pais])}'" unless f[:pais].to_s.empty?

      v = f[:valor].to_s
      case f[:tipo]
      when "id_usuario"
        # Se acepta el id del usuario o el de la billetera (mismo formato).
        conds << "AND (passenger_id = '#{esc(v)}' OR account_id = '#{esc(v)}')"
      when "documento"
        conds << "AND trim(documento) = '#{esc(v)}'"
      when "correo"
        conds << "AND lower(trim(email)) = '#{esc(v.downcase)}'"
      when "imei"
        conds << "AND trim(imei) = '#{esc(v)}'"
      when "celular"
        # El teléfono se guarda con formatos distintos (espacios, guiones,
        # prefijo de país): se comparan solo los dígitos, y con endsWith para
        # que 3001234567 encuentre también a +573001234567.
        digitos = v.gsub(/\D/, "")
        conds << (digitos.length >= 7 ?
          "AND endsWith(replaceRegexpAll(telefono, '[^0-9]', ''), '#{esc(digitos)}')" :
          "AND replaceRegexpAll(telefono, '[^0-9]', '') = '#{esc(digitos)}'")
      end
      conds.join("\n      ")
    end

    # ── Resumen analítico ────────────────────────────────────────────────────
    # Se calcula en Ruby sobre las filas ya cargadas (como máximo LIMITE_FILAS).
    def estadisticas_de(filas)
      con   = filas.count { |f| f.dig(:revision, :resultado) == "con_novedad" }
      sin   = filas.count { |f| f.dig(:revision, :resultado) == "sin_novedad" }
      total = filas.size
      en_negra = filas.count { |f| f.dig(:revision, :lista) == "negra" }

      {
        total:            total,
        con_novedad:      con,
        sin_novedad:      sin,
        sin_revisar:      total - con - sin,
        en_lista_negra:   en_negra,
        usuarios:         filas.map { |f| f[:sujeto_id] }.uniq.size,
        pct_revisado:     total.positive? ? ((con + sin) * 100.0 / total).round(1) : 0.0,
        por_pais:         agrupar(filas) { |f| f[:pais] },
        por_tipo_usuario: agrupar(filas) { |f| f[:tipo_usuario] },
        por_tipo_tx:      agrupar(filas) { |f| f[:tipo_tx] },
        # El valor se suma por moneda: sumar COP con MXN no significa nada.
        # Créditos y débitos por separado porque el signo es lo único que
        # distingue la creación de su reversión.
        valor_por_moneda: filas.group_by { |f| f[:moneda] }.transform_values { |g|
          {
            creado:    g.select { |f| f[:valor_tx].positive? }.sum { |f| f[:valor_tx] }.round(2),
            debitado:  g.select { |f| f[:valor_tx].negative? }.sum { |f| f[:valor_tx] }.round(2),
            neto:      g.sum { |f| f[:valor_tx] }.round(2),
            cantidad:  g.size,
          }
        }.sort_by { |_, v| -v[:cantidad] }.to_h,
        top_usuarios:     filas.group_by { |f| f[:sujeto_id] }.map { |sujeto, g|
          {
            sujeto_id:    sujeto,
            nombre:       g.first[:nombre],
            tipo_usuario: g.first[:tipo_usuario],
            pais:         g.first[:pais],
            moneda:       g.first[:moneda],
            cantidad:     g.size,
            valor:        g.sum { |f| f[:valor_tx] }.round(2),
            lista:        g.first.dig(:revision, :lista).to_s,
          }
        }.sort_by { |t| [-t[:valor].abs, -t[:cantidad]] }.first(10),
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

    def html_email(res, f, mensaje_usuario, usuario)
      st = estadisticas_de(res[:filas])
      busqueda = f[:tipo].to_s.empty? ? "" : "#{TIPOS_BUSQUEDA[f[:tipo]]}: #{ERB::Util.h(f[:valor])}."
      <<~HTML
        <div style="font-family:Arial,Helvetica,sans-serif;color:#111827">
          <h2 style="margin:0 0 12px;font-size:18px">Creación de Dinero</h2>
          <p style="margin:0 0 12px;font-size:14px;line-height:1.5">
            Transacciones de billetera creadas desde Trump entre #{f[:desde]} y #{f[:hasta]}.
            #{f[:pais].to_s.empty? ? 'Todos los países.' : "País: #{ERB::Util.h(f[:pais])}."}
            #{busqueda}
          </p>
          #{MensajeEmailService.bloque(mensaje_usuario)}
          <table style="border-collapse:collapse;font-size:14px;margin:0 0 16px">
            <tr><td style="padding:4px 12px 4px 0">Transacciones</td><td><strong>#{st[:total]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Usuarios distintos</td><td><strong>#{st[:usuarios]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Marcadas Con Novedad</td><td><strong>#{st[:con_novedad]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Marcadas Sin Novedad</td><td><strong>#{st[:sin_novedad]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Sin revisar</td><td><strong>#{st[:sin_revisar]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">De usuarios en lista negra</td><td><strong style="color:#991B1B">#{st[:en_lista_negra]}</strong></td></tr>
          </table>
          #{res[:truncado] ? "<p style=\"margin:0 0 12px;font-size:13px;color:#B45309\">La vista está truncada al tope de #{LIMITE_FILAS} filas; el total real es #{res[:total_sin_truncar]}.</p>" : ''}
          <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">
            📎 <strong>Adjunto:</strong> Excel con el detalle transacción por transacción y la hoja de resumen.<br>
            Generado por #{ERB::Util.h(usuario)} desde el portal de Monitoreo.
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

    def validar_rol_creacion_dinero
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end
