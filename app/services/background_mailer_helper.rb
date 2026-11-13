# app/services/background_mailer_helper.rb
# v3.3.20: helper común para enviar emails en background sin bloquear el
# request. Patrón:
#   def enviar_email
#     # validar y capturar params como locals
#     BackgroundMailerHelper.run("MiModulo") do
#       rows = cargar_filas(...)
#       xlsx = ExportarController.build_mi_xlsx(...)
#       ResendMailerService.send_email(to:, subject:, html:, ...)
#     end
#     render json: { ok: true, queued: true, ... }, status: :accepted
#   end
#
# Beneficios:
# - El proxy frontend tiene timeout ~60s. Queries CH pueden tomar 2-3 min.
#   Si todo es sync, el cliente recibe 502 aunque el email llegue OK.
# - Con run() respondemos 202 al instante; el thread sigue solo.
# - Errores van solo a Rails.logger (no pueden ser reportados al cliente
#   que ya cerró conexión). Si necesitamos confirmación firme, agregar
#   ActiveJob+Sidekiq en una futura iteración.
module BackgroundMailerHelper
  TABLA_AUDIT = "picapmongoprod.dashboard_audit_log".freeze

  # Ejecuta el bloque en un thread separado y DEJA RASTRO del resultado en la
  # auditoría (módulo Auditoría del portal / dashboard_audit_log).
  #
  # Por qué: el request responde 202 "el email llegará en unos minutos" apenas
  # arranca el thread, así que si Resend rechaza el envío —remitente no
  # habilitado (403), API key vencida, adjunto demasiado grande— el error moría
  # en Rails.logger y para quien lo mandó era indistinguible de un envío
  # exitoso. Pasó en jul-2026 con MoviiRed: varios días de reportes que nunca
  # salieron y nadie tenía cómo comprobarlo sin entrar al pod.
  #
  # usuario/destinatarios son opcionales para no romper los call sites que ya
  # existen; sin ellos igual queda registrado qué módulo falló y por qué.
  def self.run(label, usuario: "", destinatarios: [], &block)
    Thread.new do
      t0 = Time.now
      begin
        block.call
        Rails.logger.info("[BackgroundMailer/#{label}] OK")
        auditar(label: label, usuario: usuario, destinatarios: destinatarios,
                ok: true, detalle: "", segundos: Time.now - t0)
      rescue => e
        Rails.logger.error("[BackgroundMailer/#{label}] #{e.class}: #{e.message}")
        Rails.logger.error(e.backtrace.first(8).join("\n")) if e.backtrace
        auditar(label: label, usuario: usuario, destinatarios: destinatarios,
                ok: false, detalle: "#{e.class}: #{e.message}", segundos: Time.now - t0)
      end
    end
  end

  # Best-effort: si la auditoría falla, se loguea y ya. Nunca debe tapar el
  # error original del envío.
  def self.auditar(label:, usuario:, destinatarios:, ok:, detalle:, segundos:)
    dest   = Array(destinatarios).reject { |d| d.to_s.strip.empty? }
    accion = ok ? "envió el correo de #{label}" : "FALLÓ el envío del correo de #{label}"
    accion += " a #{dest.join(', ')}" if dest.any?

    detalles = {
      modulo:        label,
      resultado:     ok ? "enviado" : "error",
      destinatarios: dest,
      error:         detalle,
      segundos:      segundos.to_f.round(1),
    }.to_json

    ClickhouseClient.query(<<~SQL)
      INSERT INTO #{TABLA_AUDIT}
      (id, ts, usuario, rol, tipo, modulo, accion, detalles, ip, user_agent)
      VALUES
      ('#{SecureRandom.uuid}', now(),
       '#{esc(usuario)}', '', 'other', '#{esc(label.to_s[0, 80])}',
       '#{esc(accion[0, 200])}', '#{esc(detalles[0, 4000])}', '', 'background-mailer')
    SQL
  rescue => e
    Rails.logger.warn("[BackgroundMailer/#{label}] no se pudo auditar el envío: #{e.class}: #{e.message}")
  end

  def self.esc(v) = QueriesService.lit(v)

  # Parser tolerante: acepta string separado por coma/semicolon/whitespace,
  # devuelve array de strings únicos y trimmed. Útil en cada controller.
  def self.parse_email_list(val)
    return [] if val.nil?
    raw = val.is_a?(Array) ? val.join(",") : val.to_s
    raw.split(/[,;\s\n]+/).map(&:strip).reject(&:empty?).uniq
  end

  # Validador de formato email (lista). Devuelve [validos, invalidos]
  RX_EMAIL = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/.freeze
  def self.split_validos(emails)
    emails.partition { |e| e.match?(RX_EMAIL) }
  end
end
