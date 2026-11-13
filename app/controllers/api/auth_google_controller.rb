# app/controllers/api/auth_google_controller.rb
#
# v3.3.182 — "Entrar con Google" (OpenID Connect, flujo de código).
#
#   GET /auth/google                    → redirige a Google con state + nonce
#   GET /auth/google_oauth2/callback    → valida, busca la cuenta y abre sesión
#   POST /api/auth/google/vincular      → (con sesión) vincular la cuenta de Google
#
# Se implementa directo con Net::HTTP en vez de omniauth: son dos llamadas, y
# agregar gemas exige regenerar el Gemfile.lock con bundler (que en el entorno
# donde se escribió esto no hay); un lock desalineado rompe el build de la
# imagen. Si algún día se migra a omniauth-google-oauth2, la ruta del callback
# ya es la que usa esa gema.
#
# ── Qué garantiza el callback ────────────────────────────────────────────────
#   1. `state` = el que guardamos en una cookie cifrada al salir (anti-CSRF del
#      login: nadie puede colarle a otra persona SU sesión de Google).
#   2. El código se canjea con NUESTRO client_secret, servidor a servidor, por
#      TLS contra oauth2.googleapis.com. Por eso no se verifica la firma del
#      id_token: OpenID Connect Core §3.1.3.7 (6) permite usar la validación TLS
#      del endpoint de token en lugar de la firma cuando el token llega por esa
#      vía directa. Sí se validan TODOS los claims: iss, aud, exp, nonce.
#   3. email_verified = true y el dominio del correo es uno de DOMINIOS.
#   4. Google NO crea cuentas: el correo tiene que ser de UN UsuarioPortal que
#      exista, esté aprobado, no rechazado ni bloqueado, y activo en ClickHouse
#      (misma validación de dos fuentes que el login con contraseña).
#
# La sesión resultante es la misma cookie HttpOnly del login normal, marcada
# `via: google` (ver AuthService.crear_token).
require "net/http"

