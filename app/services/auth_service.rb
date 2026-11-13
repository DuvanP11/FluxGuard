# app/services/auth_service.rb
require "openssl"
require "base64"
require "json"
require "digest"
require "securerandom"

module AuthService
  # Ventana de INACTIVIDAD: si no se usa el token en este tiempo, se vence.
  # Mientras la persona esté trabajando el token se re-emite solo (ver renovar),
  # así que ya no la saca al login en medio de la jornada.
  #
  # v3.3.131: subió de 24h a 7 días. Con 24h, el caso "lunes por la mañana" era
  # un logout garantizado: la ventana del portal queda abierta el viernes, la
  # renovación deslizante solo re-emite el token MIENTRAS hay clics, y el primer
  # clic del lunes viaja con un token de ~60h → 401 → al login. Lo mismo con
  # cualquier festivo o vacaciones. Para un portal de operación interna, cortar
  # por inactividad a las 24h no compra seguridad real: el control que importa
  # es el tope absoluto de abajo, más que castigar un fin de semana.
  #
  # v3.3.176 (post-incidente 1-oct): bajó de 7 días a 12h. Después del robo de
  # datos, cambió la prioridad: un token robado o un portal abierto en un
  # computador ajeno no puede servir una semana entera. Con 12h, la jornada
  # completa sigue andando sin cortes (la renovación deslizante re-emite el token
  # mientras haya clics), pero al día siguiente se vuelve a iniciar sesión. El
  # costo es el que describe el párrafo de arriba (login cada mañana), y es a
  # propósito.
  SESSION_TTL   = 12 * 3600        # 12 horas sin usar el portal
  # Tope ABSOLUTO desde el login: por más que siga activa, al mes vuelve a
  # autenticarse. Es el que evita sesiones eternas.
  #
  # v3.3.131: subió de 7 a 30 días. Con el TTL de inactividad en 7 días, un tope
  # absoluto también de 7 días lo dejaba sin efecto (dominaba siempre el tope y
  # obligaba a re-loguear cada semana, que es el problema que veníamos a
  # resolver). 30 días mantiene la garantía de que ninguna sesión es eterna.
  SESSION_MAX   = 30 * 24 * 3600   # 30 días desde el login
  # Un token se re-emite recién cuando ya tiene esta edad: sin esto se firmaría
  # un token nuevo en cada request.
  RENOVAR_TRAS  = 30 * 60          # 30 minutos

  # ── Secreto para firmar los tokens de sesión ──────────────────────────────
  # DEBE ser ESTABLE entre reinicios, redeploys y réplicas. Si cambia, todos los
  # tokens ya emitidos dejan de validar (la firma HMAC no coincide → 401 → el
  # portal saca a TODOS de sesión aunque el token aún no haya expirado, y le pasa
  # igual a un admin porque la firma se valida ANTES de mirar el rol).
  #
  # Historia, porque este bug volvió dos veces:
  #   1. Se leía de ENV["TOKEN_SECRET"], que el chart de picap-infra regeneraba
  #      por deploy → cada deploy sacaba a todos de sesión.
  #   2. Se ancló a `Rails.application.secret_key_base`. Pero en producción esa
  #      cadena es ENV["SECRET_KEY_BASE"] → credentials.yml.enc (que necesita
  #      RAILS_MASTER_KEY, y master.key está en .gitignore, NO viaja en la
  #      imagen). Si ninguna de las dos está bien seteada en el chart,
  #      secret_key_base revienta, el `rescue` se lo traga y volvemos a caer al
  #      ENV volátil del punto 1 — en silencio, porque require_master_key está
  #      comentado en production.rb y el pod arranca igual.
  #
  # v3.3.131: dejamos de depender del entorno. El secreto vive en ClickHouse
  # (picapmongoprod.dashboard_config, clave 'token_secret'), que es el ÚNICO
  # estado compartido y persistente que ya tiene esta app: mismo valor para todos
  # los pods, sobrevive a cualquier redeploy y no hay que tocar el chart de infra
  # para que funcione. La tabla es append-only y se lee la fila más antigua, así
  # que ni un INSERT accidental rota el secreto (ver db/clickhouse/dashboard_config.sql).
  #
  # (Orden vigente desde v3.3.171: ver resolver_secreto. ClickHouse ya NO es la
  # fuente en producción.) Se memoiza por proceso.
  #
  # ⚠️ v3.3.170 (barrido post-incidente): acá había una constante
  # `SECRETO_FALLBACK = "<secreto quemado>"`, comiteada desde el commit inicial y
  # además copiada en .env.example (ese valor está quemado y en rotación). Una
  # llave de firma de
  # sesiones publicada en el repo = cualquiera que vio el código podía forjar un
  # token admin. Se eliminó: el último recurso ahora es un valor ALEATORIO por
  # proceso. Si se llega hasta ahí, la sesión no es estable entre pods/reinicios
  # (fuerza re-login y se ve en el log), pero nunca se firma con una llave que un
  # atacante ya conoce. Las fuentes reales (dashboard_config, secret_key_base)
  # siguen siendo las que mandan en producción.
  CONFIG_CLAVE_SECRETO = "token_secret"

  def self.secreto_aleatorio_proceso
    @secreto_aleatorio_proceso ||= SecureRandom.hex(32)
  end

  def self.token_secret
    return @token_secret if @token_secret

    valor, origen    = resolver_secreto
    @token_secret    = valor
    @secreto_origen  = origen
    Rails.logger.info(
      "[AuthService] secreto de sesión resuelto: origen=#{origen} huella=#{secreto_huella}"
    )
    @token_secret
  end

  # De dónde salió el secreto en ESTE pod ('clickhouse', 'secret_key_base',
  # 'env:TOKEN_SECRET' o 'constante'). Lo expone /api/status para diagnóstico.
  def self.secreto_origen
    token_secret
    @secreto_origen
  end

  # Huella corta del secreto, para poder comparar pods y deploys SIN exponer el
  # secreto: es un HMAC con etiqueta fija, truncado a 8 hex. No es reversible y
  # no sirve para firmar nada. Si dos pods devuelven huellas distintas, o si la
  # huella cambia después de un deploy, ahí está la causa de los logouts.
  def self.secreto_huella
    OpenSSL::HMAC.hexdigest("SHA256", "picap-monitoreo-huella-secreto", token_secret.to_s)[0, 8]
  end

  # ⚠️ v3.3.171 (revisión post-incidente): el orden se INVIRTIÓ. Leer la llave
  # de firma de `picapmongoprod.dashboard_config` significaba que cualquiera con
  # lectura SQL sobre ClickHouse —exactamente lo que consiguió el atacante del
  # 1-oct con la inyección— podía leerla y forjar un token de cualquier usuario.
  # Y como "la fila más antigua gana", una fila insertada con fecha vieja la
  # reemplazaba. Ahora:
  #   1. ENV["TOKEN_SECRET"]   → si existe y tiene ≥ 32 caracteres (Secret de k8s)
  #   2. secret_key_base       → SECRET_KEY_BASE del chart (estable entre deploys)
  #   3. dashboard_config      → SOLO fuera de producción (comodidad de dev)
  #   4. aleatorio por proceso → último recurso, nunca una llave conocida
  # En producción ya no se lee ni se crea nada en ClickHouse.
  MIN_LARGO_SECRETO = 32

  def self.resolver_secreto
    env = ENV["TOKEN_SECRET"].to_s
    if env.present?
      return [env, "env:TOKEN_SECRET"] if env.length >= MIN_LARGO_SECRETO

      Rails.logger.error("[AuthService] TOKEN_SECRET tiene menos de #{MIN_LARGO_SECRETO} caracteres: se ignora")
    end

    estable = begin
      defined?(Rails) ? Rails.application.secret_key_base : nil
    rescue StandardError
      nil
    end
    return [estable, "secret_key_base"] if estable.present?

    unless Rails.env.production?
      desde_bd = secreto_desde_config
      return [desde_bd, "clickhouse(dev)"] if desde_bd.present?
    end

    Rails.logger.error(
      "[AuthService] ⚠️ sin secreto estable (TOKEN_SECRET ni secret_key_base): uso uno " \
      "ALEATORIO por proceso. Las sesiones no serán estables entre pods/reinicios. " \
      "Revisá la config del chart."
    )
    [secreto_aleatorio_proceso, "aleatorio_proceso"]
  end
  private_class_method :resolver_secreto

  # Lee el secreto de dashboard_config y, si no existe, lo genera una vez.
  # Devuelve nil ante cualquier problema (tabla ausente, ClickHouse caído, sin
  # permisos) para que resolver_secreto siga con el fallback: un portal que
  # arranca con el secreto viejo es mucho mejor que un portal que no arranca.
  def self.secreto_desde_config
    existente = leer_config(CONFIG_CLAVE_SECRETO)
    return existente if existente.present?

    # Primer arranque con este cambio: creamos la tabla (el usuario del portal tiene CREATE)
    # y sembramos el secreto.
    ClickhouseClient.query(<<~SQL)
      CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_config
      (
          clave       String,
          valor       String,
          nota        String   DEFAULT '',
          actualizado DateTime DEFAULT now()
      )
      ENGINE = MergeTree
      ORDER BY (clave, actualizado)
    SQL

    ClickhouseClient.query(
      QueriesService.format(
        QueriesService::Q_CONFIG_INSERT,
        clave: CONFIG_CLAVE_SECRETO,
        valor: SecureRandom.hex(32),
        nota:  "generado por el portal en el arranque",
      )
    )

    # Se RE-LEE en vez de usar el valor que acabamos de generar: si otro pod
    # sembró el suyo en el mismo instante, la lectura "fila más antigua gana"
    # hace que todos terminen usando el mismo y nadie queda con firma huérfana.
    leer_config(CONFIG_CLAVE_SECRETO)
  rescue StandardError => e
    Rails.logger.warn("[AuthService] dashboard_config no disponible (#{e.class}: #{e.message}); uso el fallback")
    nil
  end
  private_class_method :secreto_desde_config

  def self.leer_config(clave)
    rows = ClickhouseClient.query(QueriesService.format(QueriesService::Q_CONFIG_GET, clave: clave))
    rows.empty? ? nil : rows.first["valor"].to_s
  end
  private_class_method :leer_config

  # ── Rol vigente desde la BD (con caché corto) ─────────────────────────────
  # v3.3.122: el token HMAC congela el rol del MOMENTO DEL LOGIN en el payload
  # ({u, r, ts}). Si un admin cambiaba el rol después (ej. pendiente → sac), el
  # usuario seguía viajando con el rol viejo hasta re-loguear (tope 24h): /api/me
  # ya devolvía el rol fresco de la BD (la UI mostraba los módulos nuevos), pero
  # los gates de cada controller leían current_rol del token → 403 "sin permisos"
  # en todo. El token ahora solo prueba IDENTIDAD; el rol se resuelve acá.
  #
  # Caché en memoria por proceso (TTL 60s) para no pegarle a ClickHouse en cada
  # request. Con varios pods, un cambio de rol tarda ≤60s en propagar a los pods
  # que no atendieron el cambio — aceptable (antes eran hasta 24h).
  #
  # ⚠️ v3.3.132 — ACÁ ESTABA LA CAUSA REAL DE "ingreso, tomo una opción y me saca".
  # La consulta traía `AND activo = 1` en el WHERE, así que "usuario desactivado" y
  # "la lectura no devolvió nada" daban lo mismo: 0 filas. Y 0 filas se traducía en
  # :inactivo → 401 → sesión cerrada. Cualquier lectura vacía —un merge de
  # ClickHouse sobre `dashboard_users FINAL`, un body truncado, un timeout que no
  # levanta excepción— sacaba del portal a alguien con token válido, y el 401
  # cubría TODOS los endpoints por igual mientras durara el caché. Peor: el
  # guardián del frontend confirma el 401 contra /api/me, que en esa ventana
  # también devuelve 401, así que la confirmación ratificaba el falso positivo.
  # Evidencia (2026-08-10): /api/login 200 → /api/me 200 → /api/audit/log 200 y,
  # ~60s después (justo al expirar este caché), 401 en todo.
  #
  # Ahora la consulta NO filtra por activo y se distinguen los tres casos:
  #   fila con activo=1 → String rol
  #   fila con activo=0 → :inactivo  (revocación real: la sesión se corta ya)
  #   sin filas / error → nil        (no sabemos: el caller cae al rol del token)
  #
  # (Histórico — reemplazado en v3.3.171, ver el bloque de abajo.)
  # La regla era: **solo una prueba POSITIVA de desactivación corta una sesión.**
  # La ausencia de prueba no es prueba. Si alguien BORRA un usuario en vez de
  # desactivarlo, su sesión sobrevive hasta que expire (SESSION_TTL) en vez de
  # cortarse al toque; ese es el precio, y es mucho más barato que sacar del
  # portal a todo el mundo cuando ClickHouse tose. Para revocar en el acto está
  # `activo = 0`, que es la vía soportada y sigue siendo instantánea.
  ROL_CACHE_TTL = 60
  # Un :inactivo se cachea menos que un rol normal: si alguna vez se colara un
  # falso positivo, que dure segundos y no un minuto.
  ROL_CACHE_TTL_INACTIVO = 10

  # ⚠️ v3.3.171 (revisión post-incidente) — se terminó el fail-open. Antes "0
  # filas" y "error de ClickHouse" devolvían nil y el caller seguía con el rol
  # FIRMADO EN EL TOKEN: un token viejo, o uno de un usuario borrado, seguía
  # entrando con el rol que tenía el día del login. Ahora el token solo prueba
  # identidad y nunca rol. Resultados posibles:
  #   String rol    → fila con activo=1
  #   :inactivo     → fila con activo=0                → 401
  #   :sin_filas    → 0 filas (tras 1 reintento)        → 401
  #   :error        → ClickHouse no respondió y no hay un rol confirmado hace
  #                   menos de ROL_STALE_MAX            → 503 (no se cierra la
  #                   sesión en el front, pero no se sirve nada)
  # Ante un error de ClickHouse se sigue sirviendo SOLO si (a) la cuenta ya pasó
  # el chequeo de Mongo en este mismo request y (b) hay un rol confirmado por
  # ClickHouse hace menos de ROL_STALE_MAX: se usa ese rol cacheado, nunca el
  # del token. Es el compromiso entre "ClickHouse tose y saca a todo el mundo"
  # (el bug de v3.3.132) y "un error abre la puerta".
  ROL_STALE_MAX = 10 * 60

  @rol_cache       = {}
  @rol_cache_mutex = Mutex.new

  def self.rol_vigente(usuario)
    clave = usuario.to_s
    return :sin_filas if clave.empty?
    ahora = Time.now.to_f
    previo = @rol_cache_mutex.synchronize { @rol_cache[clave] }
    return previo[:rol] if previo && previo[:expira] > ahora

    rows = consultar_rol(clave)
    # Una lectura vacía de `dashboard_users FINAL` pasó en el pasado sin que el
    # usuario estuviera borrado (ver arriba): se reintenta una vez antes de
    # cortar la sesión.
    rows = consultar_rol(clave) if rows.empty?

    if rows.empty?
      Rails.logger.warn("[AuthService.rol_vigente] 0 filas para '#{clave}': sesión denegada")
      @rol_cache_mutex.synchronize { @rol_cache.delete(clave) }
      return :sin_filas
    end

    rol = rows.first["activo"].to_i == 1 ? rows.first["rol"].to_s : :inactivo
    ttl = rol == :inactivo ? ROL_CACHE_TTL_INACTIVO : ROL_CACHE_TTL
    @rol_cache_mutex.synchronize do
      @rol_cache[clave] = { rol: rol, expira: ahora + ttl, confirmado: ahora }
    end
    rol
  rescue => e
    if previo && previo[:rol].is_a?(String) && (ahora - previo[:confirmado].to_f) < ROL_STALE_MAX
      Rails.logger.warn("[AuthService.rol_vigente] ClickHouse falló (#{e.class}); uso el rol confirmado " \
                        "hace #{(ahora - previo[:confirmado].to_f).round}s para '#{clave}'")
      return previo[:rol]
    end
    Rails.logger.error("[AuthService.rol_vigente] ClickHouse falló y no hay rol confirmado reciente " \
                       "para '#{clave}': #{e.class}: #{e.message}")
    :error
  end

  def self.consultar_rol(clave)
    ClickhouseClient.query(QueriesService.format_lit(QueriesService::Q_USER_ROL_VIGENTE, usuario: clave))
  end
  private_class_method :consultar_rol

  # Invalidación inmediata (mismo proceso) cuando el admin cambia/borra un rol,
  # o cambia la contraseña / aprobación de la cuenta.
  def self.invalidar_rol_cache(usuario)
    @rol_cache_mutex.synchronize { @rol_cache.delete(usuario.to_s) }
    invalidar_cuenta_cache(usuario)
  end

  # ── Estado de la cuenta en Mongo (identidad) con caché corto ──────────────
  # v3.3.171: authenticate_user! exige en CADA request que el UsuarioPortal del
  # token exista, esté aprobado, no rechazado ni bloqueado, y que su
  # token_version coincida con la del token. Sin esto un cambio de contraseña,
  # un bloqueo o un rechazo no cortaban las sesiones abiertas, y un token para
  # un usuario inexistente (forjado con una llave filtrada) seguía sirviendo.
  # Caché de 30 s por proceso para no pegarle a Mongo en cada request. Los
  # errores de Mongo NO se cachean y se propagan: el caller niega (503).
  CUENTA_CACHE_TTL = 30

  @cuenta_cache       = {}
  @cuenta_cache_mutex = Mutex.new

  # Devuelve nil si la cuenta no existe, o un Hash inmutable con lo necesario.
  def self.estado_cuenta(usuario)
    clave = usuario.to_s.strip.downcase
    return nil if clave.empty?
    ahora = Time.now.to_f
    hit = @cuenta_cache_mutex.synchronize { @cuenta_cache[clave] }
    return hit[:estado] if hit && hit[:expira] > ahora

    cuenta = UsuarioPortal.por_usuario(clave)
    estado = cuenta && {
      vigente:       cuenta.sesion_permitida?,
      token_version: cuenta.token_version.to_i,
      debe_cambiar:  cuenta.debe_cambiar_password?,
      rol:           cuenta.rol.to_s,
      activo:        cuenta.activo != false,
    }.freeze
    @cuenta_cache_mutex.synchronize { @cuenta_cache[clave] = { estado: estado, expira: ahora + CUENTA_CACHE_TTL } }
    estado
  end

  def self.invalidar_cuenta_cache(usuario)
    @cuenta_cache_mutex.synchronize { @cuenta_cache.delete(usuario.to_s.strip.downcase) }
  end

  # ── Crea un token HMAC-SHA256 ─────────────────────────────────────────────
  # login_ts: momento del login original. Se arrastra en las renovaciones para
  # poder aplicar el tope absoluto. En un login nuevo es = ahora.
  #
  # v3.3.171: `version` = UsuarioPortal#token_version al momento de emitirlo.
  # `r` (rol) se sigue incluyendo por compatibilidad con el front, pero el
  # backend YA NO lo usa para autorizar: el rol sale de ClickHouse en cada
  # request (AuthService.rol_vigente).
  #
  # v3.3.182: `via` = cómo se autenticó la persona ("password" | "google"). Viaja
  # firmado (`g: 1` solo para Google, así los tokens de contraseña no cambian) y
  # se arrastra en las renovaciones. Lo usa authenticate_user! para no exigir el
  # cambio de una contraseña temporal a quien entró con Google: esa persona no la
  # conoce (las cuentas migradas tienen una clave aleatoria) y quedaría trabada.
  def self.crear_token(usuario, rol, login_ts = nil, version:, via: nil)
    ahora       = Time.now.to_f
    datos       = { u: usuario, r: rol, ts: ahora, lts: (login_ts || ahora), v: version.to_i }
    datos[:g]   = 1 if via.to_s == "google"
    payload     = datos.to_json
    payload_b64 = Base64.urlsafe_encode64(payload, padding: false)
    sig         = OpenSSL::HMAC.hexdigest("SHA256", token_secret, payload_b64)
    "#{payload_b64}.#{sig}"
  end

  # ── Verifica firma y expiración — retorna {usuario:, rol:} o nil ──────────
  def self.verificar_token(token)
    return nil if token.blank?

    parts = token.split(".")
    return nil unless parts.size == 2

    payload_b64, sig = parts
    expected = OpenSSL::HMAC.hexdigest("SHA256", token_secret, payload_b64)
    return nil unless ActiveSupport::SecurityUtils.secure_compare(sig, expected)

    payload = JSON.parse(Base64.urlsafe_decode64(payload_b64))
    ahora   = Time.now.to_f
    ts      = payload["ts"].to_f
    # v3.3.171: un token sin versión (`v`) o sin `lts` es anterior a esta
    # versión y ya no se acepta (de todos modos la llave de firma cambió).
    return nil unless payload["v"].is_a?(Integer) && payload["lts"]
    login_ts = payload["lts"].to_f

    return nil if ts > ahora + 300                 # fechado en el futuro
    return nil if ahora - ts       > SESSION_TTL   # inactividad
    return nil if ahora - login_ts > SESSION_MAX   # tope absoluto

    { usuario: payload["u"].to_s, rol: payload["r"], ts: ts, login_ts: login_ts, version: payload["v"],
      via: payload["g"] == 1 ? "google" : "password" }
  rescue
    nil
  end

  # ── Renovación deslizante ─────────────────────────────────────────────────
  # Devuelve un token nuevo si conviene re-emitirlo, o nil si el actual sigue
  # fresco. Lo llama ApplicationController#authenticate_user! y el token viaja
  # de vuelta en el header X-Token-Renovado; el front lo guarda.
  #
  # Solo renueva sobre un token YA VERIFICADO: nunca revive una sesión vencida,
  # porque verificar_token devuelve nil antes de llegar acá.
  def self.renovar(sesion)
    return nil if sesion.nil?

    ahora = Time.now.to_f
    return nil if ahora - sesion[:ts].to_f < RENOVAR_TRAS          # todavía fresco
    return nil if ahora - sesion[:login_ts].to_f > SESSION_MAX     # tope absoluto

    crear_token(sesion[:usuario], sesion[:rol], sesion[:login_ts], version: sesion[:version], via: sesion[:via])
  end

  # ── Hash de contraseña ────────────────────────────────────────────────────
  # ⛔ ELIMINADO en v3.3.170. Era `Digest::SHA256.hexdigest(password)`: sin sal y
  # sobre un algoritmo diseñado para ser RÁPIDO, que es exactamente lo contrario
  # de lo que necesita una contraseña. Cuando el 1-oct se filtraron 14 hashes de
  # dashboard_users, romperlos no requirió fuerza bruta: SHA-256 sin sal se
  # resuelve con tablas arcoíris precalculadas.
  #
  # Las contraseñas viven ahora en Mongo (UsuarioPortal) con bcrypt vía Devise.
  # Si alguna vez hace falta verificar un hash legado, es para MIGRARLO y
  # descartarlo — no para autenticar con él.
  def self.hash_password(_password)
    raise NotImplementedError,
          "SHA-256 sin sal se retiró en v3.3.170 (incidente 2026-10-01). " \
          "Las contraseñas se validan con UsuarioPortal#valid_password? (bcrypt)."
  end

  # ── Contraseña temporal para el reset asistido por admin ──────────────────
  # Se le entrega al empleado por un canal aparte (Slack, teléfono) y el portal
  # lo obliga a cambiarla en el primer login. Ver AdminController#restablecer_password.
  #
  # Alfabeto sin caracteres ambiguos (0/O, 1/l/I) porque esto se dicta o se
  # copia a mano: un "0" leído como "O" es un ticket de soporte extra.
  # Formato XXXX-XXXX para que sea legible al dictarlo.
  ALFABETO_TEMP = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".freeze

  # v3.3.170: TRES bloques, no dos. Con dos eran 9 caracteres y el mínimo del
  # portal pasó a 12 (UsuarioPortal::MIN_PASSWORD), así que una temporal de dos
  # bloques ya no pasa la validación. 14 caracteres del alfabeto de abajo son
  # ~68 bits de entropía y se siguen pudiendo dictar por teléfono.
  def self.generar_password_temporal
    bloque = -> { 4.times.map { ALFABETO_TEMP[SecureRandom.random_number(ALFABETO_TEMP.length)] }.join }
    "#{bloque.call}-#{bloque.call}-#{bloque.call}"
  end

  # ── Crea token de reset (válido 1 hora) ───────────────────────────────────
  def self.crear_reset_token(usuario, email)
    payload     = { u: usuario, e: email, ts: Time.now.to_f, tipo: "reset" }.to_json
    payload_b64 = Base64.urlsafe_encode64(payload, padding: false)
    sig         = OpenSSL::HMAC.hexdigest("SHA256", token_secret, payload_b64)
    "#{payload_b64}.#{sig}"
  end

  # Retorna un hash con :ok. En éxito: { ok: true, usuario:, email: }.
  # En fallo distingue la causa para dar un mensaje claro al usuario:
  #   { ok: false, reason: :expired }  → firma válida pero pasó > 1 hora
  #   { ok: false, reason: :invalid }  → token ausente, mal formado o firma inválida
  def self.verificar_reset_token(token)
    return { ok: false, reason: :invalid } if token.blank?

    parts = token.split(".")
    return { ok: false, reason: :invalid } unless parts.size == 2

    payload_b64, sig = parts
    expected = OpenSSL::HMAC.hexdigest("SHA256", token_secret, payload_b64)
    return { ok: false, reason: :invalid } unless ActiveSupport::SecurityUtils.secure_compare(sig, expected)

    payload = JSON.parse(Base64.urlsafe_decode64(payload_b64))
    return { ok: false, reason: :invalid } unless payload["tipo"] == "reset"
    return { ok: false, reason: :expired } if Time.now.to_f - payload["ts"].to_f > 3600

    { ok: true, usuario: payload["u"], email: payload["e"] }
  rescue
    { ok: false, reason: :invalid }
  end
end
