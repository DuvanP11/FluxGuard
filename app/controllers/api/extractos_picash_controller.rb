# app/controllers/api/extractos_picash_controller.rb
# v3.3.165 — Extractos Picash: estado de cuenta de una billetera, estilo extracto
# bancario, editable y enviable por email. Página: public/extractos-picash/.
#
# Rutas:
#   GET  /api/extractos_picash/extracto?passenger=&wallet=&desde=&hasta=
#          → ExtractosPicashService.construir (acepta uno de los dos ids)
#   GET  /api/extractos_picash/buscar?tipo=&valor=
#          → v3.3.166: candidatos por id_usuario | id_picash | celular | documento | correo
#   GET  /api/extractos_picash/excel?passenger=&wallet=&desde=&hasta=&edicion=<json>
#          → descarga el .xlsx (auditada por send_xlsx)
#   GET  /api/extractos_picash/pdf?…  (mismos params)
#          → v3.3.166: descarga el PDF generado en el servidor (ExtractosPicashPdfBuilder)
#   POST /api/extractos_picash/enviar_email
#          body: { passenger, wallet, desde, hasta, edicion:{...}, email, cc, bcc, asunto, mensaje }
#          → job en background (BackgroundEmailJobsHelper) que arma el Excel y el PDF
#            y manda el correo por Resend con los dos adjuntos.
#   GET  /api/extractos_picash/enviar_email_status/:job_id
#
# Roles: admin, financiero, it_tech y rrhh (rol nuevo, creado para este módulo).
# El front espeja esta lista en dashboard.js (SB_ROLES / HOME_ROLES).
module Api
  class ExtractosPicashController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol

    ROLES_PERMITIDOS = %w[admin financiero it_tech rrhh].freeze
    ISODATE = /\A\d{4}-\d{2}-\d{2}\z/.freeze
    # Campos del editor que viajan al Excel / email. Lo que no esté acá se ignora.
    CAMPOS_EDICION = %w[empresa nit direccion telefono ciudad email nombre documento cargo
                        salario_basico salario_picash ingreso generacion numero banco tipo nota desde hasta].freeze

    # GET /api/extractos_picash/extracto
    def extracto
      desde, hasta = fechas_param
      return if performed?
      t0 = Time.now
      datos = ExtractosPicashService.construir(passenger: params[:passenger], wallet: params[:wallet], desde: desde, hasta: hasta)
      Rails.logger.info("[ExtractosPicash] #{datos[:wallet_id]} #{datos[:movimientos].size} movs en #{(Time.now - t0).round(1)}s")
      audit!(tipo: "api_call", modulo: "extractos_picash", accion: "consultó extracto",
             detalles: { passenger: datos[:passenger_id], wallet: datos[:wallet_id], desde: desde, hasta: hasta,
                         movimientos: datos[:movimientos].size })
      render json: limpiar({ ok: true }.merge(datos))
    rescue ArgumentError => e
      render json: { ok: false, error: e.message }, status: :bad_request
    rescue => e
      Rails.logger.error("[ExtractosPicashController#extracto] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/extractos_picash/excel
    def excel
      desde, hasta = fechas_param
      return if performed?
      datos   = ExtractosPicashService.construir(passenger: params[:passenger], wallet: params[:wallet], desde: desde, hasta: hasta)
      edicion = edicion_param
      bytes   = ExtractosPicashExcelBuilder.build(datos: datos, edicion: edicion)
      send_xlsx({ data: bytes, filename: nombre_archivo(datos, edicion),
                  mimetype: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" })
    rescue ArgumentError => e
      render json: { ok: false, error: e.message }, status: :bad_request
    rescue => e
      Rails.logger.error("[ExtractosPicashController#excel] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/extractos_picash/buscar
    def buscar
      candidatos = ExtractosPicashService.buscar(params[:tipo], params[:valor])
      audit!(tipo: "api_call", modulo: "extractos_picash", accion: "buscó cuenta",
             detalles: { tipo: params[:tipo].to_s, resultados: candidatos.size })
      render json: limpiar({ ok: true, candidatos: candidatos })
    rescue ArgumentError => e
      render json: { ok: false, error: e.message }, status: :bad_request
    rescue => e
      Rails.logger.error("[ExtractosPicashController#buscar] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/extractos_picash/pdf
    def pdf
      desde, hasta = fechas_param
      return if performed?
      datos   = ExtractosPicashService.construir(passenger: params[:passenger], wallet: params[:wallet], desde: desde, hasta: hasta)
      edicion = edicion_param
      bytes   = ExtractosPicashPdfBuilder.build(datos: datos, edicion: edicion)
      filename = nombre_archivo(datos, edicion).sub(/\.xlsx\z/, ".pdf")
      audit!(tipo: "export", modulo: "extractos_picash", accion: "descargó #{filename}",
             detalles: { filename: filename, bytes: bytes.bytesize, wallet: datos[:wallet_id] })
      send_data bytes, type: "application/pdf", filename: filename, disposition: "attachment"
    rescue ArgumentError => e
      render json: { ok: false, error: e.message }, status: :bad_request
    rescue => e
      Rails.logger.error("[ExtractosPicashController#pdf] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/extractos_picash/enviar_email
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
      invalid = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      if invalid.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalid.join(', ')}" }, status: :bad_request)
      end

      desde, hasta = fechas_param
      return if performed?
      edicion   = edicion_param
      passenger = params[:passenger].to_s
      wallet    = params[:wallet].to_s
      controller = self

      job_id = BackgroundEmailJobsHelper.start(label: "ExtractosPicash", to: to_list) do |progress|
        progress.call("cargando_datos")
        datos = ExtractosPicashService.construir(passenger: passenger, wallet: wallet, desde: desde, hasta: hasta)

        progress.call("construyendo_excel")
        xlsx_bytes = ExtractosPicashExcelBuilder.build(datos: datos, edicion: edicion)
        filename   = controller.send(:nombre_archivo, datos, edicion)
        # v3.3.166: el PDF va como segundo adjunto (mismo generador que la descarga).
        pdf_bytes  = ExtractosPicashPdfBuilder.build(datos: datos, edicion: edicion)
        pdf_name   = filename.sub(/\.xlsx\z/, ".pdf")
        titular    = edicion["nombre"].presence || datos.dig(:titular, :nombre).presence || datos[:wallet_id]
        subject_default = "Extracto Picash · #{titular} · #{desde || 'inicio'} → #{hasta}"
        html = controller.send(:construir_html_email, datos, edicion, mensaje, usuario)

        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? subject_default : asunto,
          html: html,
          attachment_bytes: xlsx_bytes,
          attachment_filename: filename,
          attachments: [{ bytes: pdf_bytes, filename: pdf_name }],
          auto_zip: true,
          progress: progress,
        )
      end

      audit!(tipo: "email", modulo: "extractos_picash", accion: "envió extracto por email",
             detalles: { to: to_list, cc: cc_list, wallet: wallet, passenger: passenger, job_id: job_id })
      render json: { ok: true, queued: true, job_id: job_id, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Extracto en proceso. Polling a /enviar_email_status/:job_id." }, status: :accepted
    rescue => e
      Rails.logger.error("[ExtractosPicashController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    def enviar_email_status
      job = BackgroundEmailJobsHelper.get_status(params[:job_id].to_s)
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      render json: BackgroundEmailJobsHelper.serialize(job)
    end

    private

    def validar_rol
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: { ok: false, error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}" },
             status: :forbidden
    end

    # [desde, hasta] validados (YYYY-MM-DD o vacío). Renderiza 400 si vienen mal.
    def fechas_param
      desde = params[:desde].to_s.strip.presence
      hasta = params[:hasta].to_s.strip.presence
      [desde, hasta].compact.each do |d|
        next if d.match?(ISODATE)
        render json: { ok: false, error: "Fecha inválida: #{d.inspect}. Usá YYYY-MM-DD." }, status: :bad_request
        return [nil, nil]
      end
      [desde, hasta]
    end

    # `edicion` llega como hash (POST JSON) o como string JSON (GET del Excel).
    def edicion_param
      raw = params[:edicion]
      raw = (JSON.parse(raw) rescue {}) if raw.is_a?(String)
      raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
      h = (raw || {}).to_h.slice(*CAMPOS_EDICION)
      h.transform_values { |v| v.is_a?(String) ? v.strip[0, 300] : v }
    end

    def nombre_archivo(datos, edicion)
      quien = (edicion["nombre"].presence || datos.dig(:titular, :nombre).presence || datos[:wallet_id]).to_s
                .gsub(/[^\p{Alnum}]+/, "_")[0, 40]
      "Extracto_Picash_#{quien}_#{(edicion['desde'].presence || datos.dig(:periodo, :desde) || 'inicio')}_#{(edicion['hasta'].presence || datos.dig(:periodo, :hasta))}.xlsx".gsub(/[: ]/, "_")
    end

    def construir_html_email(datos, edicion, mensaje_usuario, usuario)
      fmt = ->(n) { n.nil? ? "—" : "$ #{n.to_f.round.to_i.to_s.reverse.scan(/\d{1,3}/).join('.').reverse.sub(/^-\./, '-')}" }
      r = datos[:resumen] || {}
      t = datos[:titular] || {}
      c = datos[:cuenta] || {}
      # `edicion` viene con claves String (params / JSON), por eso el to_s.
      e = ->(k, fb = "") { ERB::Util.h(edicion[k.to_s].presence || fb) }
      mensaje_html = MensajeEmailService.bloque(mensaje_usuario)
      fila = ->(l, v, color = "#1e1a2b") { "<tr><td style='padding:6px;border-bottom:1px solid #eee;color:#5f5876'>#{l}</td><td align='right' style='padding:6px;border-bottom:1px solid #eee;font-family:monospace;color:#{color}'>#{v}</td></tr>" }
      <<~HTML
        <!doctype html><html><body style='font-family:Arial,sans-serif;color:#1e1a2b;max-width:680px;margin:0 auto'>
        <div style='background:#9726d7;color:#fff;padding:22px 24px;border-radius:8px 8px 0 0'>
          <h2 style='margin:0;font-size:18px'>Extracto de cuenta Picash</h2>
          <p style='margin:6px 0 0;font-size:13px;color:#efe3fb'>#{e.(:empresa, 'DIGITAL PLATFORMS COLOMBIA S.A.S')} · NIT #{e.(:nit, '901381198')}</p>
        </div>
        <div style='border:1px solid #d8d0ec;border-top:0;padding:20px;border-radius:0 0 8px 8px'>
          #{mensaje_html}
          <table style='width:100%;border-collapse:collapse;font-size:13px;margin-bottom:14px'>
            #{fila.('Titular', e.(:nombre, t[:nombre]))}
            #{fila.('Documento', e.(:documento, t[:documento]))}
            #{fila.('Cargo', e.(:cargo, '—'))}
            #{fila.('Cuenta', "#{e.(:numero, c[:numero])} · #{e.(:banco, c[:banco])} · #{e.(:tipo, c[:tipo])}")}
            #{fila.('Período', "#{e.(:desde, datos.dig(:periodo, :desde) || 'inicio')} → #{e.(:hasta, datos.dig(:periodo, :hasta))}")}
          </table>
          <table style='width:100%;border-collapse:collapse;font-size:13px;margin-bottom:16px'>
            <tr><th align='left' style='padding:6px;border-bottom:2px solid #9726d7'>Resumen</th><th align='right' style='padding:6px;border-bottom:2px solid #9726d7'>Valor</th></tr>
            #{fila.('Saldo anterior', fmt.(r[:saldo_anterior]))}
            #{fila.("Total abonos (#{r.dig(:abonos, :cantidad)})", fmt.(r.dig(:abonos, :valor)), '#16a34a')}
            #{fila.("Total cargos (#{r.dig(:cargos, :cantidad)})", fmt.(r.dig(:cargos, :valor)), '#dc2626')}
            #{fila.("Pagos RRHH (#{r.dig(:rrhh, :cantidad)})", fmt.(r.dig(:rrhh, :valor)), '#16a34a')}
            #{fila.('Saldo según movimientos', fmt.(r[:saldo_final]))}
            #{fila.('Saldo en billetera (hoy)', fmt.(c[:saldo_billetera]))}
          </table>
          <p style='font-size:12px;color:#6b5f8a;margin:12px 0 0'>Generado por #{ERB::Util.h(usuario)} desde el portal de Monitoreo el #{e.(:generacion, Date.today.strftime('%Y-%m-%d'))}. Adjuntos: el extracto en PDF y el detalle completo en Excel (Extracto · Pagos RRHH · Movimientos).</p>
        </div>
        </body></html>
      HTML
    end
  end
end