module Api
  class AuthGoogleController < AuthController
    DOMINIOS   = %w[picap.app pibox.app picap.co picap.io softlab.com].freeze
    AUTH_URL   = "https://accounts.google.com/o/oauth2/v2/auth".freeze
    TOKEN_URL  = "https://oauth2.googleapis.com/token".freeze
    EMISORES   = %w[accounts.google.com https://accounts.google.com].freeze
    COOKIE_ESTADO = "picap_google_oauth".freeze
    VIGENCIA_ESTADO = 600 # 10 min para volver de Google

    def self.configurado?
      ENV["GOOGLE_CLIENT_ID"].present? && ENV["GOOGLE_CLIENT_SECRET"].present?
    end

    # GET /auth/google
    def iniciar
      return volver_con_error("no_configurado") unless self.class.configurado?

      redirect_to url_hacia_google, allow_other_host: true
    end

    # POST /api/auth/google/vincular  (JSON, con sesión abierta)
    #
    # v3.3.185: vincula la cuenta de Google a la cuenta del portal de quien
    # tiene la sesión. Es la ÚNICA forma segura de "vincular": la persona prueba
    # las dos cosas a la vez — que es dueña de esta cuenta del portal (sesión
    # completa: authenticate_user!, incluido el chequeo de Origin del POST) y de
    # la cuenta de Google (pasa por Google). Vincular por nombre o adivinando por
    # correo permitiría tomar la cuenta de otro.
    #
    # El usuario viaja dentro de la cookie de estado (cifrada, no se puede
    # forjar): la cookie de sesión es SameSite=Strict y NO llega en la vuelta
    # desde Google, que es una navegación entre sitios.
    def vincular
      return unless authenticate_user!
      unless self.class.configurado?
        return render json: { ok: false, error: "El inicio con Google no está disponible todavía." }, status: :service_unavailable
      end

      render json: { ok: true, url: url_hacia_google(modo: "vincular", usuario: current_usuario) }
    end

    # GET /auth/google_oauth2/callback
    def callback
      guardado = leer_estado
      cookies.delete(COOKIE_ESTADO, path: "/auth")
      return volver_con_error("cancelado") if params[:error].present?
      return volver_con_error("estado") unless guardado && params[:state].present? &&
                                              ActiveSupport::SecurityUtils.secure_compare(params[:state].to_s, guardado["s"].to_s)
      return volver_con_error("no_configurado") unless self.class.configurado?

      claims = canjear_codigo(params[:code].to_s)
      return volver_con_error("google") unless claims

      motivo = claims_invalidos(claims, guardado["n"].to_s)
      return volver_con_error(motivo, email: claims["email"]) if motivo

      email = claims["email"].to_s.strip.downcase
      return terminar_vinculo(guardado["u"].to_s, claims, email) if guardado["m"] == "vincular"

      cuenta = buscar_cuenta(claims["sub"].to_s, email)
      return volver_con_error("no_registrado", email: email) unless cuenta

      return volver_con_error("no_registrado", email: email, usuario: cuenta.usuario) unless cuenta.sesion_permitida?

      estado = estado_en_clickhouse(cuenta.usuario)
      return volver_con_error(estado[:motivo].to_s, email: email, usuario: cuenta.usuario) unless estado[:ok]

      rol = estado[:rol]
      cuenta.set(rol: rol) if cuenta.rol != rol
      cuenta.update_tracked_fields!(request) if cuenta.respond_to?(:update_tracked_fields!)
      token = AuthService.crear_token(cuenta.usuario, rol, version: cuenta.token_version, via: "google")
      AuthService.invalidar_cuenta_cache(cuenta.usuario)
      poner_cookie_sesion(token, Time.now.to_f)

      audit!(tipo: "login", modulo: "auth", accion: "login exitoso con Google",
             detalles: { via: "google", email: email, ip: request.remote_ip }, usuario: cuenta.usuario, rol: rol)
      redirect_to "/?google=ok"
    rescue => e
      Rails.logger.error("[AuthGoogle#callback] #{e.class}: #{e.message}")
      volver_con_error("google")
    end

    private

    # Guarda state + nonce (y, al vincular, el modo y el usuario) en la cookie
    # cifrada y arma la URL de Google. Lax y no Strict: la vuelta desde Google es
    # una navegación ENTRE sitios, y una cookie Strict no viajaría.
    def url_hacia_google(modo: "login", usuario: nil)
      state = SecureRandom.urlsafe_base64(32)
      nonce = SecureRandom.urlsafe_base64(32)
      datos = { s: state, n: nonce, t: Time.now.to_i, m: modo }
      datos[:u] = usuario if usuario
      cookies.encrypted[COOKIE_ESTADO] = {
        value: datos.to_json,
        httponly: true, secure: Rails.env.production?, same_site: :lax,
        path: "/auth", expires: Time.now + VIGENCIA_ESTADO,
      }
      query = URI.encode_www_form(
        client_id: ENV["GOOGLE_CLIENT_ID"], redirect_uri: redirect_uri,
        response_type: "code", scope: "openid email profile",
        state: state, nonce: nonce, prompt: "select_account",
      )
      "#{AUTH_URL}?#{query}"
    end

    # Primero por la cuenta de Google vinculada (id estable), después por correo.
    # En los dos casos tiene que haber UNA sola cuenta: si hay dos, no se elige.
    def buscar_cuenta(sub, email)
      if sub.present?
        por_sub = UsuarioPortal.where(google_sub: sub).limit(2).to_a
        return por_sub.first if por_sub.size == 1
        return nil if por_sub.size > 1
      end
      por_email = UsuarioPortal.where(email: email).limit(2).to_a
      por_email.size == 1 ? por_email.first : nil
    end

    def terminar_vinculo(usuario, claims, email)
      sub = claims["sub"].to_s
      cuenta = UsuarioPortal.por_usuario(usuario)
      return volver_con_error("vinculo_fallido", email: email, usuario: usuario) if sub.blank? || cuenta.nil?

      otra = UsuarioPortal.where(google_sub: sub).to_a.reject { |c| c.usuario == cuenta.usuario }
      return volver_con_error("ya_vinculada", email: email, usuario: usuario) if otra.any?

      cuenta.set(google_sub: sub, google_email: email, google_vinculado_en: Time.now)
      AuthService.invalidar_cuenta_cache(cuenta.usuario)
      audit!(tipo: "button", modulo: "auth", accion: "vinculó su cuenta de Google",
             detalles: { via: "google", google_email: email, ip: request.remote_ip },
             usuario: cuenta.usuario, rol: cuenta.rol.to_s)
      redirect_to "/?google=vinculado"
    end

    def redirect_uri
      "#{EmailService::APP_URL}/auth/google_oauth2/callback"
    end

    def leer_estado
      raw = cookies.encrypted[COOKIE_ESTADO]
      return nil if raw.blank?

      datos = JSON.parse(raw)
      return nil if Time.now.to_i - datos["t"].to_i > VIGENCIA_ESTADO

      datos
    rescue JSON::ParserError
      nil
    end

    # Canje del código por tokens. Devuelve los claims del id_token o nil.
    def canjear_codigo(code)
      return nil if code.blank?

      uri = URI(TOKEN_URL)
      req = Net::HTTP::Post.new(uri)
      req.set_form_data(
        code: code, client_id: ENV["GOOGLE_CLIENT_ID"], client_secret: ENV["GOOGLE_CLIENT_SECRET"],
        redirect_uri: redirect_uri, grant_type: "authorization_code",
      )
      resp = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
        http.request(req)
      end
      unless resp.is_a?(Net::HTTPSuccess)
        Rails.logger.error("[AuthGoogle] el canje del código respondió #{resp.code}")
        return nil
      end

      id_token = JSON.parse(resp.body)["id_token"].to_s
      payload = id_token.split(".")[1].to_s
      JSON.parse(Base64.urlsafe_decode64(payload + "=" * ((4 - payload.length % 4) % 4)))
    rescue => e
      Rails.logger.error("[AuthGoogle] no se pudo canjear el código: #{e.class}")
      nil
    end

    # nil si todo está bien; si no, el motivo para el front.
    def claims_invalidos(c, nonce)
      return "google" unless EMISORES.include?(c["iss"].to_s)
      return "google" unless c["aud"].to_s == ENV["GOOGLE_CLIENT_ID"].to_s
      return "google" unless c["exp"].to_i > Time.now.to_i
      return "estado" unless nonce.present? && ActiveSupport::SecurityUtils.secure_compare(c["nonce"].to_s, nonce)
      return "dominio" unless c["email_verified"] == true || c["email_verified"].to_s == "true"

      dominio = c["email"].to_s.downcase.split("@", 2)[1].to_s
      return "dominio" unless DOMINIOS.include?(dominio)

      nil
    end

    def volver_con_error(motivo, email: nil, usuario: nil)
      unless %w[cancelado no_configurado].include?(motivo)
        audit!(tipo: "login_failed", modulo: "auth", accion: "login con Google rechazado",
               detalles: { via: "google", motivo: motivo, email: email.to_s, ip: request.remote_ip },
               usuario: usuario.to_s, rol: "") rescue nil
      end
      redirect_to "/?google_error=#{CGI.escape(motivo)}"
    end
  end
end
