# lib/middleware/paginas_con_sesion.rb
#
# v3.3.179 (post-incidente 1-oct) — Las páginas sueltas de public/ piden sesión.
#
# campaign_validator, campanas_activas, gamification y extractos-picash son HTML
# estáticos que sirve ActionDispatch::Static: cualquiera que supiera la URL los
# abría sin login. Los datos no se filtraban (cada página los pide a /api/, que
# sí exige sesión), pero el HTML exponía la estructura de cada módulo, sus
# endpoints y, en el Validador, datos de ejemplo con nombres de pilotos.
#
# Desde v3.3.177 la sesión viaja en una cookie HttpOnly, que el navegador manda
# también al navegar a estas páginas (son del mismo sitio: SameSite=Strict la
# incluye). Eso es lo que permite chequearla ANTES de servir el archivo. Sin
# cookie válida → redirección al portal, que muestra el login.
#
# Solo se valida la firma y el vencimiento del token (AuthService.verificar_token),
# no el estado de la cuenta en Mongo/ClickHouse: eso lo vuelve a chequear cada
# request a /api/ que hace la página, así que una cuenta desactivada ve, a lo
# sumo, la página vacía. Mantenerlo liviano evita una consulta a la base por
# cada imagen de estas carpetas.
class PaginasConSesion
  PREFIJOS = %w[/campaign_validator /campanas_activas /gamification /extractos-picash /tarifa_ajustada].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless protegida?(env["PATH_INFO"].to_s)

    token = Rack::Request.new(env).cookies[ApplicationController::COOKIE_SESION].to_s
    return @app.call(env) if AuthService.verificar_token(token)

    [302, { "location" => "/", "cache-control" => "no-store", "content-type" => "text/html" }, [""]]
  end

  private

  # Coincidencia por segmento completo: "/gamification" y "/gamification/..."
  # sí, "/gamificationX" no. /api/gamification nunca entra porque empieza con /api.
  def protegida?(path)
    PREFIJOS.any? { |p| path == p || path.start_with?("#{p}/") }
  end
end
