# lib/middleware/api_sin_cache.rb
#
# v3.3.154 — Ninguna respuesta de /api/ se guarda en el navegador.
#
# Por qué existe este middleware, que parece de más:
#
# Las respuestas de la API salían con `Cache-Control: max-age=0, private,
# must-revalidate` + ETag (los pone Rails por defecto). Con eso el navegador SÍ
# guarda la respuesta y la revalida; si el ETag coincide el servidor contesta
# 304 y el navegador sirve la copia guardada CON SUS HEADERS VIEJOS.
#
# Eso es fatal acá porque `authenticate_user!` devuelve el token re-emitido en
# el header `X-Token-Renovado`: en un 304 el front recibe el X-Token-Renovado de
# OTRO día —el `Vary` no incluye X-Token, así que la entrada de caché se comparte
# entre sesiones—, lo adopta, pisa el token bueno con uno vencido y a partir de
# ahí todo responde 401. Visto desde adentro: "inicio sesión, a los cinco minutos
# me saca". Diagnosticado el 2026-08-11; el workaround era abrir DevTools con
# "Disable cache" tildado.
#
# Va insertado ANTES de Rack::ETag (config/application.rb), que en la pila es
# por FUERA de él y por DENTRO de Rack::ConditionalGet. El orden importa:
#
#   Rack::ConditionalGet  ← compara If-None-Match y convierte 200 en 304
#     ApiSinCache         ← acá: borra el ETag y marca no-store
#       Rack::ETag        ← calcula el ETag del cuerpo
#
# Cuando ConditionalGet mira la respuesta ya no hay ETag contra qué comparar, así
# que un 304 no se puede generar. Borrar el ETag (y no sólo mandar `no-store`) es
# lo que cura a los navegadores que YA tienen la entrada envenenada: la próxima
# revalidación les devuelve 200 con headers frescos en vez de 304.
class ApiSinCache
  SIN_CACHE = "no-store"

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    return [status, headers, body] unless api?(env)

    # Se borra TODO primero y se escribe al final. El orden importa y no es
    # cosmético: en Rack 3 los headers son un Rack::Headers, que es un Hash
    # INSENSIBLE a mayúsculas, así que borrar "Cache-Control" después de haber
    # escrito "cache-control" borra lo recién escrito. Pasó: la primera versión
    # de este middleware dejó las respuestas de /api/ SIN Cache-Control ninguno
    # (sin ETag, eso sí), y una respuesta 200 sin ETag ni Cache-Control es
    # heurísticamente cacheable — el navegador podía volver a servirla de la
    # caché, con sus headers viejos, que es justo lo que veníamos a evitar.
    #
    # Se borran las dos grafías de cada header porque en Rack 2 el Hash sí
    # distingue mayúsculas; en Rack 3 la segunda pasada no hace nada.
    %w[etag ETag last-modified Last-Modified cache-control Cache-Control]
      .each { |h| headers.delete(h) }
    headers["cache-control"] = SIN_CACHE

    [status, headers, body]
  end

  private

  def api?(env)
    env["PATH_INFO"].to_s.start_with?("/api/")
  end
end
