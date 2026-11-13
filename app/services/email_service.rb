# app/services/email_service.rb
# Helper de email para calendario / reset_password. Antes usaba SMTP directo
# (gem `mail`); ahora delega en ResendMailerService (HTTP a Resend.com).
# Mantenemos el mismo contrato `[ok, error_message]` para no romper callers.

module EmailService
  # OJO: este default se usa para armar el link de reset de contraseña.
  # Debe ser el host de producción real (monitoring.picap.io). El viejo
  # default apuntaba a picap-monitoreo.onrender.com (host muerto / otro
  # TOKEN_SECRET) → el token no validaba y el correo de recuperación
  # mostraba "El enlace expiró o es inválido" al instante.
  APP_URL = ENV.fetch("APP_URL", "https://monitoring.picap.io")

  # Retorna [ok, error_message]
  def self.enviar(destinatario:, asunto:, cuerpo_html:)
    ResendMailerService.send_email(
      to:      destinatario,
      subject: asunto,
      html:    cuerpo_html,
    )
    [true, nil]
  rescue ResendMailerService::ConfigError => e
    Rails.logger.warn("[Email] #{e.message}")
    [false, e.message]
  rescue => e
    Rails.logger.error("[Email] #{e.class}: #{e.message}")
    [false, e.message]
  end

  # ── Templates ──────────────────────────────────────────────────────────────

  def self.cuerpo_nueva_tarea(titulo:, fecha_display:, hora:, nombre_creador:)
    hora_display = hora.present? ? hora : "Sin hora definida"
    <<~HTML
      <div style="font-family:Arial,sans-serif;max-width:500px;margin:0 auto;background:#f9fafb;border-radius:12px;overflow:hidden;">
        <div style="background:linear-gradient(135deg,#4c1d95,#7c3aed);padding:24px 32px;text-align:center;">
          <h1 style="color:#fff;margin:0;font-size:20px">📅 Picap Monitoreo</h1>
          <p style="color:rgba(255,255,255,.8);margin:4px 0 0;font-size:12px">Nueva tarea en el calendario</p>
        </div>
        <div style="padding:24px 32px;background:#fff;">
          <h2 style="color:#1e1b4b;font-size:16px;margin:0 0 16px">Tienes una nueva tarea programada</h2>
          <div style="background:#f5f3ff;border-left:4px solid #7c3aed;border-radius:0 8px 8px 0;padding:14px 16px;margin-bottom:16px;">
            <div style="font-size:18px;font-weight:700;color:#1e1b4b;margin-bottom:8px">#{titulo}</div>
            <div style="font-size:13px;color:#374151;margin-bottom:4px;">📆 <strong>Fecha:</strong> #{fecha_display}</div>
            <div style="font-size:13px;color:#374151;">🕐 <strong>Hora:</strong> #{hora_display}</div>
          </div>
          <p style="font-size:13px;color:#6b7280;margin:0">Agregado por <strong>#{nombre_creador}</strong>.</p>
          <hr style="border:none;border-top:1px solid #e5e7eb;margin:16px 0;">
          <p style="color:#9ca3af;font-size:11px;margin:0">Picap Monitoreo · Sistema interno · No responder.</p>
        </div>
      </div>
    HTML
  end

  def self.cuerpo_recordatorio(titulo:, fecha_display:, hora:)
    <<~HTML
      <div style="font-family:Arial,sans-serif;max-width:500px;margin:0 auto;background:#f9fafb;border-radius:12px;overflow:hidden;">
        <div style="background:linear-gradient(135deg,#4c1d95,#7c3aed);padding:24px 32px;text-align:center;">
          <h1 style="color:#fff;margin:0;font-size:20px">⏰ Recordatorio</h1>
          <p style="color:rgba(255,255,255,.8);margin:4px 0 0;font-size:12px">Picap Monitoreo · Calendario</p>
        </div>
        <div style="padding:24px 32px;background:#fff;">
          <h2 style="color:#1e1b4b;font-size:15px;margin:0 0 16px">Es hora de tu tarea programada</h2>
          <div style="background:#f5f3ff;border-left:4px solid #7c3aed;border-radius:0 8px 8px 0;padding:14px 16px;">
            <div style="font-size:20px;font-weight:700;color:#1e1b4b;margin-bottom:10px">#{titulo}</div>
            <div style="font-size:13px;color:#374151;margin-bottom:4px;">📆 <strong>Fecha:</strong> #{fecha_display}</div>
            <div style="font-size:14px;color:#7c3aed;font-weight:700;">⏰ <strong>Hora:</strong> #{hora}</div>
          </div>
          <hr style="border:none;border-top:1px solid #e5e7eb;margin:14px 0;">
          <p style="color:#9ca3af;font-size:11px;margin:0">Picap Monitoreo · Sistema interno · No responder.</p>
        </div>
      </div>
    HTML
  end

  # ── Centro de Alertas ────────────────────────────────────────────────────
  # Correo para una alerta nueva de severidad Alta/Crítica.
  SEV_COLOR = {
    "critica"     => %w[#7f1d1d #fecaca 🔴],
    "alta"        => %w[#9a3412 #fed7aa 🟠],
    "media"       => %w[#854d0e #fef08a 🟡],
    "informativa" => %w[#166534 #bbf7d0 🟢],
  }.freeze

  def self.cuerpo_alerta(modulo:, tipo:, severidad:, fecha:, descripcion:, accion:, url:)
    sev   = severidad.to_s.downcase
    fg, bg, icono = SEV_COLOR[sev] || SEV_COLOR["media"]
    accion_html = accion.to_s.empty? ? "" : %Q(
      <div style="background:#f5f3ff;border-left:4px solid #7c3aed;border-radius:0 8px 8px 0;padding:12px 14px;margin-top:14px;">
        <div style="font-size:12px;font-weight:700;color:#4c1d95;margin-bottom:4px;">Acción recomendada</div>
        <div style="font-size:13px;color:#374151;">#{ERB::Util.h(accion)}</div>
      </div>)
    <<~HTML
      <div style="font-family:Arial,sans-serif;max-width:540px;margin:0 auto;background:#f9fafb;border-radius:12px;overflow:hidden;">
        <div style="background:linear-gradient(135deg,#4c1d95,#7c3aed);padding:22px 32px;">
          <h1 style="color:#fff;margin:0;font-size:19px">🔔 Centro de Alertas · Picap Monitoreo</h1>
          <p style="color:rgba(255,255,255,.85);margin:4px 0 0;font-size:12px">#{ERB::Util.h(modulo)}</p>
        </div>
        <div style="padding:24px 32px;background:#fff;">
          <span style="display:inline-block;background:#{bg};color:#{fg};padding:4px 12px;border-radius:12px;font-size:12px;font-weight:700;">
            #{icono} Severidad #{ERB::Util.h(sev.capitalize)}
          </span>
          <div style="font-size:12px;color:#9ca3af;margin-top:12px;">#{ERB::Util.h(tipo.to_s.tr('_', ' ').capitalize)} · #{ERB::Util.h(fecha)}</div>
          <p style="color:#1f2937;font-size:14px;line-height:1.55;margin:12px 0 0;">#{ERB::Util.h(descripcion)}</p>
          #{accion_html}
          <div style="text-align:center;margin:22px 0 6px;">
            <a href="#{url}" style="background:linear-gradient(135deg,#7c3aed,#4c1d95);color:#fff;padding:12px 28px;border-radius:8px;text-decoration:none;font-weight:700;font-size:14px;">
              Abrir módulo →
            </a>
          </div>
          <hr style="border:none;border-top:1px solid #e5e7eb;margin:16px 0;">
          <p style="color:#9ca3af;font-size:11px;margin:0">Picap Monitoreo · Alerta automática · No responder.</p>
        </div>
      </div>
    HTML
  end

  def self.cuerpo_reset_password(nombre:, usuario:, reset_url:)
    <<~HTML
      <div style="font-family:Arial,sans-serif;max-width:480px;margin:0 auto;background:#f9fafb;border-radius:12px;overflow:hidden;">
        <div style="background:linear-gradient(135deg,#4c1d95,#7c3aed);padding:28px 32px;text-align:center;">
          <h1 style="color:#fff;margin:0;font-size:22px">🏍️ Picap Monitoreo</h1>
        </div>
        <div style="padding:28px 32px;background:#fff;">
          <h2 style="color:#1e1b4b;font-size:18px;margin:0 0 12px">Restablece tu contraseña</h2>
          <p style="color:#374151;font-size:14px;">Hola <strong>#{nombre}</strong>,</p>
          <p style="color:#374151;font-size:14px;">Recibimos una solicitud para restablecer la contraseña de tu cuenta <strong>#{usuario}</strong>.</p>
          <div style="text-align:center;margin:24px 0;">
            <a href="#{reset_url}" style="background:linear-gradient(135deg,#7c3aed,#4c1d95);color:#fff;padding:12px 28px;border-radius:8px;text-decoration:none;font-weight:700;font-size:14px;">
              🔐 Restablecer contraseña
            </a>
          </div>
          <p style="color:#6b7280;font-size:12px;">Este enlace expira en <strong>1 hora</strong>.</p>
          <hr style="border:none;border-top:1px solid #e5e7eb;margin:20px 0;">
          <p style="color:#9ca3af;font-size:11px;margin:0">Picap Monitoreo · Sistema interno · No responder.</p>
        </div>
      </div>
    HTML
  end
end
