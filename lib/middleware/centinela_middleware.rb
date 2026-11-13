# lib/middleware/centinela_middleware.rb
#
# v3.3.180 — Alimenta a Seguridad::Centinela con cada request ya respondido y
# corta en la puerta a las IPs que el Centinela bloqueó.
#
# Va por FUERA de Rack::Attack (que se monta con `use`, al final de la pila)
# para ver también sus 429, y por fuera de ActionDispatch::Static para que una
# IP bloqueada no reciba ni siquiera los archivos estáticos.
#
# Nunca debe romper un request: cualquier error propio se loguea y la respuesta
# original sale igual.
class CentinelaMiddleware
  MAX_BODY = 64 * 1024   # bodies más grandes (fotos, PDFs) no se inspeccionan
  TIPOS_BODY = %r{\A(application/json|application/x-www-form-urlencoded|text/plain)}i

  def initialize(app)
    @app = app
  end

  def call(env)
    req = Rack::Request.new(env)
    ip  = req.ip.to_s

    if Seguridad::Centinela.bloqueada?(ip)
      return [403, { "content-type" => "application/json", "cache-control" => "no-store" },
              ['{"ok":false,"error":"Acceso bloqueado temporalmente.","motivo":"bloqueado"}']]
    end

    # El body se lee ANTES de pasarlo a la app (después ya no está), con el
    # mismo mecanismo que usa Rails (raw_post lee, deja el input rebobinado y
    # lo cachea en env["RAW_POST_DATA"]).
    body = leer_body(env)
    status, headers, cuerpo = @app.call(env)
    observar(env, req, ip, status, body)
    [status, headers, cuerpo]
  end

  private

  def leer_body(env)
    return "" unless %w[POST PUT PATCH DELETE].include?(env["REQUEST_METHOD"])
    return "" unless env["CONTENT_TYPE"].to_s.match?(TIPOS_BODY)
    return "" if env["CONTENT_LENGTH"].to_i > MAX_BODY

    ActionDispatch::Request.new(env).raw_post.to_s[0, MAX_BODY]
  rescue StandardError => e
    Rails.logger.warn("[Centinela] no se pudo leer el body: #{e.class}: #{e.message}")
    ""
  end

  def observar(env, req, ip, status, body)
    path = env["PATH_INFO"].to_s
    texto = [path, env["QUERY_STRING"].to_s, body].map { |s| decodificar(s) }.join("\n")
    sesion = sesion(req, env)
    trae_credencial = req.cookies.key?(ApplicationController::COOKIE_SESION) || env["HTTP_X_TOKEN"].to_s != ""
    Seguridad::Centinela.observar(
      ip: ip, metodo: env["REQUEST_METHOD"].to_s, path: path, status: status,
      texto: texto, autenticado: !sesion.nil?, trae_credencial: trae_credencial,
      usuario: sesion&.dig(:usuario).to_s,
      user_agent: env["HTTP_USER_AGENT"].to_s,
    )
  rescue StandardError => e
    Rails.logger.warn("[Centinela] no se pudo observar el request: #{e.class}: #{e.message}")
  end

  # Solo firma + vencimiento (HMAC, sin tocar la base): alcanza para separar a
  # un usuario del portal de un script anónimo.
  def sesion(req, env)
    AuthService.verificar_token(req.cookies[ApplicationController::COOKIE_SESION].to_s) ||
      AuthService.verificar_token(env["HTTP_X_TOKEN"].to_s)
  end

  # Dos pasadas: los atacantes suelen codificar dos veces (%2527 → %27 → ').
  def decodificar(s)
    2.times { s = URI.decode_www_form_component(s) rescue s }
    s
  end
end
