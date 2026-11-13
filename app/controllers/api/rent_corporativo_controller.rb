# app/controllers/api/rent_corporativo_controller.rb
# Facturación Rent Corporativo — Informes → Facturación → Rent Corporativo.
#
# Reemplaza al script Python (main.py + query.sql + query2.sql) que generaba
# "Facturación Rent Corporativo <Mes>.xlsx". Mismo patrón que Comisión por
# Recaudo CV: la consulta corre en un job en memoria y el front la sondea.
#
# Endpoints:
#   GET  /api/rent_corporativo/estadisticas       → resumen + pilotos + filas (tope UI)
#   GET  /api/rent_corporativo/informe_general    → Excel 4 hojas (async + download)
#   GET  /api/rent_corporativo/job_status/:job_id → polling
#   POST /api/rent_corporativo/enviar_email       → Excel adjunto por Resend
#
# Filtros (query string):
#   desde, hasta      → YYYY-MM-DD (los atajos 7/15/30 días y mes/año los arma el front)
#   tipo_busqueda     → driver_id | company_id | nombre_comercio
#   busqueda          → texto
#
# Roles: los del grupo Informes.

module Api
  class RentCorporativoController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_rent_corporativo

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze
    LIMIT_UI         = 2_000
    TIPOS_BUSQUEDA   = %w[driver_id company_id nombre_comercio].freeze

    @@jobs = {}
    @@jobs_mutex = Mutex.new
    JOB_TTL_SEC = 1_800

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/rent_corporativo/estadisticas
    # ──────────────────────────────────────────────────────────────────────

    def estadisticas
      f = filtros
      cache_key = "estadisticas_#{f.values.join('|')}"
      hit = buscar_job_done(cache_key)
      return render(json: hit[:result]) if hit

      job_id = lanzar_job(cache_key, "estadisticas", f) do
        payload_ui(RentCorporativoService.generar(f, ch: ch, logger: Rails.logger))
      end

      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    rescue => e
      Rails.logger.error("[RentCorporativo#estadisticas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/rent_corporativo/informe_general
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
        inf   = RentCorporativoService.generar(f, ch: ch, logger: Rails.logger)
        excel = RentCorporativoExcelBuilder.build(inf)
        {
          ok:                   true,
          async:                false,
          desde:                f[:desde],
          hasta:                f[:hasta],
          total_filas:          inf[:filas].size,
          excel_bytes:          excel[:data],
          excel_filename:       excel[:filename],
          listo_para_descargar: true,
        }
      end

      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    rescue => e
      Rails.logger.error("[RentCorporativo#informe_general] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # ──────────────────────────────────────────────────────────────────────
    # GET /api/rent_corporativo/job_status/:job_id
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
    # POST /api/rent_corporativo/enviar_email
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

      BackgroundMailerHelper.run("RentCorporativo", usuario: usuario, destinatarios: to_list) do
        inf   = RentCorporativoService.generar(f, ch: ch, logger: Rails.logger)
        excel = RentCorporativoExcelBuilder.build(inf)

        subject_default = "Facturación Rent Corporativo · #{inf[:periodo].to_s.empty? ? "#{f[:desde]} → #{f[:hasta]}" : inf[:periodo]}"

        ResendMailerService.send_email(
          to:                  to_list,
          cc:                  cc_list,
          bcc:                 bcc_list,
          subject:             asunto.empty? ? subject_default : asunto,
          html:                construir_html_email(inf, mensaje, usuario),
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
      Rails.logger.error("[RentCorporativo#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    def parse_email_list(value)
      return [] if value.blank?
      list = value.is_a?(Array) ? value : value.to_s.split(/[,;\n]+/)
      list.map { |s| s.to_s.strip }.reject(&:empty?).uniq
    end

    # Lo que va al front: todo menos las filas completas (tope LIMIT_UI).
    def payload_ui(inf)
      limpiar({
        ok:       true,
        async:    false,
        desde:    inf[:desde],
        hasta:    inf[:hasta],
        periodo:  inf[:periodo],
        filtros:  inf[:filtros],
        kpis:     inf[:kpis],
        resumen:  inf[:resumen],
        cash:     inf[:cash],
        pilotos:  inf[:pilotos].first(LIMIT_UI),
        total:    inf[:filas].size,
        filas:    inf[:filas].first(LIMIT_UI),
        elapsed:  inf[:elapsed],
      })
    end

    # Email: los mismos cuadros de la hoja Resumen, uno por Payment Type.
    def construir_html_email(inf, mensaje_usuario, autor)
      money = ->(n, dec = false) {
        return "—" if n.nil?
        if dec
          entero, d = format("%.2f", n.to_f.abs).split(".")
          "#{n.to_f < 0 ? '-' : ''}$ #{entero.gsub(/\B(?=(\d{3})+(?!\d))/, '.')},#{d}"
        else
          "#{n.to_f < 0 ? '-' : ''}$ #{n.to_f.round.abs.to_s.gsub(/\B(?=(\d{3})+(?!\d))/, '.')}"
        end
      }
      h = ->(s) { ERB::Util.h(s.to_s) }

      cuadros = (inf[:resumen] || []).map { |b|
        filas = b[:companias].map { |c|
          <<~F
            <tr>
              <td style="padding:6px 10px;border:1px solid #333;text-align:center;">#{h.call(c[:nombre])}</td>
              <td style="padding:6px 10px;border:1px solid #333;text-align:center;font-family:monospace;">#{h.call(c[:company_id])}</td>
              <td style="padding:6px 10px;border:1px solid #333;text-align:center;">#{money.call(c[:gmv], true)}</td>
              <td style="padding:6px 10px;border:1px solid #333;text-align:center;">#{c[:cupo].nil? ? '—' : money.call(c[:cupo])}</td>
            </tr>
          F
        }.join
        <<~BLOQUE
          <table cellspacing="0" cellpadding="0" style="border-collapse:collapse;font-size:13px;margin-bottom:8px;">
            <tr>
              <td style="background:#7030A0;color:#FFF;font-weight:bold;text-align:center;padding:7px 16px;border:1px solid #333;width:200px;">Payment Type</td>
              <td style="background:#7030A0;color:#FFF;font-weight:bold;text-align:center;padding:7px 16px;border:1px solid #333;width:220px;">#{h.call(b[:payment_type])}</td>
            </tr>
          </table>
          <table width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse;font-size:13px;margin-bottom:22px;">
            <tr style="background:#7030A0;color:#FFF;font-weight:bold;">
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">Nombre Compañía</td>
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">Company ID</td>
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">Suma de GMV</td>
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">Cupo</td>
            </tr>
            #{filas}
            <tr style="background:#7030A0;color:#FFF;font-weight:bold;">
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">Total general</td>
              <td style="padding:7px 10px;border:1px solid #333;"></td>
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">#{money.call(b[:total_gmv], true)}</td>
              <td style="padding:7px 10px;border:1px solid #333;text-align:center;">#{money.call(b[:total_cupo], true)}</td>
            </tr>
          </table>
        BLOQUE
      }.join

      cuadros = "<p style=\"color:#666;\">Sin servicios Company Wallet / Credit Card en el período.</p>" if cuadros.empty?

      k    = inf[:kpis] || {}
      cash = inf[:cash] || {}
      filtro_txt = inf[:filtros][:valor].to_s.empty? ? "" :
        " · filtro #{h.call(inf[:filtros][:tipo])}: <b>#{h.call(inf[:filtros][:valor])}</b>"

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;background:#F8F7FB;margin:0;padding:24px;">
          <div style="max-width:680px;margin:0 auto;background:#FFFFFF;border-radius:12px;overflow:hidden;box-shadow:0 4px 16px rgba(30,19,51,0.08);">
            <div style="background:linear-gradient(135deg,#7030A0 0%,#4C1D95 100%);padding:26px 30px;">
              <h1 style="margin:0;color:#FFFFFF;font-size:19px;">Facturación Rent Corporativo</h1>
              <p style="margin:6px 0 0 0;color:#E9D5FF;font-size:13px;">#{h.call(inf[:periodo])} · #{inf[:desde]} → #{inf[:hasta]}#{filtro_txt}</p>
            </div>
            <div style="padding:26px 30px;">
              #{MensajeEmailService.bloque(mensaje_usuario)}
              #{cuadros}
              <p style="color:#666;font-size:12px;margin-top:18px;">
                #{k[:servicios].to_i} servicios B2B Picap · #{k[:companias].to_i} compañías · #{k[:pilotos].to_i} pilotos ·
                GMV total #{money.call(k[:gmv_total])}.
                #{cash[:servicios].to_i > 0 ? "Cash (no facturable, fuera del resumen): #{cash[:servicios]} servicios por #{money.call(cash[:gmv])}." : ''}
                El Excel adjunto trae las hojas Resumen, Data, Data Pilotos Rent B2B y Cupo.
              </p>
              <p style="color:#999;font-size:11px;margin-top:8px;">Generado por #{h.call(autor)} · Portal Picap Monitoreo</p>
            </div>
          </div>
        </body></html>
      HTML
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
          Rails.logger.info("[RentCorporativoJob #{job_id}] #{kind} OK")
        rescue => e
          Rails.logger.error("[RentCorporativoJob #{job_id}] #{e.class}: #{e.message}")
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
      tipo = params[:tipo_busqueda].to_s.strip
      tipo = "nombre_comercio" unless TIPOS_BUSQUEDA.include?(tipo)
      {
        desde:         desde_param,
        hasta:         hasta_param,
        tipo_busqueda: tipo,
        busqueda:      params[:busqueda].to_s.strip,
      }
    end

    def desde_param
      v = params[:desde].to_s.strip
      return v if v.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      (Date.today - 30).strftime("%Y-%m-%d")
    end

    def hasta_param
      v = params[:hasta].to_s.strip
      return v if v.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      Date.today.strftime("%Y-%m-%d")
    end

    def validar_rol_rent_corporativo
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
  end
end
