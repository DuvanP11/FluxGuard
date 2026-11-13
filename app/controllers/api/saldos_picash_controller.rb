# app/controllers/api/saldos_picash_controller.rb
# Saldos Picash — Informes → Saldos Picash (Confirmaciones de Saldos Picash).
#
# Endpoints:
#   GET  /api/saldos_picash/cortes                          → meses con corte guardado (último corte de cada mes)
#   GET  /api/saldos_picash/resumen?mes=YYYY-MM             → las 6 vistas del Excel (positivos y negativos)
#                                                             + chequeos contra el mes anterior
#   GET  /api/saldos_picash/detalle?mes=&vista=&signo=&n[]= → usuarios/compañías detrás de una fila de resumen
#   POST /api/saldos_picash/generar_corte  (mes)            → corre la query y guarda el corte (job, minutos)
#   GET  /api/saldos_picash/excel?mes=YYYY-MM               → arma "SALDOS-01-31 <MES> <AÑO>.xlsx" (job)
#   GET  /api/saldos_picash/excel?download=1&job_id=…       → descarga el Excel del job
#   GET  /api/saldos_picash/job_status/:job_id              → estado de un job
#   POST /api/saldos_picash/enviar_email  (mes, email, cc, bcc, asunto, mensaje)
#
# Tabla: picapmongoprod.dashboard_saldos_picash_corte (db/clickhouse/dashboard_saldos_picash_corte.sql).
# El Excel se arma sobre lib/templates/saldos_picash_plantilla.xlsx (el oficial de agosto 2026).
# Roles: los del grupo Informes.

