# app/controllers/api/reporte_ops_cv_controller.rb
# Reporte OPS CV — bookings Pibox para companies Cruz Verde
# ('60bfe7d575970c0108014b12' y '624dd6cdac8991004cafc881').
# Acceso: admin / monitoreo / financiero / it_tech, y desde v3.3.158 también
# comercial / pibox / operaciones (módulo Cruz Verde).
#
# Endpoints:
#   GET  /api/reporte_ops_cv               → lista + stats
#   POST /api/reporte_ops_cv/enviar_email  → enviar xlsx adjunto vía Resend
#   GET  /api/reporte_ops_cv/exportar_async       → arranca export async (v3.3.36+)
#   GET  /api/reporte_ops_cv/export_status/:job_id → polling de estado (v3.3.36+)

require "tempfile"
require "tmpdir"
require "fileutils"

module Api
  class ReporteOpsCvController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_reporte_ops_cv

    # v3.3.158: + comercial / pibox / operaciones — el módulo "Cruz Verde" del
    # sidebar les abre este submódulo sin darles el grupo Informes. Espejado
    # en aplicarRol() (sbg-cruz-verde); si cambia uno, cambiar el otro.
    ROLES_PERMITIDOS = %w[admin monitoreo financiero comercial pibox operaciones it_tech].freeze

    # GET /api/reporte_ops_cv?desde=&hasta=&estado=&next_day=&ciudad=&relanzado=si|no
    # v3.3.43: SYNC kept for backwards compat. Frontend ahora usa cargar_async
    # (ver abajo) porque query CH con 27k filas excede timeout NGINX 60s.
    def index
      desde    = desde_param
      hasta    = hasta_param
      estado   = params[:estado].to_s.strip
      next_day = params[:next_day].to_s.strip
      ciudad   = params[:ciudad].to_s.strip
      relanzado = ReporteOpsCvFiltros.normalizar_relanzado(params[:relanzado])

      rows = cargar_filas(desde: desde, hasta: hasta,
                          estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado)

      render json: limpiar({
        ok: true,
        desde: desde, hasta: hasta,
        total: rows.size,
        stats: calcular_stats(rows),
        filas: rows.first(5_000),  # safety cap UI
      })
    rescue => e
      Rails.logger.error("[ReporteOpsCvController#index] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # ──────────────────────────────────────────────────────────────────────
    # v3.3.43: LOAD async — soluciona "Failed to fetch" / 502 cuando
    # Q_REPORTE_OPS_CV tarda > 60s (NGINX timeout). Mismo patrón que
    # exportar_async / MINTIC / Saldo Recaudos / Comisiones / etc.
    #
    # Flujo:
    #   1. GET /cargar_async                → arranca job, devuelve job_id (202)
    #   2. GET /cargar_status/:job_id       → polling: 202 con elapsed_sec
    #                                          mientras corre, 200 con datos
    #                                          cuando termina.
    # ──────────────────────────────────────────────────────────────────────
    @@load_jobs       = {}
    @@load_jobs_mutex = Mutex.new
    LOAD_JOB_TTL_SEC  = 600  # 10 min (más corto que export porque tabla 5k filas es ~10MB)

    # GET /api/reporte_ops_cv/cargar_async?desde=&hasta=&estado=&next_day=&ciudad=&relanzado=si|no
    def cargar_async
      desde    = desde_param
      hasta    = hasta_param
      estado   = params[:estado].to_s.strip
      next_day = params[:next_day].to_s.strip
      ciudad   = params[:ciudad].to_s.strip
      relanzado = ReporteOpsCvFiltros.normalizar_relanzado(params[:relanzado])

      # Cache hit: si alguien (o este mismo user) ya cargó este rango
      # recientemente, devolver los datos directos sin re-ejecutar query.
      cache_key = "load_#{desde}_#{hasta}_#{estado}_#{next_day}_#{ciudad}_#{relanzado}"
      hit = @@load_jobs_mutex.synchronize do
        @@load_jobs.find { |_, j| j[:cache_key] == cache_key && j[:status] == :done }
      end
      if hit
        job_id, job = hit
        result = job[:result]
        return render(json: limpiar({
          ok: true, async: false, status: "done", job_id: job_id,
          desde: desde, hasta: hasta,
          total: result[:total],
          stats: result[:stats],
          filas: result[:filas],
          t_elapsed: job[:t_elapsed].to_f.round(1),
          cached: true,
        }))
      end

      job_id = SecureRandom.hex(16)
      @@load_jobs_mutex.synchronize do
        @@load_jobs[job_id] = {
          status: :running, cache_key: cache_key,
          desde: desde, hasta: hasta,
          estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado,
          t0: Time.now,
        }
      end

      Thread.new do
        begin
          Rails.logger.info(
            "[ReporteOpsCv load job #{job_id}] START " \
            "desde=#{desde} hasta=#{hasta} estado=#{estado.inspect} ciudad=#{ciudad.inspect} relanzado=#{relanzado.inspect}"
          )
          t_start  = Time.now
          metricas = {}
          rows = cargar_filas(desde: desde, hasta: hasta, estado: estado,
                              next_day: next_day, ciudad: ciudad, relanzado: relanzado, metricas: metricas)
          Rails.logger.info(
            "[ReporteOpsCv load job #{job_id}] CH query OK " \
            "(#{rows.size} filas, #{(Time.now - t_start).round(1)}s)"
          )

          result = {
            total: rows.size,
            stats: calcular_stats(rows),
            filas: rows.first(5_000),
            metricas: metricas,
          }
          @@load_jobs_mutex.synchronize do
            @@load_jobs[job_id][:status]    = :done
            @@load_jobs[job_id][:result]    = result
            @@load_jobs[job_id][:t_elapsed] = Time.now - @@load_jobs[job_id][:t0]
          end
          Rails.logger.info(
            "[ReporteOpsCv load job #{job_id}] DONE en " \
            "#{@@load_jobs[job_id][:t_elapsed].round(1)}s"
          )
        rescue => e
          Rails.logger.error("[ReporteOpsCv load job #{job_id}] #{e.class}: #{e.message}")
          Rails.logger.error(e.backtrace.first(8).join("\n"))
          @@load_jobs_mutex.synchronize do
            @@load_jobs[job_id][:status] = :error
            @@load_jobs[job_id][:error]  = ApplicationController.error_publico(e)
          end
        end
      end

      render json: { ok: true, async: true, status: "queued", job_id: job_id },
             status: :accepted
    rescue => e
      Rails.logger.error("[ReporteOpsCvController#cargar_async] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/reporte_ops_cv/cargar_status/:job_id
    def cargar_status
      job_id = params[:job_id].to_s
      _cleanup_load_jobs
      @@load_jobs_mutex.synchronize do
        job = @@load_jobs[job_id]
        return render(json: { ok: false, error: "Job no encontrado o expirado (>10 min)" },
                      status: :not_found) if job.nil?
        case job[:status]
        when :done
          result = job[:result]
          render json: limpiar({
            ok: true, status: "done",
            desde: job[:desde], hasta: job[:hasta],
            total: result[:total],
            stats: result[:stats],
            filas: result[:filas],
            metricas: result[:metricas],
            t_elapsed: job[:t_elapsed].to_f.round(1),
          })
        when :error
          render json: { ok: false, status: "error", error: job[:error], job_id: job_id },
                 status: :internal_server_error
        else
          elapsed = (Time.now - job[:t0]).round(1)
          render json: { ok: true, status: "running", elapsed_sec: elapsed, job_id: job_id },
                 status: :accepted
        end
      end
    end

    # POST /api/reporte_ops_cv/enviar_email
    # v3.3.12: respuesta inmediata + envío en background thread.
    # La query CH tarda ~2m + build xlsx + Resend = ~3m total. El proxy
    # frontend cierra la conexión a los ~60s (502 Bad Gateway), aunque
    # internamente el envío sí completaba. Ahora respondemos 202 al
    # toque y el thread sigue solo.
    def enviar_email
      to_list  = parse_email_list(params[:email] || params[:to])
      cc_list  = parse_email_list(params[:cc])
      bcc_list = parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      desde    = desde_param
      hasta    = hasta_param
      estado   = params[:estado].to_s.strip
      next_day = params[:next_day].to_s.strip
      ciudad   = params[:ciudad].to_s.strip
      relanzado = ReporteOpsCvFiltros.normalizar_relanzado(params[:relanzado])
      formato  = formato_param
      usuario  = current_usuario.to_s

      if to_list.empty?
        return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request)
      end
      invalid = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      if invalid.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalid.join(', ')}" }, status: :bad_request)
      end

      # v3.3.44: usa BackgroundEmailJobsHelper con tracking — el frontend
      # hace polling y ve el progreso ("cargando_datos" → "construyendo_excel"
      # → "comprimiendo" → "enviando_a_resend" → "delivered"). Si algo falla,
      # el error es visible (no silent failure como con BackgroundMailerHelper).
      # auto_zip:true comprime el adjunto si > 20 MB para que entre en límite Resend.
      #
      # Capturamos `self` del controller en una local porque el Thread.new
      # corre fuera del ciclo del request — Rails recicla el controller
      # cuando llega el render. Para acceder a cargar_filas, construir_html_email
      # y ch desde el thread tenemos que usar el closure del controller actual.
      controller = self
      job_id = BackgroundEmailJobsHelper.start(label: "ReporteOpsCV", to: to_list) do |progress|
        progress.call("cargando_datos")
        rows = controller.send(:cargar_filas, desde: desde, hasta: hasta,
                               estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado)

        progress.call("construyendo_excel")
        xlsx = Api::ExportarController.public_send(
          controller.send(:builder_para, formato),
          desde, hasta, ClickhouseClient,
          estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado,
          preloaded_rows: rows,
        )
        filename = "#{controller.send(:nombre_base, formato)}_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        subject_default = "Reporte OPS CV#{formato == 'cliente' ? ' (Cliente)' : ''} · " \
                          "#{desde} → #{hasta} (#{rows.size} servicios)"
        html = controller.send(:construir_html_email, desde, hasta, rows, mensaje, usuario, formato)
        ResendMailerService.send_email(
          to:                  to_list,
          cc:                  cc_list,
          bcc:                 bcc_list,
          subject:             asunto.empty? ? subject_default : asunto,
          html:                html,
          attachment_bytes:    xlsx[:data],
          attachment_filename: filename,
          auto_zip:            true,
          progress:            progress,
        )
      end

      render json: {
        ok: true,
        queued: true,
        job_id: job_id,
        destinatarios: to_list,
        cc: cc_list,
        bcc: bcc_list,
        mensaje: "Reporte en proceso. Hacé polling a /enviar_email_status/:job_id para ver el progreso.",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[ReporteOpsCvController#enviar_email] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # v3.3.44: GET /api/reporte_ops_cv/enviar_email_status/:job_id
    # Polling para que el frontend muestre el progreso del envío.
    def enviar_email_status
      job = BackgroundEmailJobsHelper.get_status(params[:job_id].to_s)
      if job.nil?
        return render(json: { ok: false, error: "Job no encontrado o expirado (>30 min)" },
                      status: :not_found)
      end
      render json: BackgroundEmailJobsHelper.serialize(job)
    end

    # ──────────────────────────────────────────────────────────────────────
    # v3.3.36: Export Excel async — soluciona el HTTP 502 (Ingress NGINX
    # timeout ~60s) cuando hay > 5000 servicios. Patrón = mismo de
    # MINTIC / Saldo Recaudos / Comisiones: Thread + @@jobs + polling.
    #
    # Flujo:
    #   1. GET /exportar_async              → arranca job, devuelve job_id (HTTP 202)
    #   2. GET /export_status/:job_id       → polling, HTTP 202 mientras corre,
    #                                          HTTP 200 con listo_para_descargar=true
    #                                          cuando termina.
    #   3. GET /exportar_async?download=1&job_id=X → devuelve el xlsx binario.
    # ──────────────────────────────────────────────────────────────────────

    @@export_jobs = {}
    @@export_jobs_mutex = Mutex.new
    EXPORT_JOB_TTL_SEC = 1_800  # 30 min

    # v3.3.x: directorio en disco local del app donde se guardan los xlsx ya
    # generados, con nombre determinista "<job_id>.xlsx". Usar Rails.root/tmp
    # hace el comportamiento más estable en contenedores y facilita depurar
    # cuando /tmp es volátil o aislado por worker.
    EXPORT_DIR = Rails.root.join("tmp", "reporte_ops_cv_exports")

    # v3.3.171: job_id llega del cliente (query/ruta) y arma un path en disco.
    # Siempre es SecureRandom.hex(16): cualquier otra forma (p.ej. `../`) se
    # rechaza antes de tocar el filesystem.
    JOB_ID_RE = /\A[0-9a-f]{32}\z/

    def self.job_id_valido!(job_id)
      raise QueriesService::ParametroInvalido, "job_id inválido" unless job_id.to_s.match?(JOB_ID_RE)
      job_id.to_s
    end

    def self.export_file_path(job_id)
      EXPORT_DIR.join("#{job_id_valido!(job_id)}.xlsx").to_s
    end

    def self.export_status_path(job_id)
      EXPORT_DIR.join("#{job_id_valido!(job_id)}.status").to_s
    end

    def exportar_async
      desde    = desde_param
      hasta    = hasta_param
      estado   = params[:estado].to_s.strip
      next_day = params[:next_day].to_s.strip
      ciudad   = params[:ciudad].to_s.strip
      relanzado = ReporteOpsCvFiltros.normalizar_relanzado(params[:relanzado])
      formato  = formato_param

      # Branch 3: descarga del Excel ya generado
      if params[:download].to_s == "1" && params[:job_id].present?
        return _descargar_export(params[:job_id].to_s)
      end

      # v3.3.122: el formato entra al cache_key — si no, pedir "Data Cliente"
      # después de "Data Interna" devolvía el archivo interno cacheado.
      cache_key = "export_#{desde}_#{hasta}_#{estado}_#{next_day}_#{ciudad}_#{relanzado}_#{formato}"
      hit = @@export_jobs_mutex.synchronize do
        @@export_jobs.find { |_, j| j[:cache_key] == cache_key && j[:status] == :done }
      end
      if hit
        return render json: {
          ok: true, async: false, job_id: hit[0], status: "done",
          listo_para_descargar: true,
        }
      end

      # Lanzar job nuevo
      job_id = SecureRandom.hex(16)
      FileUtils.mkdir_p(EXPORT_DIR)
      File.write(self.class.export_status_path(job_id), { status: "running", started_at: Time.now.to_f }.to_json)
      @@export_jobs_mutex.synchronize do
        @@export_jobs[job_id] = {
          status: :running, cache_key: cache_key,
          desde: desde, hasta: hasta,
          estado: estado, next_day: next_day, ciudad: ciudad, formato: formato,
          t0: Time.now,
        }
      end
      Thread.new do
        begin
          Rails.logger.info("[ReporteOpsCv export job #{job_id}] START desde=#{desde} hasta=#{hasta} estado=#{estado.inspect} ciudad=#{ciudad.inspect} relanzado=#{relanzado.inspect} formato=#{formato}")
          t_build_start = Time.now

          xlsx = Api::ExportarController.public_send(
            builder_para(formato),
            desde, hasta, ch,
            estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado,
          )

          xlsx_bytes = xlsx[:data]
          size_mb = (xlsx_bytes.bytesize.to_f / 1024 / 1024).round(2)
          Rails.logger.info("[ReporteOpsCv export job #{job_id}] xlsx generado size=#{size_mb}MB (#{(Time.now - t_build_start).round(1)}s)")

          # v3.3.39: guardar el xlsx en DISCO (Tempfile) en lugar de RAM
          # para liberar memoria del pod inmediatamente. Si quedara en el hash
          # @@export_jobs, 30-50MB se mantendrían en RAM por hasta 30 min
          # → OOMKill del pod → NGINX "no available server".
          filename  = "#{nombre_base(formato)}_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
          # v3.3.x: escribir a un path DETERMINISTA (<job_id>.xlsx) en el disco
          # compartido del pod. Ya NO usamos Tempfile porque su finalizer borra
          # el archivo cuando el objeto se recolecta (GC) — en exports largos eso
          # hacía desaparecer el archivo. Path determinista = cualquier worker
          # Puma puede servir la descarga buscando EXPORT_DIR/<job_id>.xlsx.
          FileUtils.mkdir_p(EXPORT_DIR)
          file_path = self.class.export_file_path(job_id)
          File.binwrite(file_path, xlsx_bytes)
          File.write(self.class.export_status_path(job_id), { status: "done", finished_at: Time.now.to_f, file_path: file_path }.to_json)

          # Soltar referencia a los bytes para que GC libere ~30-50MB.
          xlsx_bytes = nil
          xlsx       = nil
          GC.start
          Rails.logger.info("[ReporteOpsCv export job #{job_id}] xlsx escrito a #{file_path}, RAM liberada")

          @@export_jobs_mutex.synchronize do
            @@export_jobs[job_id][:status]    = :done
            @@export_jobs[job_id][:file_path] = file_path
            @@export_jobs[job_id][:size_mb]   = size_mb
            @@export_jobs[job_id][:filename]  = filename
            @@export_jobs[job_id][:t_elapsed] = Time.now - @@export_jobs[job_id][:t0]
          end
          Rails.logger.info(
            "[ReporteOpsCv export job #{job_id}] DONE en " \
            "#{@@export_jobs[job_id][:t_elapsed].round(1)}s, size=#{size_mb}MB"
          )
        rescue => e
          Rails.logger.error("[ReporteOpsCv export job #{job_id}] #{e.class}: #{e.message}")
          Rails.logger.error(e.backtrace.first(8).join("\n"))
          @@export_jobs_mutex.synchronize do
            @@export_jobs[job_id][:status] = :error
            @@export_jobs[job_id][:error]  = ApplicationController.error_publico(e)
          end
        end
      end

      render json: {
        ok: true, async: true, job_id: job_id, status: "queued",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[ReporteOpsCvController#exportar_async] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    def export_status
      job_id = params[:job_id].to_s
      _cleanup_export_jobs
      @@export_jobs_mutex.synchronize do
        job = @@export_jobs[job_id]
        if job.nil?
          disk_path = self.class.export_file_path(job_id)
          status_path = self.class.export_status_path(job_id)
          if File.exist?(disk_path)
            return render json: {
              ok: true, status: "done", listo_para_descargar: true,
              job_id: job_id,
              size_kb: (File.size(disk_path).to_f / 1024).round,
              t_elapsed: nil,
            }
          elsif File.exist?(status_path)
            status_json = JSON.parse(File.read(status_path)) rescue { "status" => "running" }
            return render json: {
              ok: true, async: true, status: "running",
              elapsed_sec: status_json["started_at"] ? (Time.now.to_f - status_json["started_at"]).round(1) : nil,
              job_id: job_id,
            }, status: :accepted
          end
          Rails.logger.warn("[ReporteOpsCv export_status] job missing and no disk status for #{job_id}")
          return render(json: { ok: false, error: "Job no encontrado o expirado (>30 min)" },
                        status: :not_found)
        end

        case job[:status]
        when :done
          # v3.3.39: size_mb viene del job (calculado al escribir el Tempfile)
          render json: {
            ok: true, status: "done", listo_para_descargar: true,
            job_id: job_id,
            size_kb: (job[:size_mb].to_f * 1024).round,
            t_elapsed: job[:t_elapsed].to_f.round(1),
          }
        when :error
          render json: { ok: false, error: job[:error], job_id: job_id },
                 status: :internal_server_error
        else
          elapsed = (Time.now - job[:t0]).round(1)
          render json: {
            ok: true, async: true, status: "running",
            elapsed_sec: elapsed, job_id: job_id,
          }, status: :accepted
        end
      end
    end

    private

    def _descargar_export(job_id)
      _cleanup_export_jobs
      job = @@export_jobs_mutex.synchronize { @@export_jobs[job_id] }

      # v3.3.x: el path DETERMINISTA en disco es la fuente de verdad. Con varios
      # workers Puma el job puede vivir en la memoria de OTRO worker (este verá
      # job=nil), pero el archivo sí está en el disco compartido del pod. Por eso
      # NO devolvemos 404 solo porque el hash local no tenga el job.
      disk_path = self.class.export_file_path(job_id)
      file_path = (job && job[:file_path] && File.exist?(job[:file_path])) ? job[:file_path] : disk_path

      # Si el job vive en ESTE worker y aún no terminó (y no hay archivo en
      # disco), avisamos claro en vez de un 404 confuso.
      if job && job[:status] != :done && !File.exist?(disk_path)
        return render(json: { ok: false, error: "Job aún corriendo o falló" },
                      status: :unprocessable_entity)
      end

      unless File.exist?(file_path)
        return render(json: { ok: false, error: "Archivo no disponible (job expirado o pod reiniciado). Reintentá Exportar." },
                      status: :not_found)
      end

      # v3.3.39: send_file streamea desde disco (kernel sendfile), sin cargar
      # los bytes en RAM. Necesario para evitar pico de memoria al servir
      # archivos de ~50MB.
      filename = (job && job[:filename]) ||
                 "Picap_Reporte_OPS_CV_#{params[:desde]}_#{params[:hasta]}.xlsx"
      # job puede ser nil (el job vive en la memoria de OTRO worker Puma y el
      # archivo se sirve desde el disco compartido): auditamos con el filename
      # ya resuelto, no con job[:filename], que reventaría con NoMethodError.
      audit!(tipo: "export", modulo: "reporte_ops_cv",
             accion: "descargó #{filename}", detalles: { filename: filename })
      send_file file_path,
                filename: filename,
                type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                disposition: "attachment"
    end

    def _cleanup_export_jobs
      now = Time.now
      @@export_jobs_mutex.synchronize do
        @@export_jobs.delete_if { |_id, job| (now - job[:t0]) > EXPORT_JOB_TTL_SEC }
      end
      # v3.3.x: barrer los xlsx viejos en disco por mtime. Va por fuera del hash
      # porque con varios workers Puma los archivos escritos por OTRO worker no
      # están en el hash de este proceso — solo el mtime del archivo los expira.
      Dir.glob(File.join(EXPORT_DIR, "*.xlsx")).each do |f|
        begin
          File.delete(f) if (now - File.mtime(f)) > EXPORT_JOB_TTL_SEC
        rescue => e
          Rails.logger.warn("[ReporteOpsCv export cleanup] no se pudo borrar #{f}: #{e.message}")
        end
      end
      Dir.glob(File.join(EXPORT_DIR, "*.status")).each do |f|
        begin
          File.delete(f) if (now - File.mtime(f)) > EXPORT_JOB_TTL_SEC
        rescue => e
          Rails.logger.warn("[ReporteOpsCv export cleanup] no se pudo borrar #{f}: #{e.message}")
        end
      end
    rescue => e
      Rails.logger.warn("[ReporteOpsCv export cleanup] #{e.class}: #{e.message}")
    end

    # v3.3.43: cleanup de @@load_jobs
    def _cleanup_load_jobs
      now = Time.now
      @@load_jobs_mutex.synchronize do
        @@load_jobs.delete_if { |_id, job| (now - job[:t0]) > LOAD_JOB_TTL_SEC }
      end
    end


    def parse_email_list(val)
      return [] if val.nil?
      raw = val.is_a?(Array) ? val.join(",") : val.to_s
      raw.split(/[,;\s\n]+/).map(&:strip).reject(&:empty?).uniq
    end

    def validar_rol_reporte_ops_cv
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    # metricas: hash opcional; se llena con el tiempo de cada fase de la carga
    # para poder mostrarlo en pantalla (ver QueriesService.cargar_reporte_ops_cv).
    def cargar_filas(desde:, hasta:, estado: "", next_day: "", ciudad: "", relanzado: "", metricas: nil)
      # v3.3.120: carga en 2 fases (ver QueriesService.cargar_reporte_ops_cv)
      # para no re-escanear bookings FINAL ~5x.
      rows = QueriesService.cargar_reporte_ops_cv(ch, desde, hasta, metricas: metricas)
                           .map { |r| normalizar(r) }
      # v3.3.157: los filtros viven en un solo lugar (también los usan los
      # builders de Excel) para que tabla, archivo y email coincidan siempre.
      ReporteOpsCvFiltros.aplicar(rows, estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado)
    end

    def normalizar(r)
      {
        "uuid_booking"                    => r["uuid_booking"].to_s,
        # v3.3.122: columnas que solo consume la hoja "Data Cliente" (el archivo
        # que se le entrega a Cruz Verde). La hoja "Data Interna" no las usa.
        "id_parada"                       => r["id_parada"].to_s,
        "estado_cliente"                  => r["estado_cliente"].to_s,
        "descripcion_cliente"             => r["descripcion_cliente"].to_s,
        "iniciado"                        => r["iniciado"].to_s,
        "asignado"                        => r["asignado"].to_s,
        "llego_al_origen"                 => r["llego_al_origen"].to_s,
        "salio_de_origen"                 => r["salio_de_origen"].to_s,
        "llego_donde_el_cliente"          => r["llego_donde_el_cliente"].to_s,
        "id_paquete"                      => r["id_paquete"].to_s,
        "fecha_entrega_paquete"           => r["fecha_entrega_paquete"].to_s,
        "descripcion"                     => r["descripcion"].to_s,
        "fecha_devolucion_paquete"        => r["fecha_devolucion_paquete"].to_s,
        "fecha_cancelacion_paquete"       => r["fecha_cancelacion_paquete"].to_s,
        "fecha_paquete_no_recibido"       => r["fecha_paquete_no_recibido"].to_s,
        "estado"                          => r["estado"].to_s,
        "programado"                      => r["programado"].to_s,
        "next_day"                        => r["next_day"].to_s,
        "finalizado_fallido"              => r["finalizado_fallido"].to_s,
        "finalizo_servicio"               => r["finalizo_servicio"].to_s,
        "num_orden"                       => r["num_orden"].to_s,
        "nombre_usuario"                  => r["nombre_usuario"].to_s,
        "nombre_empresa"                  => r["nombre_empresa"].to_s,
        "id_piloto"                       => r["id_piloto"].to_s,
        "nombre_piloto"                   => r["nombre_piloto"].to_s,
        "ciudad"                          => r["ciudad"].to_s,
        "localidad_origen"                => r["localidad_origen"].to_s,
        "localidad_destino"               => r["localidad_destino"].to_s,
        "direccion_origen"                => r["direccion_origen"].to_s,
        "direccion_de_destino"            => r["direccion_de_destino"].to_s,
        "parada_de_regreso"               => r["parada_de_regreso"].to_s,
        "nombre_cliente"                  => r["nombre_cliente"].to_s,
        "telefono_cliente"                => r["telefono_cliente"].to_s,
        # v3.3.123: Razón de la no entrega (reemplaza a teléfono en Data Interna)
        "razon_no_entrega"                => r["razon_no_entrega"].to_s,
        "duracion_espera"                 => r["duracion_espera"].to_i,
        "duracion_servicio_copy"          => r["duracion_servicio_copy"].to_i,
        # v3.3.122: sin redondear. La hoja "Data Cliente" tiene que traer la
        # misma precisión que el archivo del cliente; la interna sigue
        # redondeando a 2 decimales en su propio builder, así que no cambia.
        # La UI ya formatea con toFixed() al pintar.
        # v3.3.156: relanzamiento (padre -> hijo) y el hueco entre el cierre del
        # padre y la aceptación del hijo. El hueco va en minutos ENTEROS + texto
        # + segundos: con un decimal (20.5) Excel en español lo leía como 205.
        # nil = el booking no viene de un relanzamiento.
        "relanzamiento"                   => r["relanzamiento"].to_s,
        "hueco_relanzamiento_min"         => entero_o_nil(r["hueco_relanzamiento_min"]),
        "hueco_relanzamiento_txt"         => r["hueco_relanzamiento_txt"].to_s,
        "hueco_relanzamiento_seg"         => entero_o_nil(r["hueco_relanzamiento_seg"]),
        "cierre_servicio_anterior"        => r["cierre_servicio_anterior"].to_s,
        "estado_servicio_anterior"        => r["estado_servicio_anterior"].to_s,
        "fuente_cierre"                   => r["fuente_cierre"].to_s,
        "intentos_previos"                => r["intentos_previos"].to_i,
        "min_tiempo_de_relanzamiento_min" => r["min_tiempo_de_relanzamiento_min"].to_f,
        "min_tiempo_de_servicio"          => r["min_tiempo_de_servicio"].to_f,
        "latitud"                         => r["latitud"].to_f,
        "longitud"                        => r["longitud"].to_f,
        "sede"                            => r["sede"].to_s,
        "costo_servicio"                  => r["costo_servicio"].to_f,
        "distancia_km"                    => r["distancia_km"].to_f,
        "llegada_a_origen_min"            => r["llegada_a_origen_min"].to_f,
        "orden_parada"                    => r["orden_parada"].to_i,
        "valor_declarado"                 => r["valor_declarado"].to_f,
      }
    end

    # nil se queda nil (sin relanzamiento = sin hueco, no "hueco 0").
    def entero_o_nil(v)
      s = v.to_s.strip
      s.empty? || s == "null" ? nil : s.to_f.round
    end

    # KPIs ejecutivos + breakdowns
    def calcular_stats(rows)
      total      = rows.size
      finalizados = rows.count { |r| r["estado"] == "Finalizado" }
      cancelados  = rows.count { |r| r["estado"] == "Cancelado"  }
      expirados   = rows.count { |r| r["estado"] == "Expirado"   }
      sin_clasif  = rows.count { |r| r["estado"].to_s.start_with?("Status [") }
      fallidos    = rows.count { |r| r["finalizado_fallido"] == "SI" }
      same_day    = rows.count { |r| r["next_day"] == "Same Day" }
      next_day_n  = rows.count { |r| r["next_day"] == "Next Day" }
      costo_total = rows.sum { |r| r["costo_servicio"].to_f }
      distancia_total = rows.sum { |r| r["distancia_km"].to_f }
      tiempos = rows.map { |r| r["min_tiempo_de_servicio"].to_f }.reject(&:zero?)
      tiempo_avg  = tiempos.empty? ? 0 : (tiempos.sum / tiempos.size)
      n_unique_bookings = rows.map { |r| r["uuid_booking"] }.uniq.size
      n_unique_paquetes = rows.map { |r| r["id_paquete"] }.uniq.size

      # Tendencia diaria por fecha_iniciado (yyyy-mm-dd)
      por_dia = rows.group_by { |r| r["iniciado"].to_s[0, 10] }
                    .map { |fecha, grupo| {
                      fecha: fecha,
                      cant:  grupo.size,
                      finalizados: grupo.count { |g| g["estado"] == "Finalizado" },
                      costo: grupo.sum { |g| g["costo_servicio"].to_f }.round(2),
                    } }
                    .sort_by { |h| h[:fecha] }

      # Top ciudades por #servicios
      top_ciudades = rows.group_by { |r| r["ciudad"].to_s.empty? ? "(sin ciudad)" : r["ciudad"] }
                         .map { |c, g| { ciudad: c, cant: g.size,
                                          finalizados: g.count { |x| x["estado"] == "Finalizado" },
                                          costo: g.sum { |x| x["costo_servicio"].to_f }.round(2) } }
                         .sort_by { |h| -h[:cant] }
                         .first(10)

      # Top usuarios (passengers / sucursales)
      top_usuarios = rows.group_by { |r| r["nombre_usuario"].to_s.empty? ? "(sin nombre)" : r["nombre_usuario"] }
                         .map { |u, g| { usuario: u, cant: g.size,
                                          costo: g.sum { |x| x["costo_servicio"].to_f }.round(2) } }
                         .sort_by { |h| -h[:cant] }
                         .first(10)

      # Top motivos de fallo / cancelación (descripcion).
      # descripcion ahora lleva el estado de TODO paquete (entregado, recolectado,
      # etc.), así que aquí solo contamos los estados "con problema" para que este
      # widget siga siendo un ranking de fallos/cancelaciones y no cuente entregados.
      # "Paquete en espera de recolección" (status_cd 0) entra en la lista porque
      # antes se rotulaba "Paquete no recolectado" y ya se contaba aquí; separar
      # los dos textos no debe cambiar el total del widget, solo desglosarlo.
      estados_problema = [
        "Paquete no recolectado", "Paquete en espera de recolección",
        "Paquete no entregado", "Paquete devuelto", "Paquete cancelado",
        "Paquete recolectado sin entregar"
      ]
      top_motivos = rows.select { |r| estados_problema.include?(r["descripcion"].to_s.strip) }
                        .group_by { |r| r["descripcion"].to_s.strip }
                        .map { |m, g| { motivo: m, cant: g.size } }
                        .sort_by { |h| -h[:cant] }
                        .first(10)

      pct = ->(n) { total > 0 ? (n.to_f / total * 100).round(1) : 0 }

      {
        total:                total,
        bookings_unicos:      n_unique_bookings,
        paquetes_unicos:      n_unique_paquetes,
        finalizados:          finalizados,
        cancelados:           cancelados,
        expirados:            expirados,
        sin_clasificar:       sin_clasif,
        fallidos:             fallidos,
        same_day:             same_day,
        next_day:             next_day_n,
        pct_finalizados:      pct.(finalizados),
        pct_cancelados:       pct.(cancelados),
        pct_fallidos:         pct.(fallidos),
        costo_total:          costo_total.round(2),
        distancia_total:      distancia_total.round(2),
        tiempo_promedio_min:  tiempo_avg.round(2),
        por_dia:              por_dia,
        top_ciudades:         top_ciudades,
        top_usuarios:         top_usuarios,
        top_motivos:          top_motivos,
      }
    end

    def construir_html_email(desde, hasta, rows, mensaje_usuario, usuario, formato = "interna")
      cliente   = (formato == "cliente")
      hoja_txt  = cliente ? "Data Cliente" : "Data Interna"
      n_cols    = cliente ? 38 : 42
      fmt_num   = ->(n) { (n || 0).to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\1.').reverse }
      fmt_money = ->(n) { "$ #{fmt_num.((n || 0).abs)}" }
      total       = rows.size
      finalizados = rows.count { |r| r["estado"] == "Finalizado" }
      cancelados  = rows.count { |r| r["estado"] == "Cancelado"  }
      fallidos    = rows.count { |r| r["finalizado_fallido"] == "SI" }
      costo_total = rows.sum { |r| r["costo_servicio"].to_f }
      pct = ->(n) { total > 0 ? "#{(n.to_f / total * 100).round(1)}%" : "0%" }
      msj_html = MensajeEmailService.bloque(mensaje_usuario)

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#F5F3FF;color:#1F2937;">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#F5F3FF;padding:20px 0">
            <tr><td align="center">
              <table cellpadding="0" cellspacing="0" border="0" width="640" style="background:#ffffff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
                <tr><td style="background:linear-gradient(90deg,#0e7490 0%,#0369a1 100%);padding:24px 28px;color:#ffffff">
                  <div style="font-size:22px;font-weight:700;letter-spacing:-0.5px">🚀 Reporte Operaciones CV</div>
                  <div style="font-size:13px;margin-top:6px;opacity:0.92">Período: #{desde} → #{hasta}</div>
                </td></tr>
                <tr><td style="padding:28px">
                  <p style="margin:0 0 12px;font-size:14px">Hola,</p>
                  <p style="margin:0 0 12px;font-size:14px;line-height:1.5">Te compartimos el reporte de operaciones Cruz Verde del período indicado. El detalle completo (#{n_cols} columnas, 1 fila por paquete) está en el archivo Excel adjunto.</p>
                  #{msj_html}
                  <h3 style="color:#0e7490;margin:24px 0 12px;font-size:15px">📈 Resumen ejecutivo</h3>
                  <table cellpadding="0" cellspacing="6" border="0" width="100%" style="margin:0 -6px">
                    <tr>
                      <td style="background:#E0F2FE;border-top:3px solid #0e7490;padding:12px;border-radius:6px;width:50%">
                        <div style="font-size:22px;font-weight:700;color:#1F2937">#{fmt_num.(total)}</div>
                        <div style="font-size:11px;color:#6B7280;margin-top:4px">Servicios (paquetes)</div>
                      </td>
                      <td style="background:#DCFCE7;border-top:3px solid #16A34A;padding:12px;border-radius:6px;width:50%">
                        <div style="font-size:22px;font-weight:700;color:#166534">#{fmt_num.(finalizados)} · #{pct.(finalizados)}</div>
                        <div style="font-size:11px;color:#166534;margin-top:4px">Finalizados</div>
                      </td>
                    </tr>
                    <tr>
                      <td style="background:#FEE2E2;border:1px solid #FCA5A5;padding:12px;border-radius:6px">
                        <div style="font-size:11px;color:#991B1B">Cancelados · Fallidos</div>
                        <div style="font-size:18px;font-weight:700;color:#991B1B;margin-top:4px">#{fmt_num.(cancelados)} · #{fmt_num.(fallidos)}</div>
                      </td>
                      <td style="background:#FAFAFA;border:1px solid #E5E7EB;padding:12px;border-radius:6px">
                        <div style="font-size:11px;color:#6B7280">Costo total servicios</div>
                        <div style="font-size:18px;font-weight:700;color:#0e7490;margin-top:4px">#{fmt_money.(costo_total)}</div>
                      </td>
                    </tr>
                  </table>
                  <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 <strong>Adjunto:</strong> archivo Excel (.xlsx) — formato #{hoja_txt}, #{n_cols} columnas y todas las filas del período (paquetes Pibox para companies Cruz Verde).</p>
                </td></tr>
                <tr><td style="background:#F9FAFB;padding:16px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                  Generado automáticamente · <strong style="color:#0e7490">Picap Monitoreo</strong> · #{Time.now.strftime('%d/%m/%Y %H:%M')}<br>
                  Por: #{ERB::Util.h(usuario || 'sistema')}
                </td></tr>
              </table>
            </td></tr>
          </table>
        </body></html>
      HTML
    end

    # v3.3.122: "interna" (default, el archivo que ya se comparte internamente)
    # o "cliente" (las 38 columnas que recibe Cruz Verde).
    def formato_param
      params[:formato].to_s.strip == "cliente" ? "cliente" : "interna"
    end

    def builder_para(formato)
      formato == "cliente" ? :build_reporte_ops_cv_cliente_xlsx : :build_reporte_ops_cv_xlsx
    end

    def nombre_base(formato)
      formato == "cliente" ? "Picap_Reporte_OPS_CV_Cliente" : "Picap_Reporte_OPS_CV"
    end

    # v3.3.170: se BORRÓ el override local de desde_param/hasta_param. Devolvía
    # params[:desde] crudo y shadoweaba la versión de ApplicationController, que
    # valida formato de fecha → era inyección por toDate('%{fecha_desde}').
    # Ahora hereda la validada.

    def limpiar(obj)
      ClickhouseClient.limpiar(obj)
    end
  end
end
