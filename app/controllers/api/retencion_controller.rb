# app/controllers/api/retencion_controller.rb
# ════════════════════════════════════════════════════════════════════════
# MOTOR DE RETENCIÓN
#
# Pagos del descuento de retención al piloto (transacción
# WalletAccountTransactionBookingPssgRetentionDiscount), con el viaje que los
# originó y el pasajero que recibió el descuento.
#
# El módulo AUDITA, no filtra: trae todos los pagos del período y agrega
# columnas que dicen si cada uno cumplió cada regla de la campaña. Si sólo
# devolviera los que cumplen, un pago que se salió de las reglas desaparecería
# del reporte y nadie se enteraría — que es justo lo que hay que detectar al
# validar una campaña. El filtro "Cumple todas" está disponible para acotar.
#
# Las reglas son CONFIGURABLES desde la interfaz (días de inactividad, días de
# retención previa, valor esperado y tipos de servicio permitidos) porque cada
# campaña las define distinto; los valores por defecto son los de la campaña de
# Nicaragua de agosto 2026.
#
# Roles: admin / monitoreo / financiero / it_tech.
# ════════════════════════════════════════════════════════════════════════
module Api
  class RetencionController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_retencion

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze

    LIMITE_FILAS = 20_000

    # ── Valores por defecto: campaña Motor de Retención Nicaragua, agosto 2026 ──
    #   13 al 31 de agosto · 30 días sin usar la app · excluir con retención en
    #   los últimos 20 días · Picap Moto y Picap Carro · C$12.
    DEFAULTS = {
      pais:                  "NI",
      tz:                    "America/Managua",
      dias_inactividad:      30,
      dias_retencion_previa: 20,
      valor_cents:           1200,
      servicios:             ["Picap Moto", "Picap Carro"],
    }.freeze

    # Zona horaria por país, para que la ventana de vigencia se lea en hora
    # local: "hasta el 31 a las 11:59 p.m." significa hora de Nicaragua.
    TZ_POR_PAIS = {
      "NI" => "America/Managua",
      "CO" => "America/Bogota",
      "MX" => "America/Mexico_City",
      "GT" => "America/Guatemala",
    }.freeze

    # Ventana hacia atrás para buscar el último servicio finalizado del pasajero.
    # 400 días cubre cualquier regla de inactividad razonable sin escanear
    # `bookings` entera.
    LOOKBACK_DIAS = 400

    COLUMNAS = [
      ["fecha_de_pago",               "Fecha de Pago"],
      ["fecha_servicio",              "Fecha del Servicio"],
      ["id_servicio",                 "ID del Servicio"],
      ["id_pasajero",                 "ID del Pasajero"],
      ["nombre_pasajero",             "Nombre del Pasajero"],
      ["id_piloto",                   "ID del Piloto"],
      ["nombre_piloto",               "Nombre del Piloto"],
      ["tipo_servicio",               "Tipo de Servicio"],
      ["pais",                        "País"],
      ["ciudad",                      "Ciudad"],
      ["medio_de_pago",               "Medio de Pago"],
      ["descripcion_pago",            "Descripción del Pago"],
      ["valor_pago_recibido",         "Valor de Pago Recibido"],
      ["final_cost",                  "Final Cost"],
      ["moneda",                      "Moneda"],
      ["dias_sin_usar_app",           "Días sin Usar la App"],
      ["cumple_inactividad",          "Cumple Inactividad"],
      ["dias_desde_retencion_previa", "Días desde Retención Previa"],
      ["cumple_sin_retencion_previa", "Cumple sin Retención Previa"],
      ["cumple_tipo_servicio",        "Cumple Tipo de Servicio"],
      ["cumple_valor",                "Cumple Valor"],
      ["descuento_en_viaje",          "Descuento en el Viaje"],
      ["cuadra_con_el_viaje",         "Cuadra con el Viaje"],
      ["cumple_todas",                "Cumple Todas"],
      ["id_transaccion",              "ID de la Transacción"],
    ].freeze

    BOOLEANAS = %w[cumple_inactividad cumple_sin_retencion_previa cumple_tipo_servicio
                   cumple_valor cuadra_con_el_viaje cumple_todas].freeze

    # ── GET /api/retencion/cargar ────────────────────────────────────────────
    def cargar
      f   = filtros_actuales
      res = cargar_filas(f)

      render json: limpiar({
        ok:            true,
        filtros:       f,
        defaults:      DEFAULTS,
        filas:         res[:filas],
        total:         res[:filas].size,
        truncado:      res[:truncado],
        limite:        LIMITE_FILAS,
        estadisticas:  estadisticas_de(res[:filas]),
        paises:        TZ_POR_PAIS.keys,
        ciudades:      res[:filas].map { |x| x[:ciudad] }.reject(&:empty?).uniq.sort,
        servicios:     res[:filas].map { |x| x[:tipo_servicio] }.reject(&:empty?).uniq.sort,
      })
    rescue => e
      Rails.logger.error("[RetencionController#cargar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # ── GET /api/retencion/export_csv ────────────────────────────────────────
    # Separador ';' porque Excel es-CO abre con ',' todo en una sola columna.
    def export_csv
      filas = cargar_filas(filtros_actuales)[:filas]

      csv_str = CSV.generate(col_sep: ";", force_quotes: true) do |csv|
        csv << COLUMNAS.map(&:last)
        filas.each { |x| csv << COLUMNAS.map { |k, _| celda_csv(x, k) } }
      end

      nombre = "motor_retencion_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv"
      audit!(tipo: "export", modulo: "retencion", accion: "descargó #{nombre}",
             detalles: { filename: nombre, filas: filas.size })
      # BOM para que Excel reconozca UTF-8 y no rompa los acentos.
      send_data "﻿#{csv_str}", filename: nombre,
                type: "text/csv; charset=utf-8", disposition: "attachment"
    rescue => e
      Rails.logger.error("[RetencionController#export_csv] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/retencion/export ────────────────────────────────────────────
    def export
      f     = filtros_actuales
      filas = cargar_filas(f)[:filas]
      send_xlsx(RetencionExcelBuilder.build(
        filas: filas, estadisticas: estadisticas_de(filas), filtros: f,
      ))
    rescue => e
      Rails.logger.error("[RetencionController#export] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── POST /api/retencion/enviar_email ─────────────────────────────────────
    def enviar_email
      to  = parse_emails(params[:to])
      cc  = parse_emails(params[:cc])
      bcc = parse_emails(params[:bcc])
      return error_param("Indicá al menos un destinatario") if to.empty?

      invalidos = (to + cc + bcc).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Emails inválidos: #{invalidos.join(', ')}") if invalidos.any?

      f = filtros_actuales
      job_id = BackgroundEmailJobsHelper.start(label: "MotorRetencion", to: to) do |progress|
        progress.call("cargando_datos")
        filas = cargar_filas(f)[:filas]
        st    = estadisticas_de(filas)

        progress.call("construyendo_excel")
        xlsx = RetencionExcelBuilder.build(filas: filas, estadisticas: st, filtros: f)

        progress.call("enviando_a_resend")
        ResendMailerService.send_email(
          to: to, cc: cc, bcc: bcc,
          subject: "Motor de Retención — #{st[:total]} pagos · #{st[:no_cumplen]} fuera de las reglas",
          html: html_email(st, f),
          attachment_bytes: xlsx[:data], attachment_filename: xlsx[:filename],
        )
      end

      audit!(tipo: "email", modulo: "retencion",
             accion: "envió el informe a #{to.join(', ')}", detalles: { to: to, cc: cc, bcc: bcc })
      render json: { ok: true, queued: true, job_id: job_id }, status: :accepted
    rescue => e
      Rails.logger.error("[RetencionController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/retencion/enviar_email_status/:job_id ───────────────────────
    def enviar_email_status
      job = BackgroundEmailJobsHelper.get_status(params[:job_id])
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      render json: BackgroundEmailJobsHelper.serialize(job)
    end

    private

    # ── Filtros ──────────────────────────────────────────────────────────────
    # Se capturan en un hash para poder pasárselos al thread del email, donde ya
    # no hay `params`.
    def filtros_actuales
      # Hay que distinguir el parámetro AUSENTE del parámetro VACÍO: ausente
      # significa "no me dijeron nada, usá el default (Nicaragua)", mientras que
      # vacío es lo que manda el selector cuando eligen "Todos". Tratarlos igual
      # hacía que una llamada sin `pais` trajera todos los países.
      raw  = params[:pais]
      pais = raw.nil? ? DEFAULTS[:pais] : raw.to_s.strip.upcase
      pais = DEFAULTS[:pais] unless pais.empty? || TZ_POR_PAIS.key?(pais)

      {
        pais:                  pais,
        ciudad:                params[:ciudad].to_s.strip,
        # Con país = todos no hay una zona horaria "correcta"; se usa la del
        # default para que la ventana de vigencia siga siendo determinística.
        tz:                    TZ_POR_PAIS[pais] || DEFAULTS[:tz],
        # Vigencia de la campaña = fecha del PAGO.
        vig_desde:             fecha(params[:vig_desde], Date.today - 30),
        vig_hasta:             fecha(params[:vig_hasta], Date.today),
        # Fecha del SERVICIO: filtro aparte, opcional.
        serv_desde:            fecha(params[:serv_desde], nil),
        serv_hasta:            fecha(params[:serv_hasta], nil),
        cumple:                %w[si no].include?(params[:cumple].to_s) ? params[:cumple].to_s : "",
        q:                     params[:q].to_s.strip,
        dias_inactividad:      entero(params[:dias_inactividad],      DEFAULTS[:dias_inactividad]),
        dias_retencion_previa: entero(params[:dias_retencion_previa], DEFAULTS[:dias_retencion_previa]),
        valor_cents:           entero(params[:valor_cents],           DEFAULTS[:valor_cents]),
        servicios:             lista_servicios,
      }
    end

    def fecha(v, defecto)
      s = v.to_s.strip
      return s if s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      defecto.is_a?(Date) ? defecto.strftime("%Y-%m-%d") : defecto
    end

    def entero(v, defecto)
      n = v.to_s.gsub(/[^\d]/, "")
      n.empty? ? defecto : n.to_i
    end

    def lista_servicios
      raw = params[:servicios]
      lista = raw.is_a?(Array) ? raw : raw.to_s.split("|")
      lista = lista.map { |s| s.to_s.strip }.reject(&:empty?)
      lista.empty? ? DEFAULTS[:servicios] : lista
    end

    # ── Carga ────────────────────────────────────────────────────────────────
    def cargar_filas(f)
      sql = QueriesService.format(
        QueriesService::Q_MOTOR_RETENCION,
        tz:                    f[:tz],
        vig_desde:             f[:vig_desde],
        vig_hasta:             f[:vig_hasta],
        lookback_dias:         LOOKBACK_DIAS,
        dias_inactividad:      f[:dias_inactividad],
        dias_retencion_previa: f[:dias_retencion_previa],
        valor_cents:           f[:valor_cents],
        servicios_permitidos:  f[:servicios].map { |s| "'#{esc(s)}'" }.join(", "),
        filtro_pais:           f[:pais].empty? ? "" : "AND b.pais = '#{esc(f[:pais])}'",
        filtro_ciudad:         f[:ciudad].empty? ? "" : "AND b.ciudad = '#{esc(f[:ciudad])}'",
        filtro_fecha_servicio: filtro_fecha_servicio(f),
        filtro_busqueda:       filtro_busqueda(f),
        filtro_cumple:         filtro_cumple(f),
        limite:                LIMITE_FILAS + 1,
      )
      rows = ch.query(sql, timeout: 300)

      truncado = rows.size > LIMITE_FILAS
      filas = rows.first(LIMITE_FILAS).map do |r|
        h = {}
        COLUMNAS.each do |k, _|
          h[k.to_sym] = if BOOLEANAS.include?(k)
                          r[k].to_s == "1" || r[k] == true
                        elsif %w[valor_pago_recibido final_cost descuento_en_viaje].include?(k)
                          r[k].to_f
                        elsif %w[dias_sin_usar_app dias_desde_retencion_previa].include?(k)
                          r[k].nil? || r[k].to_s.empty? ? nil : r[k].to_i
                        else
                          r[k].to_s
                        end
        end
        h[:ciudad_cruda] = r["ciudad_cruda"].to_s
        h
      end

      { filas: filas, truncado: truncado }
    end

    def filtro_fecha_servicio(f)
      d, h = f[:serv_desde], f[:serv_hasta]
      return "" if d.nil? && h.nil?
      partes = []
      partes << "toDate(b.ts_servicio) >= toDate('#{esc(d)}')" if d
      partes << "toDate(b.ts_servicio) <= toDate('#{esc(h)}')" if h
      "AND #{partes.join(' AND ')}"
    end

    # Un solo cuadro de búsqueda que pega contra los tres ids: el analista tiene
    # el id a mano y no siempre sabe cuál de los tres es.
    def filtro_busqueda(f)
      q = f[:q]
      return "" if q.empty?
      e = esc(q)
      "AND (b.booking_id = '#{e}' OR b.passenger_id = '#{e}' OR b.driver_id = '#{e}' " \
      "OR p.id_transaccion = '#{e}')"
    end

    def filtro_cumple(f)
      case f[:cumple]
      when "si" then "AND (cumple_inactividad AND cumple_sin_retencion_previa AND cumple_tipo_servicio AND cumple_valor)"
      when "no" then "AND NOT (cumple_inactividad AND cumple_sin_retencion_previa AND cumple_tipo_servicio AND cumple_valor)"
      else ""
      end
    end

    # ── Resumen estadístico ──────────────────────────────────────────────────
    # Se calcula en Ruby sobre las filas ya cargadas: son como máximo
    # LIMITE_FILAS y evita una segunda vuelta a ClickHouse.
    #
    # "Ganadores" = pasajeros distintos que recibieron el descuento. No es lo
    # mismo que la cantidad de pagos: si un pasajero recibiera dos, contarlo dos
    # veces inflaría el alcance de la campaña.
    def estadisticas_de(filas)
      total   = filas.size
      cumplen = filas.count { |f| f[:cumple_todas] }
      no      = total - cumplen

      pagado_si = filas.select { |f| f[:cumple_todas] }.sum { |f| f[:valor_pago_recibido] }
      pagado_no = filas.reject { |f| f[:cumple_todas] }.sum { |f| f[:valor_pago_recibido] }

      {
        total:               total,
        ganadores:           filas.map { |f| f[:id_pasajero] }.reject(&:empty?).uniq.size,
        pilotos:             filas.map { |f| f[:id_piloto] }.reject(&:empty?).uniq.size,
        cumplen:             cumplen,
        no_cumplen:          no,
        pct_cumplen:         pct(cumplen, total),
        pct_no_cumplen:      pct(no, total),
        moneda:              filas.map { |f| f[:moneda] }.reject(&:empty?).first.to_s,
        pagado_total:        pagado_si + pagado_no,
        pagado_cumplen:      pagado_si,
        pagado_no_cumplen:   pagado_no,
        pct_pagado_no:       pct(pagado_no, pagado_si + pagado_no),
        # Desglose de POR QUÉ no cumplen. Un mismo pago puede romper más de una
        # regla, así que estos no suman `no_cumplen`.
        rompen: {
          "Inactividad"        => contar(filas) { |f| !f[:cumple_inactividad] },
          "Retención previa"   => contar(filas) { |f| !f[:cumple_sin_retencion_previa] },
          "Tipo de servicio"   => contar(filas) { |f| !f[:cumple_tipo_servicio] },
          "Valor de la campaña" => contar(filas) { |f| !f[:cumple_valor] },
          "No cuadra con el viaje" => contar(filas) { |f| !f[:cuadra_con_el_viaje] },
        },
        por_pais:            agrupar(filas) { |f| f[:pais] },
        por_ciudad:          agrupar(filas) { |f| f[:ciudad] },
        por_servicio:        agrupar(filas) { |f| f[:tipo_servicio] },
        # Distribución de días sin usar la app: muestra de un vistazo si la
        # regla de inactividad se está respetando.
        dias_inactividad: {
          "0 a 7 días"    => contar(filas) { |f| f[:dias_sin_usar_app] && f[:dias_sin_usar_app] <= 7 },
          "8 a 29 días"   => contar(filas) { |f| f[:dias_sin_usar_app] && f[:dias_sin_usar_app].between?(8, 29) },
          "30 días o más" => contar(filas) { |f| f[:dias_sin_usar_app] && f[:dias_sin_usar_app] >= 30 },
          "Sin viaje previo" => contar(filas) { |f| f[:dias_sin_usar_app].nil? },
        },
      }
    end

    def contar(filas, &blk) = filas.count(&blk)

    def pct(parte, total)
      return 0.0 unless total.to_f.positive?
      (parte * 100.0 / total).round(1)
    end

    # { valor => {total:, cumplen:, no_cumplen:, pagado:} }
    def agrupar(filas)
      filas.group_by { |f| yield(f) }.transform_values { |g|
        c = g.count { |f| f[:cumple_todas] }
        { total: g.size, cumplen: c, no_cumplen: g.size - c,
          pagado: g.sum { |f| f[:valor_pago_recibido] }.round(2) }
      }.sort_by { |_, v| -v[:total] }.to_h
    end

    # ── Varios ───────────────────────────────────────────────────────────────
    def celda_csv(fila, clave)
      v = fila[clave.to_sym]
      return (v ? "Sí" : "No") if BOOLEANAS.include?(clave)
      v
    end

    def html_email(st, f)
      <<~HTML
        <div style="font-family:Arial,Helvetica,sans-serif;color:#111827">
          <h2 style="margin:0 0 12px;font-size:18px">Motor de Retención</h2>
          <p style="margin:0 0 12px;font-size:14px;line-height:1.5">
            Vigencia de la campaña: #{f[:vig_desde]} a #{f[:vig_hasta]}.
            #{f[:pais].to_s.empty? ? 'Todos los países.' : "País: #{f[:pais]}."}
            #{f[:ciudad].to_s.empty? ? '' : "Ciudad: #{f[:ciudad]}."}
          </p>
          <p style="margin:0 0 12px;font-size:13px;color:#6B7280">
            Reglas aplicadas: #{f[:dias_inactividad]} días sin usar la app ·
            sin retención en #{f[:dias_retencion_previa]} días ·
            valor #{f[:valor_cents] / 100.0} · servicios: #{f[:servicios].join(', ')}.
          </p>
          <table style="border-collapse:collapse;font-size:14px;margin:0 0 16px">
            <tr><td style="padding:4px 12px 4px 0">Pagos</td><td><strong>#{st[:total]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Ganadores (pasajeros distintos)</td><td><strong>#{st[:ganadores]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Cumplen todas las reglas</td><td><strong>#{st[:cumplen]} (#{st[:pct_cumplen]}%)</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">NO cumplen</td><td><strong style="color:#B91C1C">#{st[:no_cumplen]} (#{st[:pct_no_cumplen]}%)</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Pagado a los que cumplían</td><td><strong>#{st[:pagado_cumplen].round} #{st[:moneda]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Pagado a los que NO cumplían</td><td><strong style="color:#B91C1C">#{st[:pagado_no_cumplen].round} #{st[:moneda]} (#{st[:pct_pagado_no]}%)</strong></td></tr>
          </table>
          <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">
            📎 <strong>Adjunto:</strong> Excel con el resumen y el detalle pago por pago.
          </p>
        </div>
      HTML
    end

    def parse_emails(v)
      Array(v.is_a?(String) ? v.split(/[,;\s]+/) : v).map { |e| e.to_s.strip }.reject(&:empty?)
    end

    def esc(v) = QueriesService.lit(v)

    def error_param(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    def validar_rol_retencion
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end
