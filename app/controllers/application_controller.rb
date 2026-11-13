class ApplicationController < ActionController::Base
  include Auditable

  protect_from_forgery with: :null_session
  skip_before_action :verify_authenticity_token, if: :api_request?

  # ⚠️ El ORDEN importa: Rails evalúa los handlers de rescue_from del ÚLTIMO al
  # PRIMERO, así que el genérico va declarado primero y el específico después.
  rescue_from StandardError do |e|
    Rails.logger.error("#{e.class}: #{e.message}")
    # v3.3.170: el mensaje crudo de ClickHouse ya no viaja al cliente. Devolvía
    # nombres de tablas, de columnas y fragmentos de SQL en cada error — un mapa
    # de la base servido a cualquiera que supiera romper una query, que es
    # exactamente lo que el atacante del 1-oct fue a buscar. El detalle queda en
    # el log del pod, que es donde se depura.
    render json: { ok: false, error: mensaje_de_error_publico(e) }, status: :internal_server_error
  end

  # Entrada que no cumple la forma esperada → 400 con el motivo, sin tocar la
  # base. Que sea un error propio permite distinguirlo de un fallo real.
  rescue_from QueriesService::ParametroInvalido do |e|
    audit!(tipo: "param_invalido", modulo: controller_name,
           accion: "parámetro rechazado en #{action_name}",
           detalles: { motivo: e.message, ip: request.remote_ip }) rescue nil
    render json: { ok: false, error: e.message }, status: :bad_request
  end

  def not_found
    render json: { ok: false, error: "Ruta no encontrada" }, status: :not_found
  end

  def authenticate_user!
    # v3.3.177: el token llega en la cookie HttpOnly (o, en pestañas abiertas
    # antes de este cambio, todavía en X-Token). Ver sesion_de_request.
    @current_session, via_cookie = sesion_de_request
    # v3.3.132: `motivo` distingue las causas de un 401 para el front.
    return sesion_denegada!("token") unless @current_session

    # v3.3.177: un request con cookie que cambia algo y no viene del propio
    # portal se corta acá (ver origen_confiable?). Con X-Token no hace falta:
    # otro sitio no puede leer el localStorage del portal para armar el header.
    if via_cookie && !request.get? && !request.head? && !origen_confiable?
      @current_session = nil
      render json: { ok: false, error: "Origen no permitido" }, status: :forbidden
      return false
    end

    usuario = @current_session[:usuario]

    # ── 1. Identidad en Mongo (v3.3.171) ────────────────────────────────────
    # La firma solo prueba que el token lo emitió este portal. Además, la cuenta
    # tiene que existir HOY, estar aprobada, no rechazada ni bloqueada, y su
    # token_version tiene que ser la del token: así un cambio de contraseña, un
    # bloqueo por intentos o un rechazo cierran todas las sesiones abiertas
    # (≤ 30 s de caché por pod), y un token forjado para un usuario que no existe
    # no sirve aunque la firma valide. Mongo caído → 503 (se niega, pero el front
    # no trata 503 como "sesión muerta", así que nadie pierde su sesión local).
    begin
      @estado_cuenta = AuthService.estado_cuenta(usuario)
    rescue => e
      Rails.logger.error("[auth] no se pudo leer la cuenta de '#{usuario}' en Mongo: #{e.class}: #{e.message}")
      return estado_no_verificable!
    end
    unless @estado_cuenta && @estado_cuenta[:vigente] &&
           @estado_cuenta[:token_version] == @current_session[:version]
      return sesion_denegada!("token")
    end

    # ── 2. Estado operativo (rol) en ClickHouse ─────────────────────────────
    # El rol del token NO se usa nunca para autorizar (ver AuthService.rol_vigente).
    # En desarrollo con PORTAL_DEV_SKIP_CH el estado operativo vive en Mongo.
    rol = if estado_desde_mongo?
            @estado_cuenta[:activo] ? @estado_cuenta[:rol] : :inactivo
          else
            AuthService.rol_vigente(usuario)
          end
    case rol
    when :inactivo  then return sesion_denegada!("desactivado", "Tu cuenta fue desactivada")
    when :sin_filas then return sesion_denegada!("token")
    when :error     then return estado_no_verificable!
    end
    return sesion_denegada!("token") if rol.to_s.empty?
    @current_session[:rol] = rol.to_s

    # ── 3. Contraseña temporal pendiente de cambio (v3.3.171) ───────────────
    # Antes solo lo forzaba el front (un modal): con el token en la mano, la API
    # entera respondía igual. Ahora, mientras debe_cambiar_password esté
    # prendido, solo se permite lo necesario para cambiarla.
    # v3.3.182: quien entró con Google no conoce la temporal (ni la necesita):
    # Google ya probó que es el dueño del correo corporativo.
    if @estado_cuenta[:debe_cambiar] && @current_session[:via] != "google" && !permitido_con_password_temporal?
      render json: { ok: false, motivo: "debe_cambiar_password",
                     error: "Tenés que cambiar tu contraseña temporal antes de continuar." },
             status: :forbidden
      return false
    end

    # Renovación deslizante: si el token ya tiene cierta edad se re-emite y
    # viaja de vuelta en la cookie; el front sigue trabajando sin
    # que lo saquen al login en media jornada. Solo se renueva un token que ya
    # validó (firma + cuenta + rol), y nunca más allá del tope absoluto
    # (AuthService::SESSION_MAX).
    #
    # v3.3.133: el token re-emitido se VERIFICA antes de entregarlo: el
    # 2026-08-10 un navegador recibió por este header un token que el portal
    # después rechazaba con 401, y adoptarlo dejó la sesión muerta. Si lo que
    # estamos por entregar no valida, no se entrega.
    #
    # v3.3.177: el renovado viaja SOLO en la cookie HttpOnly, ya no en el header
    # X-Token-Renovado, que cualquier script de la página podía leer. Un request
    # que llegó con el token en X-Token (pestaña abierta antes de este deploy)
    # recibe la cookie igual: así migra solo, sin volver a iniciar sesión.
    nuevo = AuthService.renovar(@current_session)
    if nuevo && AuthService.verificar_token(nuevo)
      poner_cookie_sesion(nuevo, @current_session[:login_ts])
    elsif !via_cookie
      poner_cookie_sesion(request.headers["X-Token"].to_s, @current_session[:login_ts])
    end
    if nuevo && !AuthService.verificar_token(nuevo)
      Rails.logger.error(
        "[auth] descarto un token renovado que NO valida — usuario=#{usuario} " \
        "huella_secreto=#{AuthService.secreto_huella} ts_servidor=#{Time.now.to_f}"
      )
    end
    true
  end

  # Acciones que se permiten con una contraseña temporal sin cambiar: las que
  # el front necesita para mostrar la pantalla de cambio y hacer el cambio.
  ACCIONES_CON_PASSWORD_TEMPORAL = {
    "api/auth" => %w[me cambiar_password logout],
  }.freeze

  private

  def permitido_con_password_temporal?
    Array(ACCIONES_CON_PASSWORD_TEMPORAL[controller_path]).include?(action_name)
  end

  # ── Sesión en cookie HttpOnly (v3.3.177, post-incidente 1-oct) ─────────────
  # Antes el token vivía en localStorage y viajaba en X-Token: cualquier script
  # que lograra correr en la página (XSS) lo leía y se lo llevaba, con una
  # sesión de admin utilizable desde otra máquina. En una cookie HttpOnly el
  # navegador la manda solo y JavaScript no la puede leer.
  #
  # `__Host-` obliga al navegador a exigir Secure, path=/ y SIN Domain: la
  # cookie no se comparte con ningún otro subdominio de picap.io. En desarrollo
  # (http) ese prefijo no se puede usar, de ahí el nombre plano.
  COOKIE_SESION = Rails.env.production? ? "__Host-picap_sesion" : "picap_sesion"
  # Lo que el front guarda en localStorage['picap_token'] en vez del token: le
  # sirve para saber que hay sesión (y lo sigue mandando en X-Token, que el
  # backend ignora si la cookie vale) sin que haya ningún secreto que robar.
  MARCA_TOKEN = "cookie"

  # [sesion, via_cookie]. La cookie manda; X-Token queda para las pestañas que
  # quedaron abiertas con el token viejo en localStorage, que migran a la
  # cookie en su primer request (ver authenticate_user!).
  def sesion_de_request
    de_cookie = AuthService.verificar_token(cookies[COOKIE_SESION].to_s)
    return [de_cookie, true] if de_cookie

    [AuthService.verificar_token(request.headers["X-Token"].to_s), false]
  end

  def poner_cookie_sesion(token, login_ts)
    cookies[COOKIE_SESION] = {
      value: token, httponly: true, secure: Rails.env.production?,
      same_site: :strict, path: "/", expires: Time.at(login_ts.to_f + AuthService::SESSION_MAX),
    }
    # Le avisa al front que la cookie quedó puesta y que puede borrar el token
    # real del localStorage (migración de pestañas viejas).
    response.headers["X-Sesion-Cookie"] = "1"
  end

  def borrar_cookie_sesion
    cookies.delete(COOKIE_SESION, path: "/", secure: Rails.env.production?, same_site: :strict)
  end

  # Defensa contra CSRF para requests autenticados por cookie. SameSite=Strict
  # ya impide que otro SITIO la mande, pero para el navegador cualquier
  # *.picap.io es el mismo sitio: un XSS en otro subdominio podría postear acá
  # con la cookie. Se exige que Origin (o Referer, si falta) sea el portal.
  def origen_confiable?
    origen = request.headers["Origin"].presence || request.referer.presence
    return false if origen.blank?

    host = URI.parse(origen).host.to_s.downcase
    host == request.host.to_s.downcase || host == URI.parse(EmailService::APP_URL).host.to_s.downcase
  rescue URI::InvalidURIError
    false
  end

  def sesion_denegada!(motivo, error = "Sesión expirada o inválida")
    @current_session = nil
    render json: { ok: false, error: error, motivo: motivo }, status: :unauthorized
    false
  end

  def estado_no_verificable!
    @current_session = nil
    render json: { ok: false, motivo: "estado_no_verificable",
                   error: "No pudimos verificar tu sesión en este momento. Intentá de nuevo en un minuto." },
           status: :service_unavailable
    false
  end

  public

  def current_usuario = @current_session&.dig(:usuario)
  def current_rol     = @current_session&.dig(:rol)

  def require_admin!
    return if current_rol == "admin"
    render json: { ok: false, error: "Acceso restringido" }, status: :forbidden
  end

  # v3.3.121: send_xlsx estaba duplicado idéntico en 5 controllers. Unificado acá
  # para que TODA descarga quede auditada por construcción — si vive en cada
  # controller, el próximo que agregue un export se olvida de auditar y nadie
  # se entera (que es exactamente cómo llegamos a "Exports: 0").
  def send_xlsx(xlsx)
    audit!(
      tipo: "export", modulo: controller_name,
      accion: "descargó #{xlsx[:filename]}",
      detalles: { filename: xlsx[:filename], accion: action_name, bytes: xlsx[:data].to_s.bytesize },
    )
    send_data xlsx[:data], type: xlsx[:mimetype], filename: xlsx[:filename], disposition: "attachment"
  end

  # ── Parámetros compartidos por ~28 módulos ────────────────────────────────
  # v3.3.170 (incidente 2026-10-01). Antes esto devolvía `params[:desde]` CRUDO
  # y terminaba, sin escapar, dentro de un literal de la query:
  #
  #   desde_param → QueriesService.format → toDateTime('%{fecha_desde} 00:00:00')
  #
  # Es la MISMA inyección que se usó contra el login, sobre otro parámetro y en
  # casi todo el portal. El parche del 1-oct solo cubrió auth/registro/admin.
  #
  # No se escapa: se VALIDA. Una fecha solo puede ser una fecha, y un país solo
  # puede ser uno de los que conoce PAIS_A_ISO. Lo que no cumple la forma es 400
  # y queda en la auditoría, en vez de convertirse en una consulta rara que
  # nadie mira.
  def desde_param
    return (Date.today - 30).strftime("%Y-%m-%d") if params[:desde].blank?
    QueriesService.fecha!(params[:desde], campo: "desde")
  end

  def hasta_param
    return Date.today.strftime("%Y-%m-%d") if params[:hasta].blank?
    QueriesService.fecha!(params[:hasta], campo: "hasta")
  end

  # El nombre del país tal cual lo manda el front. Cerrado a las claves de
  # PAIS_A_ISO porque varios módulos lo usan para armar texto de informes.
  def pais_param
    QueriesService.opcion!(params[:pais], PAISES_VALIDOS, campo: "pais")
  end

  def iso_pais    = QueriesService::PAIS_A_ISO[pais_param] || ""
  def moneda_param = QueriesService.opcion!(params[:moneda], QueriesService::MONEDAS, campo: "moneda")

  PAISES_VALIDOS = QueriesService::PAIS_A_ISO.keys.freeze
  def ch          = ClickhouseClient
  def limpiar(obj) = ClickhouseClient.limpiar(obj)

  private

  # Mensaje de error apto para el cliente. Los errores que el portal genera a
  # propósito (validaciones, reglas de negocio) se muestran tal cual; cualquier
  # otra cosa — sobre todo lo que venga de ClickHouse — se reemplaza por un
  # texto genérico + un id corto para cruzar con el log del pod.
  #
  # Incidente 2026-10-01: el atacante mapeó 12 bases, sus tablas y sus columnas
  # leyendo los mensajes de error que la propia app le devolvía.
  ERRORES_VISIBLES = [QueriesService::ParametroInvalido].freeze

  # Versión de clase: la usan también los jobs en hilo (Thread.new) que guardan
  # el error para que el front lo lea por polling — ahí no hay instancia de
  # controller y el mensaje crudo de ClickHouse se filtraba igual.
  def self.error_publico(e)
    return e.message if ERRORES_VISIBLES.any? { |k| e.is_a?(k) }

    ref = SecureRandom.hex(4)
    Rails.logger.error("[error #{ref}] #{e.class}: #{e.message}\n#{Array(e.backtrace).first(5).join("\n")}")
    registrar_error_en_auditoria(ref, e)
    "Ocurrió un error procesando la solicitud (ref #{ref}). " \
      "Si se repite, pasale este código a quien administra el portal."
  end

  # El detalle del error queda también en dashboard_audit_log (solo lo ve un
  # admin), con la ref como llave: así se cruza lo que reporta un usuario sin
  # depender de acceso al log del pod. Best-effort y en un hilo: nunca debe
  # demorar ni empeorar la respuesta (si ClickHouse es la causa, esto también
  # falla y se ignora).
  def self.registrar_error_en_auditoria(ref, e)
    detalle = "#{ref} #{e.class}: #{e.message}\n#{Array(e.backtrace).first(5).join("\n")}"[0, 4000]
    Thread.new do
      ClickhouseClient.insert_json("picapmongoprod.dashboard_audit_log", {
        id: SecureRandom.uuid, ts: Time.now.utc.strftime("%Y-%m-%d %H:%M:%S"),
        usuario: "", rol: "", tipo: "other", modulo: "error",
        accion: "error #{ref}", detalles: detalle, ip: "", user_agent: "",
      })
    rescue StandardError
      nil
    end
  end

  def mensaje_de_error_publico(e) = self.class.error_publico(e)

  # v3.3.171 (revisión post-incidente): reemplaza el patrón
  #   rescue => e
  #     render json: { ok: false, error: e.message }, status: :internal_server_error
  # que estaba en ~170 acciones y devolvía el error crudo de ClickHouse (tablas,
  # columnas, fragmentos de SQL) y además convertía un ParametroInvalido en 500.
  # Un ParametroInvalido se re-lanza para que lo atienda el rescue_from de
  # arriba (400 + auditoría); cualquier otra cosa sale con texto genérico + ref.
  def render_error_publico(e, status: :internal_server_error, **extra)
    raise e if e.is_a?(QueriesService::ParametroInvalido)

    render json: { ok: false, error: mensaje_de_error_publico(e) }.merge(extra), status: status
  end

  # Desarrollo sin ClickHouse: el estado operativo (rol + activo) se lee y
  # escribe en Mongo (UsuarioPortal) en vez de dashboard_users, para probar todo
  # el flujo en local sin tocar producción. Doble candado: solo en development y
  # con la variable prendida. En producción es SIEMPRE false.
  def estado_desde_mongo?
    Rails.env.development? && ENV["PORTAL_DEV_SKIP_CH"] == "true"
  end

  def api_request? = request.path.start_with?("/api/")
end
