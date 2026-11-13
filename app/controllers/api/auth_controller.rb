# app/controllers/api/auth_controller.rb
module Api
  class AuthController < ApplicationController

    # v3.0 (May 2026): tamaño máximo permitido para la foto de perfil base64.
    # 700_000 chars de base64 ≈ 525 KB raw. Suficiente para una foto 256x256
    # JPEG q=0.85 (típico ~40-100 KB). El frontend ya redimensiona, esto es
    # un límite defensivo.
    MAX_FOTO_B64_LEN = 700_000

    # ── POST /api/login ───────────────────────────────────────────────────────
    # DOS validaciones independientes, y las dos tienen que pasar:
    #
    #   1. Mongo (UsuarioPortal) → la contraseña valida contra bcrypt y la
    #      cuenta está aprobada por una persona asignada.
    #   2. ClickHouse (dashboard_users) → el usuario existe y tiene activo = 1,
    #      y de ahí sale el ROL con el que se firma el token.
    #
    # Por qué así (incidente 2026-10-01): antes la única validación era comparar
    # un SHA-256 sin sal contra una fila de ClickHouse. El atacante inyectó un
    # UNION en esa consulta y se fabricó la fila: eligió el `password_hash` (el
    # SHA-256 de una clave suya) y el `rol` ('admin'). Con bcrypt del lado de
    # Mongo eso deja de funcionar: una fila inventada en una consulta SQL no
    # tiene cómo producir un hash bcrypt que valide.
    def login
      usuario  = params[:usuario].to_s.strip.downcase
      password = params[:password].to_s
      if usuario.blank? || password.blank?
        return render json: { ok: false, error: "Usuario y contraseña requeridos" }, status: :bad_request
      end

      cuenta = UsuarioPortal.por_usuario(usuario)

      # Se gasta un bcrypt aunque el usuario no exista. Sin esto, "no existe"
      # responde en microsegundos y "clave incorrecta" en ~250ms: la diferencia
      # se mide desde afuera y permite enumerar quién tiene cuenta.
      unless cuenta
        Devise::Encryptor.compare(UsuarioPortal, hash_senuelo, password)
        return credenciales_invalidas(usuario, "usuario_inexistente")
      end

      # v3.3.171: una cuenta bloqueada responde EXACTAMENTE igual que una clave
      # incorrecta (mismo 401, mismo texto, mismo costo de bcrypt). El 423 con
      # "la cuenta está bloqueada" confirmaba que el usuario existe. El bloqueo
      # sigue vigente y queda en la auditoría con su motivo real.
      if cuenta.access_locked?
        Devise::Encryptor.compare(UsuarioPortal, hash_senuelo, password)
        return credenciales_invalidas(usuario, "locked", rol: cuenta.rol.to_s)
      end

      # valid_for_authentication? corre el bloque y, si falla, incrementa
      # failed_attempts y bloquea la cuenta al llegar a Devise.maximum_attempts.
      # Si sale bien, resetea el contador. Es el mecanismo de :lockable.
      unless cuenta.valid_for_authentication? { cuenta.valid_password?(password) }
        return credenciales_invalidas(usuario, "password_mismatch", rol: cuenta.rol.to_s)
      end

      # v3.3.171: la temporal que entregó un admin vence (UsuarioPortal::
      # VIGENCIA_PASSWORD_TEMPORAL). Vencida = mismo mensaje genérico; hay que
      # pedirle a un admin una nueva.
      if cuenta.password_temporal_vencida?
        return credenciales_invalidas(usuario, "password_temporal_vencida", rol: cuenta.rol.to_s)
      end

      # ── Puerta de aprobación ────────────────────────────────────────────────
      # Va DESPUÉS de validar la contraseña a propósito: si respondiera antes,
      # cualquiera podría averiguar qué cuentas existen probando handles.
      if cuenta.rechazado?
        audit!(tipo: "login_failed", modulo: "auth", accion: "cuenta rechazada",
               detalles: { motivo: "rechazada" }, usuario: usuario, rol: cuenta.rol.to_s)
        return render json: {
          ok: false, motivo: "rechazada",
          error: "Esta solicitud de acceso fue rechazada. Contactá a quien administra el portal.",
        }, status: :forbidden
      end

      unless cuenta.aprobado?
        audit!(tipo: "login_failed", modulo: "auth", accion: "cuenta sin aprobar",
               detalles: { motivo: "sin_aprobar" }, usuario: usuario, rol: cuenta.rol.to_s)
        return render json: {
          ok: false, motivo: "pendiente_aprobacion",
          error: "Tu cuenta todavía no fue aprobada. Quien aprueba accesos ya recibió la solicitud.",
        }, status: :forbidden
      end

      # ── Validación 2: estado operativo en ClickHouse ───────────────────────
      estado = estado_en_clickhouse(usuario)
      unless estado[:ok]
        audit!(tipo: "login_failed", modulo: "auth", accion: "sin estado válido en ClickHouse",
               detalles: { motivo: estado[:motivo] }, usuario: usuario, rol: cuenta.rol.to_s)
        return render json: {
          ok: false, motivo: estado[:motivo],
          error: estado[:error],
        }, status: :forbidden
      end

      rol = estado[:rol]
      # El espejo en Mongo se pone al día, pero la autoridad siguió siendo
      # ClickHouse: es lo que leen los gates de cada módulo.
      cuenta.set(rol: rol) if cuenta.rol != rol

      cuenta.update_tracked_fields!(request) if cuenta.respond_to?(:update_tracked_fields!)
      token = AuthService.crear_token(usuario, rol, version: cuenta.token_version)
      AuthService.invalidar_cuenta_cache(usuario)
      # v3.3.177: el token va SOLO en la cookie HttpOnly. El body lleva la marca
      # (MARCA_TOKEN) para que el front sepa que hay sesión sin tener el secreto.
      poner_cookie_sesion(token, Time.now.to_f)

      audit!(tipo: "login", modulo: "auth", accion: "login exitoso",
             detalles: { via: "devise+clickhouse", ip: request.remote_ip }, usuario: usuario, rol: rol)

      render json: {
        ok:      true,
        token:   MARCA_TOKEN,
        usuario: usuario,
        nombre:  cuenta.nombre.presence || estado[:nombre],
        email:   cuenta.email.presence  || estado[:email],
        rol:     rol,
        acceso:  acceso_para_rol(rol),
        foto:    leer_foto_perfil(usuario),
        debe_cambiar_password: cuenta.debe_cambiar_password?,
      }
    end

    # POST /api/logout
    def logout
      # Con HMAC stateless no hay nada que invalidar en el servidor.
      # El cliente borra su marca de localStorage y acá se borra la cookie.
      # authenticate_user! sin cortar: si el token ya venció igual respondemos ok,
      # pero si es válido dejamos registro de quién cerró sesión.
      @current_session, = sesion_de_request
      audit!(tipo: "logout", modulo: "auth", accion: "logout") if @current_session
      borrar_cookie_sesion
      render json: { ok: true }
    end

    # GET /api/me
    def me
      return unless authenticate_user!

      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: current_usuario))
      return render json: { ok: false, error: "Usuario no encontrado" }, status: :not_found if rows.empty?

      row = rows.first
      render json: {
        ok:      true,
        usuario: current_usuario,
        nombre:  row["nombre"],
        email:   row["email"],
        rol:     row["rol"],
        acceso:  acceso_para_rol(row["rol"]),
        foto:    leer_foto_perfil(current_usuario),
        # v3.3.171: el front lo usa para reabrir el cambio obligatorio si la
        # persona recarga la página con una temporal sin cambiar.
        # v3.3.182: con sesión de Google no se pide (ver AuthService.crear_token).
        debe_cambiar_password: !!@estado_cuenta&.dig(:debe_cambiar) && @current_session[:via] != "google",
      }
    rescue => e
      render_error_publico(e)
    end

    # POST /api/me/foto — sube/actualiza la foto de perfil del user actual.
    # Body: { foto: 'data:image/jpeg;base64,...' }
    # Resp: { ok: true, foto: '...' }
    def subir_foto
      return unless authenticate_user!
      foto = params[:foto].to_s
      if foto.empty?
        return render json: { ok: false, error: "Falta el parámetro 'foto'" }, status: :bad_request
      end
      unless foto.start_with?("data:image/")
        return render json: { ok: false, error: "La foto debe ser una data URL de imagen (data:image/...)" }, status: :bad_request
      end
      if foto.length > MAX_FOTO_B64_LEN
        return render json: { ok: false, error: "La foto excede el tamaño máximo permitido (~525KB). Reduce su tamaño antes de subir." }, status: :payload_too_large
      end
      # Escape para SQL (CH usa '' para escapar '), y removemos backslashes peligrosos
      foto_safe = QueriesService.lit(foto)
      ch.query(<<~SQL)
        ALTER TABLE picapmongoprod.dashboard_users
        UPDATE foto_perfil = '#{foto_safe}'
        WHERE usuario = '#{QueriesService.lit(current_usuario)}'
      SQL
      render json: { ok: true, foto: foto }
    rescue => e
      Rails.logger.error("[AuthController#subir_foto] #{e.class}: #{e.message}")
      # Si el error es por columna inexistente, dar hint claro
      msg = if e.message.to_s.include?("foto_perfil") || e.message.to_s.include?("Unknown identifier")
              "La columna 'foto_perfil' no existe aún en dashboard_users. Pide a Fernando ejecutar: ALTER TABLE picapmongoprod.dashboard_users ADD COLUMN foto_perfil String DEFAULT '';"
            else
              mensaje_de_error_publico(e)
            end
      render json: { ok: false, error: msg }, status: :internal_server_error
    end

    # DELETE /api/me/foto — borra la foto de perfil del user actual.
    def eliminar_foto
      return unless authenticate_user!
      ch.query(<<~SQL)
        ALTER TABLE picapmongoprod.dashboard_users
        UPDATE foto_perfil = ''
        WHERE usuario = '#{QueriesService.lit(current_usuario)}'
      SQL
      render json: { ok: true, foto: "" }
    rescue => e
      Rails.logger.error("[AuthController#eliminar_foto] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    # ── Helpers del login ─────────────────────────────────────────────────────

    # Respuesta ÚNICA para "no existe" y "clave incorrecta". Antes el login
    # distinguía los dos casos con mensajes distintos ("Usuario no encontrado" vs
    # "Contraseña incorrecta"), que es un enumerador de usuarios servido en
    # bandeja: probás handles y el portal te dice cuáles son reales.
    def credenciales_invalidas(usuario, motivo, rol: "")
      audit!(tipo: "login_failed", modulo: "auth", accion: "credenciales inválidas",
             detalles: { motivo: motivo, ip: request.remote_ip, agente: request.user_agent.to_s[0, 200] },
             usuario: usuario, rol: rol)
      render json: { ok: false, error: "Usuario o contraseña incorrectos", motivo: "credenciales" },
             status: :unauthorized
    end

    # Hash bcrypt descartable para gastar el mismo tiempo cuando el usuario no
    # existe. Se calcula una vez por proceso.
    def hash_senuelo
      @@hash_senuelo ||= Devise::Encryptor.digest(UsuarioPortal, SecureRandom.hex(16))
    end

    # Validación 2: el usuario tiene que existir en dashboard_users y estar
    # activo. De acá sale el ROL con el que se firma el token — Mongo solo
    # guarda un espejo informativo.
    #
    # Ojo con el fail-closed: acá, a diferencia de AuthService.rol_vigente (que
    # mantiene la sesión viva ante una lectura vacía, porque cortarla sacaba a
    # todo el mundo del portal), una lectura sin filas NIEGA el login. Son dos
    # situaciones distintas: no dejar entrar es un reintento; cerrar sesiones
    # abiertas es una caída. Ante la duda, en la puerta se es estricto.
    def estado_en_clickhouse(usuario)
      # ── Atajo SOLO para desarrollo local ──────────────────────────────────
      # Permite probar el portal en una máquina sin ClickHouse. Doble candado,
      # para que JAMÁS corra en producción:
      #   1. Rails.env.development?      → en prod (RAILS_ENV=production) es false.
      #   2. ENV["PORTAL_DEV_SKIP_CH"]   → hay que prenderla a mano.
      # Toma el rol del espejo en Mongo (UsuarioPortal). Si esto se colara en
      # producción no serviría igual, pero el candado 1 lo hace imposible.
      if estado_desde_mongo?
        cuenta = UsuarioPortal.por_usuario(usuario)
        Rails.logger.warn("[auth] ⚠️ DEV: estado operativo desde Mongo (PORTAL_DEV_SKIP_CH) para #{usuario}")
        return { ok: false, motivo: "desactivado", error: "Tu cuenta fue desactivada." } if cuenta && !cuenta.activo?
        return { ok: true, rol: cuenta&.rol.to_s, nombre: cuenta&.nombre.to_s, email: cuenta&.email.to_s }
      end

      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: usuario))
      if rows.empty?
        return { ok: false, motivo: "sin_estado",
                 error: "Tu cuenta no tiene estado operativo asignado. Contactá a quien administra el portal." }
      end

      row = rows.first
      if row["activo"].to_i != 1
        return { ok: false, motivo: "desactivado", error: "Tu cuenta fue desactivada." }
      end

      { ok: true, rol: row["rol"].to_s, nombre: row["nombre"].to_s, email: row["email"].to_s }
    rescue => e
      Rails.logger.error("[AuthController#estado_en_clickhouse] #{e.class}: #{e.message}")
      { ok: false, motivo: "estado_no_verificable",
        error: "No pudimos verificar el estado de tu cuenta en este momento. Intentá de nuevo en un minuto." }
    end

    # Lee debe_cambiar_password con rescue. Mismo criterio que leer_foto_perfil:
    # si la columna no existe todavía devuelve false y el login sigue normal
    # (el reset asistido funciona igual, solo que sin forzar el cambio).
    def leer_debe_cambiar_password(usuario)
      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_DEBE_CAMBIAR, usuario: usuario))
      rows.first&.dig("debe_cambiar_password").to_i == 1
    rescue => e
      Rails.logger.warn("[AuthController#leer_debe_cambiar_password] #{e.class}: #{e.message}")
      false
    end

    # Lee foto_perfil con rescue. Si la columna no existe aún (deploy nuevo
    # sin ALTER TABLE corrido), devuelve '' en vez de romper /me y /login.
    def leer_foto_perfil(usuario)
      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_FOTO, usuario: usuario))
      (rows.first || {})["foto_perfil"].to_s
    rescue => e
      Rails.logger.warn("[AuthController#leer_foto_perfil] foto_perfil no disponible: #{e.message}")
      ""
    end

    public

    # ── POST /api/register ────────────────────────────────────────────────────
    # Registrarse NO da acceso a nada. Crea una solicitud inerte y avisa a quien
    # tiene asignada la aprobación; hasta que esa persona la habilite, la cuenta
    # no autentica (UsuarioPortal#active_for_authentication?) y no existe en
    # ClickHouse, así que tampoco pasaría la validación 2.
    #
    # Historia (incidente 2026-10-01): este endpoint era público y creaba al
    # instante un usuario con rol 'pendiente'. Dos agujeros a la vez:
    #   · el nombre entraba crudo al INSERT → se coló una fila con rol admin;
    #   · 'pendiente' estaba habilitado en el buscador de datos personales, así
    #     que registrarse ya daba acceso a PII sin que nadie aprobara nada.
    # Sigue siendo público (la gente tiene que poder pedir acceso), pero ahora
    # pedir acceso y tener acceso son dos cosas distintas.
    # v3.3.170: el registro público está DESHABILITADO por defecto. Tras el
    # incidente 2026-10-01 (la inyección entró por acá) se decidió que las
    # cuentas se crean solo desde el módulo interno (Api::Admin#crear_usuario).
    # Para reabrirlo algún día, setear REGISTRO_PUBLICO_HABILITADO=true — pero
    # entonces vuelve a aplicar el flujo de aprobación por persona asignada.
    REGISTRO_PUBLICO_HABILITADO = ENV["REGISTRO_PUBLICO_HABILITADO"] == "true"

    def register
      unless REGISTRO_PUBLICO_HABILITADO
        return render json: {
          ok: false, motivo: "registro_deshabilitado",
          error: "El registro en línea está deshabilitado. Pedí tu cuenta a quien administra el portal.",
        }, status: :forbidden
      end

      usuario  = params[:usuario].to_s.strip.downcase
      password = params[:password].to_s
      nombre   = params[:nombre].to_s.strip
      email    = params[:email].to_s.strip.downcase

      cuenta = UsuarioPortal.new(
        usuario: usuario, nombre: nombre, email: email,
        password: password,
        rol: "pendiente", aprobado: false,
      )

      unless cuenta.valid?
        return render json: { ok: false, error: cuenta.errors.full_messages.first }, status: :unprocessable_entity
      end

      # La unicidad de `usuario` la garantiza el índice único de Mongo, no este
      # chequeo: entre el valid? y el save hay una ventana, y el índice es lo
      # único que la cierra de verdad.
      begin
        cuenta.save!
      rescue Mongo::Error::OperationFailure => e
        raise unless e.message.include?("E11000") # duplicate key
        return render json: { ok: false, error: "Ese usuario ya está en uso. Probá otro." },
                      status: :conflict
      end

      audit!(tipo: "button", modulo: "auth", accion: "solicitud de acceso de #{usuario}",
             detalles: { usuario: usuario, nombre: nombre, email: email, ip: request.remote_ip },
             usuario: usuario, rol: "pendiente")

      notificar_nuevo_registro(
        usuario: usuario, nombre: nombre, email: email, rol: "pendiente",
        registrado_por: "(solicitud pública desde el portal)",
      )

      render json: {
        ok: true,
        mensaje: "Solicitud enviada. Quien aprueba accesos tiene que habilitar tu cuenta " \
                 "antes de que puedas entrar; te avisamos por correo cuando pase.",
      }
    end

    # Avisa a los aprobadores de accesos (UsuarioPortal.aprobadores)
    # cuando se crea un usuario nuevo. En Thread.new para no bloquear.
    def notificar_nuevo_registro(usuario:, nombre:, email:, rol:, registrado_por:)
      # v3.3.170: la lista ya no está hardcodeada. Avisa a las personas que de
      # verdad pueden aprobar (UsuarioPortal#es_aprobador), que es el mismo
      # conjunto que el endpoint de aprobación autoriza. Si alguna vez quedan
      # las dos listas desalineadas, se avisa a gente que no puede hacer nada.
      destinatarios = UsuarioPortal.aprobadores.map(&:email).compact_blank.uniq
      if destinatarios.empty?
        Rails.logger.error("[auth] ⚠️ no hay NINGÚN aprobador con email: la solicitud de " \
                           "#{usuario} no le llega a nadie. Asigná uno con rake portal:aprobadores:asignar")
        return
      end
      Thread.new do
        begin
          subject = "🆕 Nuevo usuario en Picap Monitoreo: #{nombre} (#{rol})"
          html    = construir_html_nuevo_registro(usuario, nombre, email, rol, registrado_por)
          ResendMailerService.send_email(to: destinatarios, subject: subject, html: html)
        rescue => e
          Rails.logger.warn("[AuthController#notificar_nuevo_registro] #{e.class}: #{e.message}")
        end
      end
    end

    def construir_html_nuevo_registro(usuario, nombre, email, rol, registrado_por)
      portal_url = "https://monitoring.picap.io"
      rol_pill = %Q(<span style="background:#7c3aed;color:#fff;padding:3px 10px;border-radius:12px;font-size:11px;font-weight:700">#{ERB::Util.h(rol.upcase)}</span>)
      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#F5F3FF;color:#1F2937;">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#F5F3FF;padding:20px 0">
            <tr><td align="center">
              <table cellpadding="0" cellspacing="0" border="0" width="620" style="background:#fff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
                <tr><td style="background:linear-gradient(90deg,#0e7490,#0369a1);padding:24px 28px;color:#fff">
                  <div style="font-size:20px;font-weight:700">🆕 Nuevo usuario registrado</div>
                  <div style="font-size:12px;opacity:0.92;margin-top:4px">Notificación de verificación · Picap Monitoreo</div>
                </td></tr>
                <tr><td style="padding:28px">
                  <p style="margin:0 0 16px;font-size:14px">Hola equipo,</p>
                  <p style="margin:0 0 16px;font-size:14px;line-height:1.5">Se acaba de registrar un nuevo usuario en el portal de monitoreo. Por favor, verifiquen que el rol asignado es el correcto:</p>
                  <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#F5F3FF;border-left:4px solid #0e7490;padding:16px;border-radius:4px;margin:12px 0">
                    <tr><td style="font-size:13px;color:#374151">
                      <div style="margin-bottom:6px"><strong>👤 Nombre:</strong> #{ERB::Util.h(nombre)}</div>
                      <div style="margin-bottom:6px"><strong>🔑 Usuario:</strong> <code style="background:#fff;padding:2px 6px;border-radius:3px">#{ERB::Util.h(usuario)}</code></div>
                      <div style="margin-bottom:6px"><strong>📧 Email:</strong> #{ERB::Util.h(email.to_s.empty? ? '(sin email)' : email)}</div>
                      <div style="margin-bottom:6px"><strong>🎭 Rol:</strong> #{rol_pill}</div>
                      <div style="margin-bottom:0"><strong>✍️ Registrado por:</strong> #{ERB::Util.h(registrado_por)}</div>
                      <div style="margin-top:6px;font-size:11px;color:#6B7280">📅 #{Time.now.strftime('%d/%m/%Y %H:%M')}</div>
                    </td></tr>
                  </table>
                  <a href="#{portal_url}" style="display:inline-block;background:#0e7490;color:#fff;padding:10px 22px;border-radius:6px;text-decoration:none;font-weight:600;margin-top:14px">⚙️ Ir al Panel Admin</a>
                  <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">Si el rol asignado no es correcto, podés cambiarlo desde el Panel de Administración → Usuarios.</p>
                </td></tr>
                <tr><td style="background:#F9FAFB;padding:12px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                  Notificación automática · <strong style="color:#0e7490">Picap Monitoreo</strong>
                </td></tr>
              </table>
            </td></tr>
          </table>
        </body></html>
      HTML
    end

    # ── POST /api/cambiar_password ────────────────────────────────────────────
    # Contra Mongo/bcrypt. Antes hacía un INSERT de otra fila en ClickHouse —
    # que al ser append-only dejaba la contraseña VIEJA en la tabla para siempre,
    # así que un volcado de dashboard_users exponía también el historial.
    def cambiar_password
      return unless authenticate_user!

      cuenta = UsuarioPortal.por_usuario(current_usuario)
      return render json: { ok: false, error: "Usuario no encontrado" }, status: :not_found unless cuenta

      unless cuenta.valid_password?(params[:password_actual].to_s)
        audit!(tipo: "button", modulo: "auth", accion: "cambio de contraseña rechazado",
               detalles: { motivo: "password_actual_incorrecta" })
        return render json: { ok: false, error: "La contraseña actual es incorrecta" }, status: :unauthorized
      end

      nueva = params[:password_nueva].to_s
      if cuenta.valid_password?(nueva)
        return render json: { ok: false, error: "La contraseña nueva no puede ser igual a la actual" },
                      status: :unprocessable_entity
      end

      cuenta.asignar_password_definitiva(nueva)
      unless cuenta.save
        return render json: { ok: false, error: cuenta.errors.full_messages.first },
                      status: :unprocessable_entity
      end
      AuthService.invalidar_cuenta_cache(current_usuario)

      # v3.3.171: guardar la contraseña sube token_version, lo que mata TODAS
      # las sesiones de la cuenta (incluida esta). Se emite un token nuevo para
      # esta sesión. v3.3.177: viaja solo en la cookie; el body lleva la marca.
      nuevo = AuthService.crear_token(current_usuario, current_rol, @current_session[:login_ts],
                                      version: cuenta.token_version, via: @current_session[:via])
      poner_cookie_sesion(nuevo, @current_session[:login_ts])

      audit!(tipo: "button", modulo: "auth", accion: "cambió su contraseña")
      render json: { ok: true, mensaje: "Contraseña actualizada correctamente", token: MARCA_TOKEN }
    end

    # ── POST /api/solicitar_reset ─────────────────────────────────────────────
    # Token de Devise: aleatorio, guardado hasheado y de UN SOLO USO. El anterior
    # era un HMAC sin estado — el mismo enlace valía todas las veces que
    # quisieras durante una hora, y si alguien lo veía en el correo reenviado o
    # en un log de proxy, lo podía reutilizar.
    def solicitar_reset
      usuario = params[:usuario].to_s.strip.downcase
      return render json: { ok: false, error: "Ingresá tu usuario" }, status: :bad_request if usuario.blank?

      generico = { ok: true, mensaje: "Si el usuario existe y tiene correo registrado, va a recibir un enlace en los próximos minutos." }

      cuenta = UsuarioPortal.por_usuario(usuario)
      # Respuesta idéntica exista o no, y exista o no el email: este endpoint es
      # público y cualquier diferencia sirve para enumerar cuentas.
      return render json: generico if cuenta.nil? || cuenta.email.blank? || !cuenta.aprobado?

      token = cuenta.send(:set_reset_password_token)
      reset_url = "#{EmailService::APP_URL}?reset_token=#{token}"
      cuerpo    = EmailService.cuerpo_reset_password(nombre: cuenta.nombre, usuario: usuario, reset_url: reset_url)

      ok, err = EmailService.enviar(destinatario: cuenta.email,
                                    asunto: "Restablecé tu contraseña — Picap Monitoreo",
                                    cuerpo_html: cuerpo)
      email_enmascarado = enmascarar_email(cuenta.email)
      if ok
        Rails.logger.info("[ResetPassword] correo enviado · usuario=#{usuario} · destinatario=#{email_enmascarado}")
      else
        # El fallo NO se le cuenta a quien pide el reset: decir "no pudimos
        # enviarlo" confirma que la cuenta existe. Queda en el log y en la
        # auditoría, que es donde lo tiene que ver quien administra.
        Rails.logger.error("[ResetPassword] FALLÓ el envío · usuario=#{usuario} · " \
                           "destinatario=#{email_enmascarado} · error=#{err}")
      end

      audit!(tipo: "button", modulo: "auth", accion: "solicitó restablecer contraseña",
             detalles: { enviado: !!ok, ip: request.remote_ip }, usuario: usuario, rol: cuenta.rol.to_s)

      render json: generico
    end

    # ── POST /api/reset_password ──────────────────────────────────────────────
    def reset_password
      token = params[:reset_token].to_s.strip
      nueva = params[:password_nueva].to_s
      return render json: { ok: false, error: "Datos incompletos" }, status: :bad_request if token.blank? || nueva.blank?

      cuenta = UsuarioPortal.reset_password_by_token(reset_password_token: token, password: nueva)

      # Devise devuelve el documento con errores cuando el token no sirve o la
      # contraseña no pasa las validaciones. `reset_password_token` con error es
      # token inválido o vencido; cualquier otro error es de la contraseña.
      if cuenta.errors[:reset_password_token].any?
        return render json: {
          ok: false,
          error: "El enlace es inválido, ya se usó o venció (dura 1 hora). Pedí uno nuevo desde 'Olvidé mi contraseña'.",
        }, status: :unprocessable_entity
      end

      if cuenta.errors.any?
        return render json: { ok: false, error: cuenta.errors.full_messages.first },
                      status: :unprocessable_entity
      end

      # Una contraseña nueva vuelve a habilitar una cuenta bloqueada por
      # intentos: quien demuestra tener el correo no debería quedar afuera.
      cuenta.unlock_access! if cuenta.access_locked?
      cuenta.update(debe_cambiar_password: false, password_temporal_hasta: nil)
      AuthService.invalidar_cuenta_cache(cuenta.usuario)

      audit!(tipo: "button", modulo: "auth", accion: "restableció su contraseña con enlace",
             detalles: { ip: request.remote_ip }, usuario: cuenta.usuario, rol: cuenta.rol.to_s)

      render json: { ok: true, mensaje: "Contraseña restablecida. Ya podés iniciar sesión." }
    end

    def enmascarar_email(email)
      arroba = email.to_s.index("@")
      return "***" unless arroba
      "#{email[0, 2]}***#{email[arroba..]}"
    end

    private

    ROLES_ACCESO = {
      "admin"      => %w[monitoreo conversor estafa bloqueos pagos recaudos retencion auditoria cashout rf pibox ganancias_piloto conducta admin],
      "monitoreo"  => %w[monitoreo conversor estafa bloqueos recaudos retencion rf ganancias_piloto conducta],
      "sac"        => %w[estafa bloqueos rf conducta],
      # v3.3.162: Activaciones/SAC — identidad (bloqueos, RF, cédula, consulta de
      # datos) + productividad (cronograma, calendario, recursos). Sin estafa ni
      # conducta, que siguen siendo del SAC "clásico".
      "activaciones_sac" => %w[bloqueos rf],
      "financiero" => %w[pagos recaudos retencion auditoria ganancias_piloto],
      "pibox"      => %w[recaudos auditoria pibox],
      # v3.3.165: RRHH — sólo el módulo Extractos Picash (gate real en el controller;
      # la visibilidad en el home/sidebar la decide dashboard.js por rol).
      "rrhh"       => %w[extractos],
      "pendiente"  => [],
    }.freeze

    def acceso_para_rol(rol)
      ROLES_ACCESO[rol] || []
    end
  end
end
