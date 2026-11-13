# app/models/usuario_portal.rb
#
# Identidad de las personas que entran al portal de monitoreo.
#
# ── Por qué existe este modelo (incidente 2026-10-01) ────────────────────────
# Hasta v3.3.169 la identidad vivía SOLO en ClickHouse (picapmongoprod.dashboard_users),
# y eso fue la mitad del problema:
#
#   · ClickHouse es append-only y no tiene claves únicas. Cambiar una contraseña
#     era un INSERT de otra fila y "la verdad" salía de un `FINAL`. Por eso una
#     fila inyectada con rol='admin' se mezclaba con las legítimas sin que nada
#     la rechazara.
#   · La contraseña se guardaba como SHA-256 sin sal. Los 14 hashes que se
#     filtraron se rompen con una tabla arcoíris; no hay "cambiá la clave" que
#     arregle un algoritmo que no debió usarse nunca para esto.
#
# Ahora la identidad vive acá (Mongo, que ya estaba aprovisionado y sin uso) con
# bcrypt vía Devise, y ClickHouse queda como lo que siempre fue bien: la fuente
# del ESTADO OPERATIVO (rol vigente y activo/inactivo).
#
# ── Las dos validaciones del login ──────────────────────────────────────────
# Api::AuthController#login exige que las DOS fuentes estén de acuerdo:
#
#   1. Mongo   → la contraseña valida contra bcrypt Y la cuenta está aprobada.
#   2. ClickHouse → el usuario existe en dashboard_users y tiene activo = 1.
#
# No es un segundo factor (las dos son "algo que sabés"), es defensa en
# profundidad, y cubre exactamente el ataque del 1-oct: una fila fabricada por
# un UNION en la consulta de ClickHouse ya no alcanza para entrar, porque no
# tiene cómo producir un bcrypt válido del lado de Mongo.
class UsuarioPortal
  include Mongoid::Document
  include Mongoid::Timestamps

  store_in collection: "usuarios_portal"

  # No se usan :registerable ni :validatable a propósito. El registro entra por
  # Api::AuthController#register (el front es JS estático, no vistas de Rails) y
  # las validaciones de abajo son más estrictas que las de Devise.
  devise :database_authenticatable, :recoverable, :trackable, :lockable

  # ── Identidad ──────────────────────────────────────────────────────────────
  field :usuario, type: String          # handle de login, en minúsculas
  field :nombre,  type: String, default: ""
  field :email,   type: String, default: ""

  # Espejo del rol, por comodidad al listar. ⚠️ NO es la autoridad: el rol que
  # mandan los gates sale de ClickHouse (AuthService.rol_vigente). Si los dos
  # difieren, gana ClickHouse.
  #
  # EXCEPCIÓN — desarrollo con PORTAL_DEV_SKIP_CH=true: ahí no hay ClickHouse y
  # estos dos campos (rol + activo) SÍ son la autoridad del estado operativo,
  # para poder probar todo el flujo contra Mongo local sin tocar producción.
  field :rol, type: String, default: "pendiente"
  # Estado operativo cuando el backend es Mongo (solo dev). En producción el
  # activo real vive en dashboard_users (ClickHouse).
  field :activo, type: Boolean, default: true

  # ── Devise :database_authenticatable ───────────────────────────────────────
  field :encrypted_password, type: String, default: ""

  # ── Devise :recoverable ────────────────────────────────────────────────────
  # Reemplaza al reset casero por HMAC, que NO era de un solo uso: el mismo
  # enlace servía todas las veces que quisieras dentro de la hora. Este token se
  # guarda, se compara y se borra al usarlo.
  field :reset_password_token,   type: String
  field :reset_password_sent_at, type: Time

  # ── Devise :trackable ──────────────────────────────────────────────────────
  field :sign_in_count,      type: Integer, default: 0
  field :current_sign_in_at, type: Time
  field :last_sign_in_at,    type: Time
  field :current_sign_in_ip, type: String
  field :last_sign_in_ip,    type: String

  # ── Devise :lockable ───────────────────────────────────────────────────────
  # Antes no existía ningún límite: el 1-oct una sola IP probó contra /api/login
  # durante más de cuatro horas sin que nada la frenara.
  field :failed_attempts, type: Integer, default: 0
  field :unlock_token,    type: String
  field :locked_at,       type: Time

  # ── Aprobación por persona asignada ────────────────────────────────────────
  # Registrarse NO da acceso. Una cuenta nueva queda inerte hasta que alguien
  # con `es_aprobador` la habilita a mano. Antes, /api/register era público y
  # dejaba al instante un rol 'pendiente' que —por un gate mal puesto— ya podía
  # leer el buscador de datos personales.
  field :aprobado,     type: Boolean, default: false
  field :aprobado_por, type: String
  field :aprobado_en,  type: Time

  field :rechazado_por,   type: String
  field :rechazado_en,    type: Time
  field :motivo_rechazo,  type: String

  # Quién puede aprobar. Es un permiso aparte del rol: ser admin del portal no
  # alcanza para habilitar cuentas, tiene que estar asignado explícitamente.
  # Se otorga con `rake portal:aprobadores:asignar` o desde el panel por otro
  # aprobador — nunca se autoasigna.
  field :es_aprobador, type: Boolean, default: false

  # Contraseña temporal entregada por un aprobador: el portal obliga a cambiarla
  # en el primer login.
  field :debe_cambiar_password, type: Boolean, default: false

  # v3.3.171: una temporal entregada por un admin VENCE. Si la persona no la
  # cambió en este plazo, el login la rechaza (con el mensaje genérico) y hay
  # que pedir otra. Evita temporales vivas para siempre en un chat o un correo.
  VIGENCIA_PASSWORD_TEMPORAL = 72 * 3600
  field :password_temporal_hasta, type: Time

  # v3.3.171: versión de las sesiones. Viaja firmada dentro del token y
  # ApplicationController#authenticate_user! la compara en cada request: si no
  # coincide, el token está muerto. Se incrementa al cambiar la contraseña (por
  # la persona, por un admin o por enlace), al bloquear la cuenta por intentos y
  # al rechazarla — así un cambio de clave o un bloqueo cierra TODAS las
  # sesiones abiertas, en todos los pods (≤ caché de cuenta, 30 s).
  field :token_version, type: Integer, default: 0

  # v3.3.185: cuenta de Google vinculada por la propia persona (Perfil →
  # "Vincular cuenta de Google", con sesión abierta). `google_sub` es el id
  # estable de Google: no cambia aunque cambie el correo. El login con Google
  # busca primero por acá y después por `email`.
  field :google_sub,          type: String
  field :google_email,        type: String
  field :google_vinculado_en, type: Time

  # ── Índices ────────────────────────────────────────────────────────────────
  # `usuario` ÚNICO es justamente lo que ClickHouse no podía dar. Con esto, dos
  # filas para el mismo login dejan de ser representables.
  index({ usuario: 1 },              { unique: true })
  index({ email: 1 },                { sparse: true })
  index({ reset_password_token: 1 }, { unique: true, sparse: true })
  index({ google_sub: 1 },           { unique: true, sparse: true })
  index({ aprobado: 1, created_at: -1 })

  # ── Validaciones ───────────────────────────────────────────────────────────
  USUARIO_RE = /\A[a-z0-9._]{3,40}\z/
  NOMBRE_RE  = /\A[\p{L} .'-]{2,80}\z/
  EMAIL_RE   = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
  MIN_PASSWORD = 12

  validates :usuario, presence: true, format: { with: USUARIO_RE,
            message: "solo puede tener minúsculas, números, puntos y guiones bajos (3-40)" },
            uniqueness: { case_sensitive: false }
  validates :nombre, format: { with: NOMBRE_RE, message: "solo puede tener letras y espacios" }
  validates :email,  format: { with: EMAIL_RE, message: "no es válido" }, allow_blank: true
  validate  :password_suficientemente_larga

  before_validation :normalizar
  before_save :rotar_token_version, if: -> { persisted? && encrypted_password_changed? }

  # ── Consultas ──────────────────────────────────────────────────────────────
  scope :pendientes_de_aprobacion, -> { where(aprobado: false, rechazado_en: nil).order(created_at: :asc) }
  scope :aprobadores,              -> { where(es_aprobador: true) }

  def self.por_usuario(handle)
    find_by(usuario: handle.to_s.strip.downcase)
  rescue Mongoid::Errors::DocumentNotFound
    nil
  end

  # ── Estado ─────────────────────────────────────────────────────────────────
  def rechazado? = rechazado_en.present?

  # Devise llama a esto antes de dar por buena una sesión. Una cuenta sin
  # aprobar o bloqueada no autentica ni aunque la contraseña sea correcta.
  def active_for_authentication?
    super && aprobado? && !rechazado?
  end

  def inactive_message
    return :cuenta_rechazada if rechazado?
    return :pendiente_de_aprobacion unless aprobado?
    super
  end

  # Motivo legible para el front. Se mantiene DELIBERADAMENTE genérico de cara a
  # quien no está autenticado (ver AuthController#login): distinguir "no existe"
  # de "clave incorrecta" es lo que permite enumerar usuarios.
  def aprobar!(por:)
    update!(aprobado: true, aprobado_por: por, aprobado_en: Time.now,
            rechazado_por: nil, rechazado_en: nil, motivo_rechazo: nil)
  end

  def rechazar!(por:, motivo: nil)
    update!(aprobado: false, rechazado_por: por, rechazado_en: Time.now,
            motivo_rechazo: motivo.to_s[0, 300], token_version: token_version.to_i + 1)
  end

  # Devise :lockable — bloquear por intentos también invalida las sesiones
  # abiertas (si no, al vencer el bloqueo un token robado volvería a servir).
  def lock_access!(opts = {})
    self.token_version = token_version.to_i + 1
    super
  end

  # Contraseña temporal generada/entregada por un admin: obliga a cambiarla y
  # vence a las VIGENCIA_PASSWORD_TEMPORAL. No guarda: lo hace quien llama.
  def asignar_password_temporal(clave)
    self.password                = clave
    self.debe_cambiar_password   = true
    self.password_temporal_hasta = Time.now + VIGENCIA_PASSWORD_TEMPORAL
  end

  # Contraseña definitiva (elegida por la persona o a propósito por un admin).
  def asignar_password_definitiva(clave)
    self.password                = clave
    self.debe_cambiar_password   = false
    self.password_temporal_hasta = nil
  end

  # ¿La temporal ya venció? Las temporales emitidas antes de v3.3.171 no tienen
  # `password_temporal_hasta`; para esas se toma la última modificación del
  # documento como referencia (mejor que dejarlas vivas para siempre).
  def password_temporal_vencida?(ahora = Time.now)
    return false unless debe_cambiar_password?

    limite = password_temporal_hasta || (updated_at && updated_at + VIGENCIA_PASSWORD_TEMPORAL)
    limite.present? && limite < ahora
  end

  # ¿Esta cuenta puede tener una sesión abierta ahora mismo? (independiente del
  # estado operativo en ClickHouse, que se chequea aparte).
  def sesion_permitida?
    aprobado? && !rechazado? && !access_locked?
  end

  private

  def rotar_token_version
    self.token_version = token_version.to_i + 1
  end

  def normalizar
    self.usuario = usuario.to_s.strip.downcase
    self.email   = email.to_s.strip.downcase
    self.nombre  = nombre.to_s.strip
  end

  # Devise valida el largo solo con :validatable, que no usamos. 12 caracteres
  # en vez de los 6 de antes: con 6 y sin límite de intentos, una cuenta se
  # adivina en minutos.
  def password_suficientemente_larga
    return if password.blank? # no se está cambiando en este save
    return if password.length >= MIN_PASSWORD

    errors.add(:password, "debe tener al menos #{MIN_PASSWORD} caracteres")
  end
end
