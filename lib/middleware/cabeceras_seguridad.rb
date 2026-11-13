# lib/middleware/cabeceras_seguridad.rb
#
# v3.3.175 (post-incidente 1-oct) — Content-Security-Policy para TODO lo que
# sirve el portal: las vistas de Rails y también los HTML estáticos de public/
# (campaign_validator, campanas_activas, gamification, extractos-picash).
#
# Por qué un middleware y no `config.content_security_policy`: la CSP de Rails
# solo se aplica a respuestas que pasan por la app, y los archivos de public/
# los sirve ActionDispatch::Static antes de llegar ahí → quedaban sin cabecera.
# Insertado al tope de la pila (config/application.rb) cubre las dos cosas.
#
# Por qué DOS cabeceras:
#
# · `Content-Security-Policy` (se HACE CUMPLIR): solo directivas que no pueden
#   romper ningún módulo — sin plugins, sin <base> ajeno, sin formularios que
#   posteen afuera y sin que otra página meta el portal en un iframe.
#
# · `Content-Security-Policy-Report-Only` (solo AVISA en la consola): la política
#   completa con la lista de dominios permitidos. Lo importante es `connect-src
#   'self'`: un script inyectado no podría mandar el token a un servidor ajeno
#   con fetch/XHR. Va en modo aviso porque el front tiene ~650 onclick inline y
#   CDNs cargados a mano (pdf.js, Spline, three.js) que no se pueden probar sin
#   navegador; con un dominio olvidado, la política aplicada dejaría un módulo
#   en blanco. Cuando la consola de cada módulo quede sin avisos "[Report Only]",
#   se pasa ENFORZAR_COMPLETA a true y esa misma política pasa a cumplirse.
#
# `'unsafe-inline'` en script-src es inevitable mientras existan los onclick
# inline; por eso la defensa de fondo contra el robo del token es sacarlo del
# localStorage a una cookie HttpOnly (siguiente paso del plan de IT).
class CabecerasSeguridad
  # v3.3.178: activada el 2026-10-02 después de recorrer con la consola abierta
  # el inicio (Spline), MINTIC, Validador de campañas, Gamificación, Extractos
  # Picash y módulos con mapa sin ningún aviso "[Report Only]". Si un módulo
  # queda en blanco, la consola dirá qué fuente bloqueó: agregarla a COMPLETA
  # (o, de urgencia, volver esto a false, que deja la política solo avisando).
  ENFORZAR_COMPLETA = true

  BASICA = [
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'self'",
  ].freeze

  COMPLETA = (BASICA + [
    "default-src 'self'",
    # 'unsafe-eval' y 'wasm-unsafe-eval' son SOLO por el 3D del inicio (Spline,
    # <spline-viewer> desde unpkg): el visor arma código con `new Function` y el
    # motor (process.js) es WebAssembly. Visto en la consola el 2026-10-02 (153
    # avisos de eval + 1 de WASM, todos de spline-viewer.js/process.js); el JS
    # propio del portal no usa eval. Se decidió conservar el 3D a cambio de esto.
    # Si algún día se quita Spline, sacar estas dos fuentes.
    "script-src 'self' 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval' https://cdnjs.cloudflare.com https://unpkg.com",
    "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
    "font-src 'self' data: https://fonts.gstatic.com",
    # Las fotos de perfil y de pilotos vienen de varios buckets; restringir
    # imágenes por dominio rompería módulos sin cerrar un hueco real mientras
    # haya 'unsafe-inline'.
    "img-src 'self' data: blob: https:",
    "connect-src 'self' https://prod.spline.design https://unpkg.com https://cdnjs.cloudflare.com https://raw.githubusercontent.com",
    "worker-src 'self' blob: https://cdnjs.cloudflare.com",
    # Spline carga un video corto embebido como data: URI.
    "media-src 'self' data: blob:",
    "frame-src 'self' https://maps.google.com https://www.google.com",
  ]).freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)

    # Mismo cuidado que en ApiSinCache: en Rack 3 los headers son insensibles a
    # mayúsculas; se escribe en minúscula y no se borra nada después.
    if ENFORZAR_COMPLETA
      headers["content-security-policy"] = COMPLETA.join("; ")
    else
      headers["content-security-policy"] = BASICA.join("; ")
      headers["content-security-policy-report-only"] = COMPLETA.join("; ")
    end

    [status, headers, body]
  end
end
