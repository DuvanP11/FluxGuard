# app/controllers/api/comision_recaudo_cv_controller.rb
# Comisión por Recaudo CV — informe de facturación de Cruz Verde (2 hojas).
#
# Réplica de la plantilla "Informe Comisión por Recaudo Cruz Verde - Marzo.xlsx".
#
# Endpoints:
#   GET  /api/comision_recaudo_cv/estadisticas       → KPIs + resumen + filas
#   GET  /api/comision_recaudo_cv/informe_general    → Excel 2 hojas (async + download)
#   GET  /api/comision_recaudo_cv/job_status/:job_id → polling
#
# Roles: admin / monitoreo / financiero.

module Api
  class ComisionRecaudoCvController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_comision_recaudo_cv

    # v3.3.158: + comercial / pibox / operaciones — el módulo "Cruz Verde" del
    # sidebar les abre este submódulo sin darles el grupo Informes. Espejado
    # en aplicarRol() (sbg-cruz-verde); si cambia uno, cambiar el otro.
    ROLES_PERMITIDOS = %w[admin monitoreo financiero comercial pibox operaciones it_tech].freeze
    LIMIT_UI         = 5_000

    # Regla de comisión, la misma que la fórmula de la columna E del Excel:
    # =SI(O(D<=150000;D>1500000);0%;0,2%)
    UMBRAL_MIN = 150_000.0
    UMBRAL_MAX = 1_500_000.0
    TARIFA     = 0.002
    IVA_PCT    = 0.19

    @@jobs = {}
    @@jobs_mutex = Mutex.new
    JOB_TTL_SEC = 1_800

    MESES_ES = {
      1 => "enero", 2 => "febrero", 3 => "marzo", 4 => "abril",
      5 => "mayo", 6 => "junio", 7 => "julio", 8 => "agosto",
      9 => "septiembre", 10 => "octubre", 11 => "noviembre", 12 => "diciembre",
    }.freeze

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/comision_recaudo_cv/estadisticas
    # ──────────────────────────────────────────────────────────────────────

    def estadisticas
      f = filtros
      cache_key = "estadisticas_#{f.values.join('|')}"
      hit = buscar_job_done(cache_key)
      return render(json: hit[:result]) if hit

      job_id = lanzar_job(cache_key, "estadisticas", f) do
        filas = ejecutar_query(f)
        construir_estadisticas(f, filas)
      end

      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    rescue => e
      Rails.logger.error("[ComisionRecaudoCv#estadisticas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/comision_recaudo_cv/informe_general
    # ──────────────────────────────────────────────────────────────────────

    def informe_general
      if params[:download].to_s == "1" && params[:job_id].present?
        return _descargar_excel(params[:job_id].to_s)
      end

      f = filtros
      cache_key = "informe_general_#{f.values.join('|')}"
      hit = buscar_job_done(cache_key)
      if hit
        job_id = @@jobs_mutex.synchronize do
          @@jobs.find { |_, j| j[:cache_key] == cache_key && j[:status] == :done }&.first
        end
        return render(json: { ok: true, async: false, job_id: job_id, status: "done",
                              listo_para_descargar: true })
      end

      job_id = lanzar_job(cache_key, "informe_general", f) do
        filas = ejecutar_query(f)
        stats = construir_estadisticas(f, filas)
        excel = ComisionRecaudoCvExcelBuilder.build(
          desde:    f[:desde],
          hasta:    f[:hasta],
          filas:    filas,
          compania: stats[:resumen][:compania],
        )
        {
          ok:                   true,
          async:                false,
          desde:                f[:desde],
          hasta:                f[:hasta],
          total_filas:          filas.size,
          excel_bytes:          excel[:data],
          excel_filename:       excel[:filename],
          listo_para_descargar: true,
        }
      end

      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    rescue => e
      Rails.logger.error("[ComisionRecaudoCv#informe_general] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/comision_recaudo_cv/job_status/:job_id
    # ──────────────────────────────────────────────────────────────────────

    def job_status
      job_id = params[:job_id].to_s
      cleanup_old_jobs
      @@jobs_mutex.synchronize do
        job = @@jobs[job_id]
        return render(json: { ok: false, error: "Job no encontrado o expirado (>30 min)" }, status: :not_found) if job.nil?
        case job[:status]
        when :done
          if job[:kind] == "informe_general" && job[:result][:excel_bytes]
            render json: job[:result].except(:excel_bytes).merge(job_id: job_id, listo_para_descargar: true)
          else
            render json: job[:result]
          end
        when :error
          render json: { ok: false, error: job[:error], job_id: job_id }, status: :internal_server_error
        else
          render json: {
            ok: true, async: true, status: "running",
            elapsed_sec: (Time.now - job[:t0]).round(1),
            job_id: job_id, kind: job[:kind],
          }, status: :accepted
        end
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # POST /api/comision_recaudo_cv/enviar_email
    # ──────────────────────────────────────────────────────────────────────

    def enviar_email
      to_list  = parse_email_list(params[:email] || params[:to])
      cc_list  = parse_email_list(params[:cc])
      bcc_list = parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      usuario  = current_usuario.to_s
      f        = filtros

      if to_list.empty?
        return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request)
      end

      invalid = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      if invalid.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalid.join(', ')}" }, status: :bad_request)
      end

      BackgroundMailerHelper.run("ComisionRecaudoCV") do
        filas = ejecutar_query(f)
        stats = construir_estadisticas(f, filas)
        excel = ComisionRecaudoCvExcelBuilder.build(
          desde:    f[:desde],
          hasta:    f[:hasta],
          filas:    filas,
          compania: stats[:resumen][:compania],
        )

        subject_default = "Comisión por Recaudo #{stats[:resumen][:compania]} · #{f[:desde]} → #{f[:hasta]}"

        ResendMailerService.send_email(
          to:                  to_list,
          cc:                  cc_list,
          bcc:                 bcc_list,
          subject:             asunto.empty? ? subject_default : asunto,
          html:                construir_html_email(stats, mensaje, usuario),
          attachment_bytes:    excel[:data],
          attachment_filename: excel[:filename],
        )
      end

      render json: {
        ok: true,
        queued: true,
        destinatarios: to_list,
        cc: cc_list, bcc: bcc_list,
        mensaje: "Informe en proceso. El email con el Excel llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[ComisionRecaudoCv#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    def parse_email_list(value)
      return [] if value.blank?
      list = value.is_a?(Array) ? value : value.to_s.split(/[,;\n]+/)
      list.map { |s| s.to_s.strip }.reject(&:empty?).uniq
    end

    # Email corporativo: un cuadro por mes, igual que la hoja Resumen.
    def construir_html_email(stats, mensaje_usuario, autor)
      money = ->(n) {
        entero, dec = format("%.2f", n.to_f.abs).split(".")
        "$ #{entero.gsub(/\B(?=(\d{3})+(?!\d))/, '.')},#{dec}"
      }

      meses = stats[:por_mes] || []
      bloques = (meses.size > 1 ? meses : [stats[:resumen].merge(periodo_txt: stats[:resumen][:periodo_txt])])

      cuadros = bloques.map { |b|
        <<~BLOQUE
          <table width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse;font-size:14px;margin-bottom:18px;border:1px solid #333;">
            <tr><td colspan="2" style="background:#7030A0;color:#FFFFFF;font-weight:bold;font-style:italic;text-align:center;padding:8px;border-bottom:1px solid #333;">
              #{ERB::Util.h(b[:compania] || stats[:resumen][:compania])}</td></tr>
            <tr><td colspan="2" style="font-weight:bold;text-align:center;padding:7px;border-bottom:1px solid #333;">
              #{ERB::Util.h(b[:periodo_txt])}</td></tr>
            <tr><td style="padding:6px 12px;border-right:1px solid #333;border-bottom:1px solid #333;">Comisión recaudo sin IVA</td>
                <td style="padding:6px 12px;text-align:right;border-bottom:1px solid #333;width:170px;">#{money.call(b[:antes_iva])}</td></tr>
            <tr><td style="padding:6px 12px;border-right:1px solid #333;border-bottom:1px solid #333;">IVA</td>
                <td style="padding:6px 12px;text-align:right;border-bottom:1px solid #333;">#{money.call(b[:iva])}</td></tr>
            <tr style="font-weight:bold;font-style:italic;">
                <td style="padding:7px 12px;border-right:1px solid #333;text-align:center;">Valor total + IVA de la factura:</td>
                <td style="padding:7px 12px;text-align:right;">#{money.call(b[:total])}</td></tr>
          </table>
        BLOQUE
      }.join

      total_general = meses.size > 1 ? <<~TOTAL : ""
        <table width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse;font-size:14px;border:2px solid #4C1D95;">
          <tr><td colspan="2" style="background:#4C1D95;color:#FFFFFF;font-weight:bold;text-align:center;padding:8px;">TOTAL DEL PERÍODO</td></tr>
          <tr><td style="padding:6px 12px;border-right:1px solid #333;border-bottom:1px solid #333;">Comisión recaudo sin IVA</td>
              <td style="padding:6px 12px;text-align:right;border-bottom:1px solid #333;width:170px;">#{money.call(stats[:resumen][:antes_iva])}</td></tr>
          <tr><td style="padding:6px 12px;border-right:1px solid #333;border-bottom:1px solid #333;">IVA</td>
              <td style="padding:6px 12px;text-align:right;border-bottom:1px solid #333;">#{money.call(stats[:resumen][:iva])}</td></tr>
          <tr style="font-weight:bold;"><td style="padding:7px 12px;border-right:1px solid #333;text-align:center;">Valor total + IVA de la factura:</td>
              <td style="padding:7px 12px;text-align:right;">#{money.call(stats[:resumen][:total])}</td></tr>
        </table>
      TOTAL

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;background:#F8F7FB;margin:0;padding:24px;">
          <div style="max-width:620px;margin:0 auto;background:#FFFFFF;border-radius:12px;overflow:hidden;box-shadow:0 4px 16px rgba(30,19,51,0.08);">
            <div style="background:linear-gradient(135deg,#7030A0 0%,#4C1D95 100%);padding:26px 30px;">
              <h1 style="margin:0;color:#FFFFFF;font-size:19px;">Informe facturación (Costo de Comisión por Recaudo)</h1>
              <p style="margin:6px 0 0 0;color:#E9D5FF;font-size:13px;">#{stats[:desde]} → #{stats[:hasta]}</p>
            </div>
            <div style="padding:26px 30px;">
              #{MensajeEmailService.bloque(mensaje_usuario)}
              #{cuadros}
              #{total_general}
              <p style="color:#666;font-size:12px;margin-top:22px;">
                #{(stats.dig(:kpis, :servicios) || 0)} servicios en el período. El Excel con el detalle completo
                y el resumen por mes está adjunto.
              </p>
              <p style="color:#999;font-size:11px;margin-top:8px;">Generado por #{ERB::Util.h(autor)} · Portal Picap Monitoreo</p>
            </div>
          </div>
        </body></html>
      HTML
    end

    # ──────────────────────────────────────────────────────────────────────
    # Query
    # ──────────────────────────────────────────────────────────────────────

    def ejecutar_query(f)
      sql = QueriesService.format(
        QueriesService::Q_COMISION_RECAUDO_CV,
        fecha_desde:      f[:desde],
        fecha_hasta:      f[:hasta],
        filtro_compania:  f[:compania].empty? ? "" : "AND c.name LIKE '%#{esc(f[:compania])}%'",
        filtro_servicio:  f[:id_servicio].empty? ? "" : "AND b._id = '#{esc(f[:id_servicio])}'",
      )
      t0 = Time.now
      Rails.logger.info("[ComisionRecaudoCv] Query inicio (#{f[:desde]} → #{f[:hasta]})")
      rows = ch.query(sql, timeout: 600)
      Rails.logger.info("[ComisionRecaudoCv] Query OK: #{rows.size} filas en #{(Time.now - t0).round(1)}s")
      rows
    end

    # Los filtros entran a un LIKE / igualdad dentro del SQL, así que se les
    # quita todo lo que pueda cerrar el literal o comentar el resto.
    # v3.3.170 (incidente 2026-10-01): esta función tenía su propia versión del
    # escape — `gsub("'", "''")` — que es exactamente la que el incidente probó
    # insuficiente en ClickHouse: un `\'` en la entrada reabre la inyección.
    # Había SEIS copias distintas repartidas por los controllers y arreglar una
    # no arreglaba las otras. Ahora todas delegan en el único escape auditado.
    def esc(valor) = QueriesService.lit(valor)

    # ──────────────────────────────────────────────────────────────────────
    # Stats — misma aritmética que las fórmulas del Excel
    # ──────────────────────────────────────────────────────────────────────

    # =SI(O(D<=150000;D>1500000);0%;0,2%)
    def porcentaje(recaudo)
      (recaudo <= UMBRAL_MIN || recaudo > UMBRAL_MAX) ? 0.0 : TARIFA
    end

    def construir_estadisticas(f, filas)
      total_recaudo  = 0.0
      comision_total = 0.0
      con_comision   = 0
      por_compania   = Hash.new { |h, k| h[k] = { servicios: 0, recaudo: 0.0, comision: 0.0 } }
      por_mes        = Hash.new { |h, k| h[k] = { servicios: 0, recaudo: 0.0, comision: 0.0 } }

      filas.each do |r|
        recaudo  = r["recaudo"].to_f
        pct      = porcentaje(recaudo)
        comision = recaudo * pct

        total_recaudo  += recaudo
        comision_total += comision
        con_comision   += 1 if pct > 0

        emp = r["compania"].to_s
        por_compania[emp][:servicios] += 1
        por_compania[emp][:recaudo]   += recaudo
        por_compania[emp][:comision]  += comision

        if (d = parse_fecha(r["fecha"]))
          k = format("%04d-%02d", d.year, d.month)
          por_mes[k][:servicios] += 1
          por_mes[k][:recaudo]   += recaudo
          por_mes[k][:comision]  += comision
        end
      end

      # El Excel calcula G = F/1,19 y H = G*19%, así que el total vuelve a ser F.
      antes_iva = comision_total / (1 + IVA_PCT)
      iva       = antes_iva * IVA_PCT
      total_fac = antes_iva + iva

      fechas  = filas.map { |r| parse_fecha(r["fecha"]) }.compact.sort
      periodo = fechas.first ? MESES_ES[fechas.first.month] : MESES_ES[(Date.parse(f[:desde]).month rescue 1)]

      # Nombre para el encabezado morado: si todo es de una sola compañía se usa
      # esa; si hay varias, el nombre del grupo.
      nombres  = por_compania.keys.reject(&:empty?)
      compania = nombres.size == 1 ? nombres.first.upcase : "CRUZ VERDE"

      limpiar({
        ok: true,
        async: false,
        desde: f[:desde],
        hasta: f[:hasta],
        filtros: { compania: f[:compania], id_servicio: f[:id_servicio] },
        kpis: {
          servicios:        filas.size,
          servicios_con_comision: con_comision,
          servicios_sin_comision: filas.size - con_comision,
          total_recaudo:    total_recaudo.round(2),
          comision_total:   comision_total.round(2),
        },
        resumen: {
          compania:     compania,
          periodo:      periodo,
          periodo_txt:  "Período #{periodo}",
          antes_iva:    antes_iva.round(2),
          iva:          iva.round(2),
          total:        total_fac.round(2),
        },
        por_compania: por_compania.map { |emp, v|
          { compania: emp, servicios: v[:servicios],
            recaudo: v[:recaudo].round(2), comision: v[:comision].round(2) }
        }.sort_by { |h| -h[:recaudo] },
        # Un resumen de facturación por cada mes del rango: es lo que se apila en
        # la hoja Resumen del Excel y en las tarjetas del portal.
        por_mes: por_mes.map { |k, v|
          m_antes = v[:comision] / (1 + IVA_PCT)
          {
            mes:         k,
            periodo:     MESES_ES[k.split("-").last.to_i],
            periodo_txt: "Período #{MESES_ES[k.split('-').last.to_i]}",
            compania:    compania,
            servicios:   v[:servicios],
            recaudo:     v[:recaudo].round(2),
            comision:    v[:comision].round(2),
            antes_iva:   m_antes.round(2),
            iva:         (m_antes * IVA_PCT).round(2),
            total:       (m_antes + m_antes * IVA_PCT).round(2),
          }
        }.sort_by { |h| h[:mes] },
        total: filas.size,
        filas: filas.first(LIMIT_UI).map { |r|
          recaudo = r["recaudo"].to_f
          pct     = porcentaje(recaudo)
          com     = recaudo * pct
          antes   = com / (1 + IVA_PCT)
          {
            compania:    r["compania"].to_s,
            fecha:       r["fecha"].to_s,
            id_servicio: r["id_servicio"].to_s,
            recaudo:     recaudo.round(2),
            porcentaje:  pct,
            comision:    com.round(2),
            antes_iva:   antes.round(2),
            iva:         (antes * IVA_PCT).round(2),
          }
        },
      })
    end

    def parse_fecha(valor)
      s = valor.to_s.strip
      return nil if s.empty?
      if (m = s.match(%r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z}))
        Date.new(m[3].to_i, m[2].to_i, m[1].to_i) rescue nil
      else
        Date.parse(s) rescue nil
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Async jobs
    # ──────────────────────────────────────────────────────────────────────

    def lanzar_job(cache_key, kind, f, &block)
      job_id = SecureRandom.hex(16)
      @@jobs_mutex.synchronize do
        @@jobs[job_id] = {
          status: :running, kind: kind, cache_key: cache_key,
          desde: f[:desde], hasta: f[:hasta], t0: Time.now,
        }
      end
      Thread.new do
        begin
          result = block.call
          @@jobs_mutex.synchronize do
            @@jobs[job_id][:status]    = :done
            @@jobs[job_id][:result]    = result
            @@jobs[job_id][:t_elapsed] = Time.now - @@jobs[job_id][:t0]
          end
          Rails.logger.info("[ComisionRecaudoCvJob #{job_id}] #{kind} OK")
        rescue => e
          Rails.logger.error("[ComisionRecaudoCvJob #{job_id}] #{e.class}: #{e.message}")
          Rails.logger.error(e.backtrace.first(8).join("\n"))
          @@jobs_mutex.synchronize do
            @@jobs[job_id][:status] = :error
            @@jobs[job_id][:error]  = ApplicationController.error_publico(e)
          end
        end
      end
      job_id
    end

    def buscar_job_done(cache_key)
      @@jobs_mutex.synchronize do
        @@jobs.values.find { |j| j[:cache_key] == cache_key && j[:status] == :done }
      end
    end

    def cleanup_old_jobs
      now = Time.now
      @@jobs_mutex.synchronize { @@jobs.delete_if { |_id, job| now - job[:t0] > JOB_TTL_SEC } }
    end

    def _descargar_excel(job_id)
      cleanup_old_jobs
      job = @@jobs_mutex.synchronize { @@jobs[job_id] }
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      return render(json: { ok: false, error: "Job aún corriendo o falló" }, status: :unprocessable_entity) unless job[:status] == :done

      send_data job[:result][:excel_bytes],
                filename: job[:result][:excel_filename],
                type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                disposition: "attachment"
    end

    # ──────────────────────────────────────────────────────────────────────
    # Params + auth
    # ──────────────────────────────────────────────────────────────────────

    def filtros
      {
        desde:       desde_param,
        hasta:       hasta_param,
        compania:    params[:compania].to_s.strip,
        id_servicio: params[:id_servicio].to_s.strip,
      }
    end

    def desde_param
      v = params[:desde].to_s.strip
      return v if v.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      Date.today.beginning_of_month.strftime("%Y-%m-%d")
    end

    def hasta_param
      v = params[:hasta].to_s.strip
      return v if v.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      Date.today.end_of_month.strftime("%Y-%m-%d")
    end

    def validar_rol_comision_recaudo_cv
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    def limpiar(obj)
      case obj
      when Hash  then obj.transform_values { |v| limpiar(v) }
      when Array then obj.map { |v| limpiar(v) }
      when Float then obj.nan? || obj.infinite? ? nil : obj
      else obj
      end
    end

    # NOTA: el helper `ch` (= ClickhouseClient) viene de ApplicationController.
  end
end