module Api
  class SaldosPicashController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_saldos_picash

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze
    MES     = /\A\d{4}-\d{2}\z/.freeze
    SIGNOS  = %w[POSITIVO NEGATIVO].freeze
    JOB_TTL_SEC = 1_800

    @@jobs = {}
    @@jobs_mutex = Mutex.new
    @@resumenes = {}   # [mes, generado] → resumen (se invalida solo: la clave incluye la hora del corte)

    # GET /api/saldos_picash/cortes
    def cortes
      render json: { ok: true, cortes: ClickhouseClient.limpiar(servicio.cortes), en_curso: cortes_en_curso }
    rescue => e
      return render json: { ok: true, cortes: [], en_curso: cortes_en_curso } if SaldosPicashService.tabla_inexistente?(e)
      error_interno("cortes", e)
    end

    # GET /api/saldos_picash/resumen?mes=YYYY-MM
    def resumen
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)
      b = servicio.base(mes)
      return render json: { ok: true, disponible: false, mes: mes } unless b

      vistas = vistas_de(mes, b)
      prev = SaldosPicashService.mes_anterior(mes)
      b_prev = servicio.base(prev)
      chequeos = servicio.chequeos(b[:filas], vistas, b_prev && vistas_de(prev, b_prev))
      chequeos[:mes_anterior] = b_prev && prev
      render json: ClickhouseClient.limpiar({ ok: true, disponible: true, mes: mes, corte: b[:corte], vistas: vistas,
                                              chequeos: chequeos })
    rescue => e
      return render json: { ok: true, disponible: false, mes: mes } if SaldosPicashService.tabla_inexistente?(e)
      error_interno("resumen", e)
    end

    # GET /api/saldos_picash/detalle?mes=&vista=&signo=POSITIVO&n[]=Rent&n[]=Passenger
    def detalle
      mes   = params[:mes].to_s.strip
      vista = params[:vista].to_s
      signo = params[:signo].to_s
      etiquetas = Array(params[:n]).map(&:to_s).first(2)
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)
      return error_param("Signo inválido") unless SIGNOS.include?(signo)
      return error_param("Vista inválida") unless SaldosPicashService::NOMBRES_VISTA.key?(vista)
      b = servicio.base(mes)
      return error_param("No hay corte para #{mes}.") unless b
      d = servicio.detalle(b[:filas], vista, signo, etiquetas)
      return error_param("Vista sin tabla para #{signo}.") unless d
      render json: ClickhouseClient.limpiar({ ok: true }.merge(d))
    rescue => e
      error_interno("detalle", e)
    end

    # POST /api/saldos_picash/generar_corte  { mes }
    def generar_corte
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)
      return error_param("El mes #{mes} todavía no terminó de empezar.") if "#{mes}-01" > Date.today.strftime("%Y-%m-%d")
      en_curso = @@jobs_mutex.synchronize { @@jobs.values.find { |j| j[:kind] == "corte" && j[:mes] == mes && j[:status] == "running" } }
      return render json: { ok: true, async: true, job_id: en_curso[:id], status: "running" }, status: :accepted if en_curso

      # v3.3.186: un mes con corte oficial (Excel) no se regenera desde ClickHouse:
      # el portal igual mostraría el oficial, y un corte generado de un mes pasado
      # no reproduce sus cifras (ver SaldosPicashService::FUENTE_OFICIAL).
      if servicio.corte_oficial?(mes)
        return error_param("#{mes} ya tiene el corte oficial cargado desde el Excel; ese es el que muestra el portal " \
                           "y no se reemplaza con uno generado desde ClickHouse.")
      end

      usuario = current_usuario.to_s
      job_id = lanzar_job("corte", mes) { servicio.generar_corte(mes, usuario) }
      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    end

    # GET /api/saldos_picash/excel?mes=YYYY-MM  |  ?download=1&job_id=…
    def excel
      if params[:download].present?
        # Se entrega una sola vez y se libera (el libro pesa ~28 MB en memoria del pod).
        job, data = @@jobs_mutex.synchronize do
          j = @@jobs[params[:job_id].to_s]
          [j, j && j[:status] == "done" && j[:kind] == "excel" ? j[:result].delete(:data) : nil]
        end
        return render(json: { ok: false, error: "El archivo expiró o ya se descargó; vuelve a generarlo." }, status: :not_found) unless data
        return send_data data, filename: job[:result][:filename], disposition: "attachment",
                         type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
      end
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)
      job_id = lanzar_job("excel", mes) do
        b = servicio.base(mes)
        raise "No hay corte guardado para #{mes}." unless b
        x = SaldosPicashExcelBuilder.build(b[:filas], mes, cruce_modo: b[:cruce_modo], literales: b[:literales])
        { data: x[:data], filename: x[:filename], filas: x[:filas_base], mb: (x[:data].bytesize / 1_048_576.0).round(1) }
      end
      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    end

    # GET /api/saldos_picash/job_status/:job_id
    def job_status
      job = @@jobs_mutex.synchronize { @@jobs[params[:job_id].to_s] }
      return render(json: { ok: false, error: "Trabajo no encontrado o expirado." }, status: :not_found) unless job
      case job[:status]
      when "running"
        render json: { ok: true, status: "running", kind: job[:kind], elapsed_sec: (Time.now - job[:inicio]).round }, status: :accepted
      when "error"
        render json: { ok: false, status: "error", error: job[:error] }, status: :internal_server_error
      else
        res = job[:result].reject { |k, _| k == :data }
        render json: ClickhouseClient.limpiar({ ok: true, status: "done", kind: job[:kind], result: res })
      end
    end

    # POST /api/saldos_picash/enviar_email
    def enviar_email
      mes      = params[:mes].to_s.strip
      to_list  = parse_email_list(params[:email] || params[:to])
      cc_list  = parse_email_list(params[:cc])
      bcc_list = parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      usuario  = current_usuario.to_s

      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)
      return error_param("Tenés que ingresar al menos un destinatario en 'Para'.") if to_list.empty?
      invalidos = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Email(s) inválido(s): #{invalidos.join(', ')}") if invalidos.any?
      b = servicio.base(mes)
      return error_param("No hay corte guardado para #{mes}. Generalo primero.") unless b

      BackgroundMailerHelper.run("SaldosPicash", usuario: usuario, destinatarios: to_list) do
        vistas = servicio.vistas(b[:filas])
        x = SaldosPicashExcelBuilder.build(b[:filas], mes, cruce_modo: b[:cruce_modo], literales: b[:literales])
        base_args = { to: to_list, cc: cc_list, bcc: bcc_list,
                      subject: asunto.empty? ? "Confirmación de Saldos Picash — #{x[:filename].delete_suffix('.xlsx')}" : asunto }
        begin
          ResendMailerService.send_email(**base_args, html: html_email(vistas, b[:corte], mensaje, usuario, true),
                                         attachment_bytes: x[:data], attachment_filename: x[:filename])
        rescue ResendMailerService::ValidationError => e
          raise unless e.message.include?("MB")
          # El libro oficial pesa ~28 MB (hojas heredadas incluidas) y Resend acepta 25 MB:
          # se envía el resumen y el Excel queda para descargar en el portal.
          ResendMailerService.send_email(**base_args, html: html_email(vistas, b[:corte], mensaje, usuario, false))
        end
      end

      render json: {
        ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
        mensaje: "Informe en proceso. El email llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      error_interno("enviar_email", e)
    end

    private

    # Vistas de un corte, en caché por [mes, hora del corte] (se invalida sola al generar uno nuevo).
    def vistas_de(mes, b)
      clave = [mes, b[:corte][:generado]]
      vistas = @@jobs_mutex.synchronize { @@resumenes[clave] }
      return vistas if vistas
      vistas = servicio.vistas(b[:filas])
      @@jobs_mutex.synchronize { @@resumenes.keep_if { |k, _| k[0] != mes }; @@resumenes[clave] = vistas }
      vistas
    end

    def servicio
      SaldosPicashService.new(logger: Rails.logger)
    end

    def cortes_en_curso
      @@jobs_mutex.synchronize { @@jobs.values.select { |j| j[:kind] == "corte" && j[:status] == "running" }.map { |j| { mes: j[:mes], job_id: j[:id] } } }
    end

    def lanzar_job(kind, mes, &bloque)
      cleanup_old_jobs
      id = SecureRandom.hex(8)
      @@jobs_mutex.synchronize { @@jobs[id] = { id: id, kind: kind, mes: mes, status: "running", inicio: Time.now } }
      Thread.new do
        begin
          res = bloque.call
          @@jobs_mutex.synchronize { @@jobs[id].merge!(status: "done", result: res, fin: Time.now) }
        rescue => e
          Rails.logger.error("[SaldosPicash job #{kind} #{mes}] #{e.class}: #{e.message}\n#{Array(e.backtrace).first(8).join("\n")}")
          @@jobs_mutex.synchronize { @@jobs[id].merge!(status: "error", error: ApplicationController.error_publico(e), fin: Time.now) }
        end
      end
      id
    end

    def cleanup_old_jobs
      @@jobs_mutex.synchronize do
        @@jobs.delete_if { |_, j| j[:fin] && Time.now - j[:fin] > JOB_TTL_SEC }
      end
    end

    def parse_email_list(value)
      return [] if value.blank?
      list = value.is_a?(Array) ? value : value.to_s.split(/[,;\n]+/)
      list.map { |s| s.to_s.strip }.reject(&:empty?).uniq
    end

    def html_email(vistas, corte, mensaje_usuario, autor, con_adjunto)
      h = ->(s) { ERB::Util.h(s.to_s) }
      money = lambda do |n, mon|
        v = n.to_f
        txt = v.abs.round(2).to_s.split(".")
        entero = txt[0].gsub(/\B(?=(\d{3})+(?!\d))/, ".")
        dec = (txt[1] || "0").ljust(2, "0")[0, 2]
        "#{v < 0 ? '-' : ''}$ #{entero},#{dec}#{mon ? " #{mon}" : ''}"
      end
      td = "padding:5px 8px;border:1px solid #D8D0EC;font-size:12px;"
      th = "#{td}background:#6B21A8;color:#FFF;font-weight:bold;"
      tabla = lambda do |t, titulo, mon|
        return "" unless t
        filas = t[:filas].map do |f|
          et = f[:etiquetas].compact
          "<tr><td style=\"#{td}\">#{h.(et[0])}</td><td style=\"#{td}\">#{h.(et[1..-1].join(' · '))}</td>" \
            "<td style=\"#{td}text-align:right;\">#{money.(f[:valor], mon)}</td></tr>"
        end.join
        "<p style=\"margin:10px 0 4px 0;font-weight:bold;color:#1E1333;font-size:12px;\">#{titulo}</p>" \
          "<table cellspacing=\"0\" cellpadding=\"0\" style=\"border-collapse:collapse;width:100%;\">" \
          "<tr><td style=\"#{th}\">TYPE</td><td style=\"#{th}\">TYPE_USER</td><td style=\"#{th}text-align:right;\">Suma de SALDO_ACTUAL</td></tr>" \
          "#{filas}<tr><td colspan=\"2\" style=\"#{th}\">Total general</td><td style=\"#{th}text-align:right;\">#{money.(t[:total], mon)}</td></tr></table>"
      end
      bloques = vistas.map do |v|
        mon = v[:moneda]
        "<h3 style=\"margin:22px 0 2px 0;color:#4A0E8F;font-size:15px;\">#{h.(v[:nombre])} " \
          "<span style=\"font-weight:normal;color:#6B5F8A;font-size:12px;\">(#{mon ? h.(mon) : 'todas las monedas'})</span></h3>" +
          tabla.(v[:positivos], "Positivos", mon) + tabla.(v[:negativos], "Negativos", mon)
      end.join
      nota = if con_adjunto
               "El Excel adjunto es el informe completo (hoja BASE, HOMOLOGACIÓN y las tablas dinámicas)."
             else
               "El Excel completo supera el tamaño máximo de adjunto (25 MB): descárgalo en el portal, " \
                 "Informes → Saldos Picash → Descargar Excel."
             end
      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;background:#F8F7FB;margin:0;padding:24px;">
          <div style="max-width:820px;margin:0 auto;background:#FFFFFF;border-radius:12px;overflow:hidden;">
            <div style="background:linear-gradient(135deg,#6B21A8 0%,#4A0E8F 100%);padding:24px 28px;">
              <h1 style="margin:0;color:#FFFFFF;font-size:19px;">Confirmación de Saldos Picash</h1>
              <p style="margin:6px 0 0 0;color:#EDE9F5;font-size:13px;">Corte #{h.(corte[:mes])} · generado #{h.(corte[:generado])} · #{corte[:filas]} billeteras</p>
            </div>
            <div style="padding:22px 28px;">
              #{MensajeEmailService.bloque(mensaje_usuario)}
              #{bloques}
              <p style="color:#666;font-size:12px;margin-top:18px;">#{h.(nota)}</p>
              <p style="color:#999;font-size:11px;margin-top:8px;">Generado por #{h.(autor)} · Portal Picap Monitoreo</p>
            </div>
          </div>
        </body></html>
      HTML
    end

    def error_param(msg)
      render(json: { ok: false, error: msg }, status: :bad_request)
    end

    def error_interno(accion, e)
      Rails.logger.error("[SaldosPicashController##{accion}] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    def validar_rol_saldos_picash
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end
