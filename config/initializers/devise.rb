# config/initializers/devise.rb
#
# Devise se usa SOLO a nivel de modelo (UsuarioPortal): bcrypt, bloqueo por
# intentos y tokens de recuperación de un solo uso.
#
# ⚠️ NO se llama `devise_for` en routes.rb, a propósito:
#   · El frontend es JS estático que habla con /api/* y lleva la sesión en el
#     header X-Token; no hay vistas ni cookies de Devise que montar.
#   · `devise_for` agregaría rutas, y routes.rb tiene un catch-all final que
#     captura todo lo no declarado (ver la regla 2 de CLAUDE.md). Menos rutas
#     mágicas, menos formas de romper /up.
require "devise/orm/mongoid"

Devise.setup do |config|
  # ── Secreto de los tokens de recuperación ─────────────────────────────────
  # NO se usa `Rails.application.secret_key_base` directo. En producción esa
  # cadena sale de ENV["SECRET_KEY_BASE"] → credentials.yml.enc, que necesita
  # RAILS_MASTER_KEY, y master.key NO viaja en la imagen (está en .gitignore).
  # Si ninguna de las dos está bien seteada, leerla LANZA — y una excepción en un
  # initializer es un pod que no arranca → probe caído → CrashLoopBackOff →
  # ArgoCD Degraded. Es exactamente la regresión que documenta CLAUDE.md.
  #
  # Tampoco hay constante de respaldo en el código: un secreto hardcodeado en el
  # repo es justo lo que hay que erradicar de esta app (ver AuthService).
  #
  # Si no hay secreto configurado, se usa uno aleatorio por proceso y se avisa
  # fuerte. Consecuencia acotada: los enlaces de recuperación solo valen contra
  # el pod que los emitió y mueren en el próximo reinicio. Las sesiones NO
  # dependen de esto, así que nadie se queda afuera del portal.
  secreto = ENV["DEVISE_SECRET_KEY"].presence ||
            ENV["SECRET_KEY_BASE"].presence ||
            begin
              Rails.application.secret_key_base.presence
            rescue StandardError => e
              Rails.logger.warn("[devise] secret_key_base no disponible: #{e.class}: #{e.message}")
              nil
            end

  if secreto.blank?
    secreto = SecureRandom.hex(64)
    warn("[devise] ⚠️ sin DEVISE_SECRET_KEY ni SECRET_KEY_BASE: uso un secreto " \
         "POR PROCESO. Los enlaces de recuperación no sobrevivirán a un reinicio " \
         "ni funcionarán entre pods. Setealo en el chart de picap-infra.")
  end
  config.secret_key = secreto

  # De quién salen los correos de Devise. En la práctica el portal manda los
  # suyos por EmailService/Resend y no usa el mailer de Devise, pero Devise
  # exige que esto esté definido.
  config.mailer_sender = ENV.fetch("RESEND_FROM", "no-reply@pibox.app")

  # El ORM se selecciona con `require "devise/orm/mongoid"` al tope de este
  # archivo. Devise 4.9 no expone `config.orm=`.

  # El login es por `usuario`, no por email: hay cuentas sin email y el handle es
  # lo que la gente escribe. La búsqueda la hace AuthController a mano.
  config.authentication_keys = [:usuario]
  config.case_insensitive_keys = [:email, :usuario]
  config.strip_whitespace_keys = [:email, :usuario]

  # ── bcrypt ────────────────────────────────────────────────────────────────
  # 12 en producción (~250ms por verificación): suficiente para que romper un
  # hash filtrado deje de ser gratis, sin que el login se note lento. En test
  # baja a 4 para no eternizar la suite.
  config.stretches = Rails.env.test? ? 4 : 12

  # ── Bloqueo por intentos fallidos (:lockable) ─────────────────────────────
  # El 1-oct una sola IP pegó contra /api/login durante más de cuatro horas sin
  # que nada la frenara. Esto corta por CUENTA; rack-attack corta por IP.
  config.lock_strategy     = :failed_attempts
  config.unlock_strategy   = :time
  config.maximum_attempts  = 8
  config.unlock_in         = 30.minutes
  config.last_attempt_warning = true

  # ── Recuperación de contraseña (:recoverable) ─────────────────────────────
  # Una hora, igual que el reset casero que reemplaza — pero este token se
  # guarda en la base y se BORRA al usarse. El anterior era un HMAC sin estado:
  # el mismo enlace servía todas las veces que quisieras dentro de la hora.
  config.reset_password_within = 1.hour
  config.reset_password_keys   = [:usuario]

  # Comparación en tiempo constante de los tokens de recuperación.
  config.paranoid = true
end
