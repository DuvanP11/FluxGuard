# app/controllers/concerns/auditable.rb
# v3.3.121 — Registro de auditoría centralizado (picapmongoprod.dashboard_audit_log).
#
# POR QUÉ ESTO VIVE EN EL SERVIDOR:
# La auditoría dependía enteramente de que el front llamara POST /api/audit/log.
# El único call site (dashboard.html.erb, `if (window._sesionToken)`) nunca se
# ejecutó: `let _sesionToken` no crea propiedad en `window`, así que el guard era
# siempre falso y el catch vacío de al lado se comía el silencio. Resultado: cero
# eventos propios durante meses, y un panel de auditoría que parecía funcionar.
# Los logins que se veían eran legado del backend Python anterior.
#
# Auditar acá, donde ya vivimos current_usuario/current_rol, hace que el registro
# no dependa del navegador ni de que alguien se acuerde de llamarlo desde el JS.
#
# Es best-effort por diseño: si el INSERT falla, se loguea y se sigue. Auditar
# NUNCA debe romperle la operación al usuario.
module Auditable
  extend ActiveSupport::Concern

  TABLA_AUDIT   = "picapmongoprod.dashboard_audit_log".freeze
  # password_reset_admin: reset de contraseña hecho por un admin sobre otra
  # cuenta. Va en la whitelist (y no cae a "other") porque es una acción
  # sensible que hay que poder filtrar sola en la auditoría.
  TIPOS_VALIDOS = %w[login logout login_failed password_reset_admin view_open export button filter api_call other].freeze

  # usuario/rol son overridables porque en el login todavía no hay sesión creada
  # (y en un login fallido puede no haber usuario válido en absoluto).
  def audit!(tipo:, modulo:, accion:, detalles: {}, usuario: nil, rol: nil)
    tipo = tipo.to_s.downcase
    tipo = "other" unless TIPOS_VALIDOS.include?(tipo)

    det = detalles.is_a?(String) ? detalles : detalles.to_json
    ch.query(sql_audit(
      tipo:     tipo,
      modulo:   modulo.to_s[0, 80],
      accion:   accion.to_s[0, 200],
      detalles: det.to_s[0, 4000],
      usuario:  (usuario || current_usuario).to_s,
      rol:      (rol     || current_rol).to_s,
    ))
    true
  rescue => e
    Rails.logger.warn("[audit] no se pudo registrar #{tipo}/#{modulo}: #{e.class}: #{e.message}")
    false
  end

  private

  def sql_audit(tipo:, modulo:, accion:, detalles:, usuario:, rol:)
    # TODO: el cliente de ClickHouse no expone bind params, por eso el escape
    # manual. Los campos ya vienen acotados por longitud y `tipo` sale de una
    # whitelist, pero migrar a params cuando el cliente lo soporte.
    esc = ->(v) { QueriesService.lit(v) }
    # v3.3.171: request.remote_ip (respeta los proxies de confianza) en vez del
    # PRIMER valor de X-Forwarded-For, que lo escribe el cliente y permitía
    # firmar la auditoría con cualquier IP.
    ip  = request.remote_ip.to_s
    ua  = request.headers["User-Agent"].to_s[0, 300]
    <<~SQL
      INSERT INTO #{TABLA_AUDIT}
      (id, ts, usuario, rol, tipo, modulo, accion, detalles, ip, user_agent)
      VALUES
      ('#{SecureRandom.uuid}', now(),
       '#{esc.(usuario)}', '#{esc.(rol)}',
       '#{tipo}', '#{esc.(modulo)}',
       '#{esc.(accion)}', '#{esc.(detalles)}',
       '#{esc.(ip[0, 64])}', '#{esc.(ua)}')
    SQL
  end
end
