# config/initializers/rack_attack.rb
#
# Límite de peticiones por IP. Hasta el incidente 2026-10-01 NO existía ninguno:
# una sola IP (149.88.111.74) pegó contra /api/login y /api/register durante más
# de cuatro horas probando inyecciones sin que nada la frenara.
#
# Esto corta por IP. El bloqueo por CUENTA (tras N contraseñas falladas) lo hace
# Devise :lockable en UsuarioPortal. Son complementarios: uno frena a una IP
# martillando muchas cuentas, el otro protege una cuenta martillada desde muchas
# IPs.
#
# ⚠️ No debe tumbar el portal si Rack::Attack falla: ante un error del propio
# middleware (p.ej. store no disponible) se deja pasar la request, no se niega.
class Rack::Attack
  # Store en memoria por proceso. No hay Redis en este despliegue; con varios
  # pods cada uno cuenta por su lado, así que los límites efectivos se multiplican
  # por el nº de réplicas. Es una defensa de primera línea, no un límite global
  # exacto — suficiente para cortar un bombardeo desde una IP.
  Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new

  # Confianza en la IP del cliente: detrás del ingress, request.ip puede ser la
  # del proxy. Si en producción todas las requests aparecieran con la misma IP,
  # estos throttles se volverían un DoS propio — revisar que el ingress pase
  # X-Forwarded-For y que Rails lo use (config.action_dispatch.trusted_proxies).
  def self.ip(req) = req.ip.to_s

  # v3.3.171: el router de Rails acepta `/api/login`, `/api/login/`,
  # `/api/login.json` (y mayúsculas en el formato) como la MISMA ruta; comparar
  # con `==` dejaba las variantes sin throttle. Se normaliza con un regex.
  def self.ruta_auth?(req, nombre)
    req.path.match?(%r{\A/+api/+#{Regexp.escape(nombre)}/*(\.json)?\z}i)
  end

  # ── Endpoints de autenticación: estrictos ─────────────────────────────────
  # Login: 10 intentos por minuto por IP. Un humano no necesita más; un script
  # de fuerza bruta sí.
  throttle("auth/login/ip", limit: 10, period: 60) do |req|
    ip(req) if req.post? && ruta_auth?(req, "login")
  end

  # Registro y recuperación: más caros (crean cuentas, mandan correos). 5 cada
  # 5 minutos por IP.
  throttle("auth/register/ip", limit: 5, period: 300) do |req|
    ip(req) if req.post? && ruta_auth?(req, "register")
  end

  throttle("auth/reset/ip", limit: 5, period: 300) do |req|
    ip(req) if req.post? && ruta_auth?(req, "solicitar_reset")
  end

  # Consumo del token de reset y cambio de contraseña: el gate fino de
  # solicitar_reset no cubría estos dos, que quedaban solo bajo el techo general.
  throttle("auth/reset_consumo/ip", limit: 10, period: 300) do |req|
    ip(req) if req.post? && (ruta_auth?(req, "reset_password") || ruta_auth?(req, "cambiar_password"))
  end

  # /api/status es público y pega a ClickHouse: sin tope, un bucle sin token lo
  # usa como DoS amplificado. 30/min por IP es de sobra para un health-check
  # legítimo del front.
  throttle("status/ip", limit: 30, period: 60) do |req|
    ip(req) if req.path.match?(%r{\A/+api/+status/*(\.json)?\z}i)
  end

  # v3.3.182: login con Google. Cada intento hace un canje contra Google y una
  # consulta a la base; 20 cada 5 min por IP sobra para una persona.
  throttle("auth/google/ip", limit: 20, period: 300) do |req|
    ip(req) if req.path.start_with?("/auth/google")
  end

  # ── Resto de la API: techo general ────────────────────────────────────────
  # 120 req/min por IP sobre /api/. El uso normal del portal (un analista
  # cargando tableros) queda muy por debajo; un scraper o un ataque de
  # enumeración lo supera enseguida.
  throttle("api/ip", limit: 120, period: 60) do |req|
    ip(req) if req.path.start_with?("/api/") && req.path != "/api/status"
  end

  # ── Respuesta cuando se excede ────────────────────────────────────────────
  self.throttled_responder = lambda do |req|
    match = req.env["rack.attack.match_data"] || {}
    retry_after = (match[:period] || 60).to_i
    [
      429,
      { "Content-Type" => "application/json", "Retry-After" => retry_after.to_s },
      [{ ok: false, error: "Demasiadas solicitudes. Esperá #{retry_after} segundos e intentá de nuevo.",
         motivo: "rate_limited" }.to_json],
    ]
  end
end

# No romper el arranque del pod si algo del middleware falla (regla 1 de
# CLAUDE.md: una excepción en el boot = CrashLoopBackOff).
begin
  Rails.application.config.middleware.use Rack::Attack
rescue StandardError => e
  warn("[rack-attack] no se pudo insertar el middleware: #{e.class}: #{e.message}")
end
