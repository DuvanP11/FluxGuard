require_relative "boot"

require "rails"
# Pick the frameworks you want:
require "active_model/railtie"
require "active_job/railtie"
require "action_controller/railtie"
require "action_mailer/railtie"
require "action_view/railtie"
require "action_cable/engine"
# require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

# v3.3.154: se carga a mano (y `middleware` queda fuera del autoload de lib/)
# porque se inserta en la pila durante el arranque, antes de que el autoloader
# esté disponible.
require_relative "../lib/middleware/api_sin_cache"
require_relative "../lib/middleware/cabeceras_seguridad"
require_relative "../lib/middleware/paginas_con_sesion"
require_relative "../lib/middleware/centinela_middleware"

module PicapMonitoreo
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 7.1

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w(assets tasks middleware templates))

    # v3.3.154: ninguna respuesta de /api/ se guarda ni se revalida en el
    # navegador. Va ANTES de Rack::ETag a propósito (ver el comentario largo en
    # lib/middleware/api_sin_cache.rb): así queda por dentro de
    # Rack::ConditionalGet y le saca el ETag antes de que pueda generar un 304
    # que sirva un `X-Token-Renovado` viejo y saque de sesión a la persona.
    # El `rescue` no es decorativo: si Rack::ETag no estuviera en la pila,
    # insert_before lanza MiddlewareStackError EN EL ARRANQUE y el pod no
    # levanta → probe caído → CrashLoopBackOff (regla 1 de CLAUDE.md). Sin el
    # middleware el portal funciona igual; las dos defensas del front
    # (dashboard_boot.js y _esRenovacionValida) siguen cubriendo el caso.
    begin
      config.middleware.insert_before Rack::ETag, ApiSinCache
    rescue StandardError => e
      warn("[ApiSinCache] no se pudo insertar el middleware: #{e.class}: #{e.message}")
    end

    # v3.3.175: CSP para las vistas Y para los HTML estáticos de public/ (ver
    # lib/middleware/cabeceras_seguridad.rb). `insert_before 0` lo deja al tope de
    # la pila, por fuera de ActionDispatch::Static, que es el único lugar donde
    # alcanza también a los archivos estáticos. `insert_before` con índice no
    # lanza aunque cambie la pila, pero se protege igual que ApiSinCache: sin la
    # CSP el portal funciona; con un pod que no arranca, no (regla 1).
    begin
      config.middleware.insert_before 0, CabecerasSeguridad
    rescue StandardError => e
      warn("[CabecerasSeguridad] no se pudo insertar el middleware: #{e.class}: #{e.message}")
    end

    # v3.3.179: las páginas sueltas de public/ piden sesión (ver
    # lib/middleware/paginas_con_sesion.rb). Va justo después de la CSP y antes
    # de ActionDispatch::Static, que es quien sirve esos archivos: así la
    # redirección también sale con las cabeceras de seguridad.
    begin
      config.middleware.insert_after CabecerasSeguridad, PaginasConSesion
    rescue StandardError => e
      warn("[PaginasConSesion] no se pudo insertar el middleware: #{e.class}: #{e.message}")
    end

    # v3.3.180: detección de ataques en vivo + bloqueo de IP (ver
    # app/services/seguridad/centinela.rb). Va justo después de la CSP: por
    # fuera de PaginasConSesion, ActionDispatch::Static y Rack::Attack, para ver
    # todos los requests (y los 429) y cortar a una IP bloqueada antes que nada.
    begin
      config.middleware.insert_after CabecerasSeguridad, CentinelaMiddleware
    rescue StandardError => e
      warn("[CentinelaMiddleware] no se pudo insertar el middleware: #{e.class}: #{e.message}")
    end

    # v3.3.156: las respuestas JSON de la API salen comprimidas (gzip) cuando
    # el navegador lo acepta. El Reporte OPS CV manda hasta 5.000 filas × ~50
    # campos (~10 MB de JSON con las claves repetidas en cada fila); con gzip
    # son ~1 MB. Solo JSON: los .xlsx ya son zip y volver a comprimirlos es
    # CPU tirada. Va con `use` (al final de la pila, pegado a la app) para que
    # ApiSinCache y Rack::ETag vean el cuerpo ya comprimido y sus headers
    # queden consistentes con lo que viaja. Nada que revisar del lado de nginx:
    # si el proxy ya comprimiera, respeta el Content-Encoding y no lo repite.
    config.middleware.use Rack::Deflater, include: %w[application/json]

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # Don't generate system test files.
    config.generators.system_tests = nil
  end
end
