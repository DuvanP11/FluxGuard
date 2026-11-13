# app/controllers/api/admin_controller.rb
module Api
  class AdminController < ApplicationController
    before_action :authenticate_user!
    before_action :require_admin!

    # Roles que se pueden asignar desde el panel (los mismos del <select> de
    # dashboard.js). Cualquier otro valor se rechaza: el rol iba crudo al SQL.
    ROLES_VALIDOS = %w[admin it_tech monitoreo financiero sac activaciones_sac pibox
                       operaciones marketing comercial rrhh pendiente].freeze

    # v3.3.171: handles que NO se pueden (re)crear ni vincular desde el panel.
    # Son las cuentas que usó el atacante del 2026-10-01 y las que se renombraron
    # al neutralizarlo. Recrearlas "por error" le devolvería la puerta.
    HANDLES_RESERVADOS = %w[kn.7397 rg.7397 zz73971].freeze
    PREFIJO_VETADO     = "bloqueado_atacante_".freeze

    # POST /api/admin/crear_usuario  { usuario, nombre, email, rol }
    #
    # v3.3.170: alta de usuarios desde el módulo interno. Reemplaza al registro
    # público (que se deshabilitó tras el incidente 2026-10-01: era la puerta por
    # donde entró la inyección). Solo un admin crea cuentas.
    #
    # Hace las DOS mitades de la identidad nueva en una sola llamada:
    #   1. UsuarioPortal (Mongo): aprobado, con bcrypt y contraseña temporal.
    #   2. dashboard_users (ClickHouse): la fila con rol + activo=1.
    # Devuelve la temporal UNA vez; la persona la cambia al primer login.
    def crear_usuario
      usuario = params[:usuario].to_s.strip.downcase
      nombre  = params[:nombre].to_s.strip
      email   = params[:email].to_s.strip.downcase
      rol     = params[:rol].to_s.strip

      return render json: { ok: false, error: "Falta el usuario" }, status: :bad_request if usuario.blank?
      if (motivo = handle_vetado(usuario))
        audit!(tipo: "button", modulo: "admin", accion: "intento de crear handle vetado #{usuario}",
               detalles: { objetivo: usuario, motivo: motivo })
        return render json: { ok: false, error: "Ese usuario no se puede crear (#{motivo})." },
                      status: :unprocessable_entity
      end
      unless ROLES_VALIDOS.include?(rol) && rol != "pendiente"
        return render json: { ok: false, error: "Rol inválido. Opciones: #{(ROLES_VALIDOS - ['pendiente']).join(', ')}" },
                      status: :unprocessable_entity
      end

      temporal = AuthService.generar_password_temporal
      cuenta = UsuarioPortal.por_usuario(usuario) || UsuarioPortal.new(usuario: usuario)
      cuenta.assign_attributes(
        nombre: nombre.presence || usuario, email: email,
        rol: rol,
        aprobado: true, aprobado_por: current_usuario, aprobado_en: Time.now,
      )
      cuenta.asignar_password_temporal(temporal)
      unless cuenta.valid?
        return render json: { ok: false, error: cuenta.errors.full_messages.first }, status: :unprocessable_entity
      end
      cuenta.save!

      # Segunda mitad: la fila operativa en ClickHouse (ReplacingMergeTree + FINAL,
      # así que "actualizar" es insertar con creado_en más reciente).
      # En dev sin ClickHouse (PORTAL_DEV_SKIP_CH) el estado operativo ya quedó en
      # Mongo (rol + activo del UsuarioPortal) y NO se toca producción.
      unless estado_desde_mongo?
        ch.query(<<~SQL)
          INSERT INTO picapmongoprod.dashboard_users
            (usuario, password_hash, nombre, email, rol, creado_en, activo)
          VALUES
            ('#{escapar(usuario)}', '', '#{escapar(cuenta.nombre)}', '#{escapar(email)}',
             '#{escapar(rol)}', now(), 1)
        SQL
        AuthService.invalidar_rol_cache(usuario)
      end

      audit!(tipo: "button", modulo: "admin", accion: "creó el usuario #{usuario} con rol #{rol}",
             detalles: { objetivo: usuario, rol: rol, email: email })

      render json: {
        ok: true,
        usuario: usuario,
        password_temporal: temporal,
        mensaje: "Usuario creado. Entregá la contraseña temporal por un canal aparte; la cambia al primer ingreso.",
      }
    rescue => e
      Rails.logger.error("[AdminController#crear_usuario] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_de_error_publico(e) }, status: :internal_server_error
    end

    # POST /api/admin/vincular_clickhouse  { usuario }
    #
    # v3.3.170: "asigna" un usuario existente de ClickHouse (dashboard_users) a
    # una identidad de Mongo (UsuarioPortal). Es la versión por-usuario de
    # `rake portal:usuarios:migrar`: los 33 usuarios que ya existían viven en
    # ClickHouse pero no en Mongo, y la identidad (bcrypt) ahora vive en Mongo.
    #
    # Toma nombre/email/rol de la fila de ClickHouse, crea el UsuarioPortal
    # aprobado con una contraseña temporal y la devuelve una vez. Si la cuenta de
    # Mongo ya existía, solo le re-genera la temporal (no pisa nombre/rol).
    def vincular_clickhouse
      usuario = params[:usuario].to_s.strip.downcase
      return render json: { ok: false, error: "Falta el usuario" }, status: :bad_request if usuario.blank?

      if estado_desde_mongo?
        return render json: { ok: false, error: "En modo dev sin ClickHouse no hay usuarios de ClickHouse para vincular." },
                      status: :unprocessable_entity
      end

      if (motivo = handle_vetado(usuario))
        return render json: { ok: false, error: "Ese usuario no se puede vincular (#{motivo})." },
                      status: :unprocessable_entity
      end

      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: usuario))
      if rows.empty?
        return render json: { ok: false, error: "No existe '#{usuario}' activo en ClickHouse (dashboard_users)." },
                      status: :not_found
      end
      row = rows.first

      temporal = AuthService.generar_password_temporal
      cuenta = UsuarioPortal.por_usuario(usuario) || UsuarioPortal.new(usuario: usuario)
      ya_existia = cuenta.persisted?
      cuenta.nombre   = row["nombre"].to_s if cuenta.nombre.blank?
      cuenta.email    = row["email"].to_s  if cuenta.email.blank?
      cuenta.rol      = row["rol"].to_s
      cuenta.asignar_password_temporal(temporal)
      cuenta.aprobado = true
      cuenta.aprobado_por ||= current_usuario
      cuenta.aprobado_en  ||= Time.now
      cuenta.save!
      AuthService.invalidar_rol_cache(usuario)

      audit!(tipo: "button", modulo: "admin",
             accion: "vinculó ClickHouse→Mongo para #{usuario}",
             detalles: { objetivo: usuario, rol: cuenta.rol, ya_existia: ya_existia })

      render json: {
        ok: true, usuario: usuario, rol: cuenta.rol,
        password_temporal: temporal,
        ya_existia_en_mongo: ya_existia,
        mensaje: "Identidad de Mongo #{ya_existia ? 'actualizada' : 'creada'} para #{usuario}. Entregá la temporal por un canal aparte.",
      }
    rescue => e
      Rails.logger.error("[AdminController#vincular_clickhouse] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_de_error_publico(e) }, status: :internal_server_error
    end

    # GET /api/admin/usuarios
    # v3.3.17: agregamos foto_perfil. Si la columna no existe (deploy viejo),
    # caemos al fallback sin foto sin romper la pantalla.
    def usuarios
      rows = begin
        ch.query(<<~SQL)
          SELECT usuario, nombre, email, rol,
                 formatDateTime(creado_en, '%Y-%m-%d %H:%M') AS creado_en,
                 foto_perfil
          FROM picapmongoprod.dashboard_users FINAL
          WHERE activo = 1
          ORDER BY creado_en DESC
        SQL
      rescue => e
        Rails.logger.warn("[AdminController#usuarios] foto_perfil no disponible, fallback: #{e.message}")
        ch.query(QueriesService::Q_ALL_USERS).map { |r| r.merge("foto_perfil" => "") }
      end
      render json: { ok: true, usuarios: rows.map { |r|
        { usuario: r["usuario"], nombre: r["nombre"], email: r["email"],
          rol: r["rol"], creado_en: r["creado_en"].to_s,
          foto_perfil: r["foto_perfil"].to_s,
          tiene_foto: !r["foto_perfil"].to_s.strip.empty? }
      }}
    rescue => e
      render_error_publico(e)
    end

    # GET /api/admin/usuario/:usuario/perfil
    # v3.3.17: detalle de perfil de un usuario (para modal Ver Perfil).
    def usuario_perfil
      usuario_target = params[:usuario].to_s.strip
      return render json: { ok: false, error: "Usuario requerido" }, status: :bad_request if usuario_target.empty?

      u_safe = QueriesService.lit(usuario_target)
      r = begin
        ch.query(<<~SQL).first
          SELECT usuario, nombre, email, rol,
                 formatDateTime(creado_en, '%Y-%m-%d %H:%M') AS creado_en,
                 activo, foto_perfil
          FROM picapmongoprod.dashboard_users FINAL
          WHERE usuario = '#{u_safe}' LIMIT 1
        SQL
      rescue
        ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: usuario_target)).first&.merge("foto_perfil" => "")
      end
      return render json: { ok: false, error: "Usuario no encontrado" }, status: :not_found unless r

      # Stats opcionales: nº de tareas en cronograma, recursos creados, etc.
      stats = { tareas_cronograma: 0, recursos_creados: 0 }
      begin
        stats[:tareas_cronograma] = ch.query(
          "SELECT count() AS c FROM picapmongoprod.cronograma_tareas FINAL WHERE creado_por='#{u_safe}'"
        ).first.to_h["c"].to_i
      rescue; end
      begin
        stats[:recursos_creados] = ch.query(
          "SELECT count() AS c FROM picapmongoprod.dashboard_recursos FINAL WHERE creado_por='#{u_safe}' AND activo=1"
        ).first.to_h["c"].to_i
      rescue; end

      render json: {
        ok: true,
        perfil: {
          usuario:    r["usuario"],
          nombre:     r["nombre"],
          email:      r["email"],
          rol:        r["rol"],
          creado_en:  r["creado_en"].to_s,
          activo:     r["activo"].to_i,
          foto_perfil: r["foto_perfil"].to_s,
          tiene_foto: !r["foto_perfil"].to_s.strip.empty?,
        },
        stats: stats,
      }
    rescue => e
      render_error_publico(e)
    end

    # POST /api/admin/editar_usuario
    def editar_usuario
      usuario = params[:usuario].to_s.strip
      nombre  = params[:nombre].to_s.strip
      email   = params[:email].to_s.strip
      rol     = params[:rol].to_s.strip
      return render json: { ok: false, error: "Datos incompletos" } if [usuario, nombre, rol].any?(&:blank?)
      return render json: { ok: false, error: "Rol inválido" } unless ROLES_VALIDOS.include?(rol)

      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: usuario))
      return render json: { ok: false, error: "Usuario no encontrado" } if rows.empty?

      row = rows.first
      ch.query(<<~SQL)
        INSERT INTO picapmongoprod.dashboard_users
          (usuario, password_hash, nombre, email, rol, creado_en, activo)
        VALUES
          ('#{QueriesService.lit(usuario)}', '#{QueriesService.lit(row["password_hash"])}', '#{QueriesService.lit(nombre)}', '#{QueriesService.lit(email)}', '#{QueriesService.lit(rol)}', now(), 1)
      SQL

      AuthService.invalidar_rol_cache(usuario)  # v3.3.122: rol nuevo aplica ya

      # v3.3.185: el login con Google busca la cuenta por correo en Mongo
      # (UsuarioPortal), y esto solo escribía en ClickHouse: corregirle el correo
      # a alguien desde el panel no le servía para entrar con Google.
      cuenta = UsuarioPortal.por_usuario(usuario)
      if cuenta
        cuenta.set(email: email.downcase, nombre: nombre)
        AuthService.invalidar_cuenta_cache(usuario)
      end

      audit!(tipo: "button", modulo: "admin", accion: "editó al usuario #{usuario}",
             detalles: { objetivo: usuario, rol_antes: row["rol"], rol_despues: rol, nombre: nombre, email: email })
      render json: { ok: true, mensaje: "Usuario actualizado correctamente" }
    rescue => e
      render_error_publico(e)
    end

    # ── POST /api/admin/restablecer_password ──────────────────────────────────
    #
    # Reset asistido: quien administra genera una temporal → se la pasa a la
    # persona por otro canal (nunca por este portal) → el portal la obliga a
    # cambiarla al entrar.
    #
    # v3.3.170: ahora escribe en Mongo vía Devise (bcrypt). Antes insertaba una
    # fila más en dashboard_users con el SHA-256 de la temporal; como la tabla es
    # append-only, cada reset dejaba OTRA contraseña histórica recuperable en la
    # base para siempre.
    #
    # La temporal se devuelve UNA sola vez en esta respuesta y no se loguea.
    def restablecer_password
      usuario = params[:usuario].to_s.strip.downcase
      return render json: { ok: false, error: "Falta el usuario" }, status: :bad_request if usuario.blank?

      cuenta = UsuarioPortal.por_usuario(usuario)
      return render json: { ok: false, error: "Usuario no encontrado" }, status: :not_found unless cuenta

      # Si el admin manda una contraseña específica, se usa esa (y no se fuerza
      # el cambio: la eligió a propósito). Si no, se genera una temporal de
      # nuestro lado y el portal obliga a cambiarla al primer ingreso.
      elegida = params[:password].to_s
      if elegida.present?
        if elegida.length < UsuarioPortal::MIN_PASSWORD
          return render json: { ok: false, error: "La contraseña debe tener al menos #{UsuarioPortal::MIN_PASSWORD} caracteres" },
                        status: :unprocessable_entity
        end
        cuenta.asignar_password_definitiva(elegida)
        entregar = elegida
      else
        entregar = AuthService.generar_password_temporal
        cuenta.asignar_password_temporal(entregar)
      end
      # Guardar sube token_version (UsuarioPortal): las sesiones abiertas de la
      # persona mueren — lo esperado cuando un admin le cambia la contraseña.
      cuenta.save!
      AuthService.invalidar_rol_cache(usuario)
      # Un reset también levanta el bloqueo por intentos: si no, la persona
      # recibe una contraseña que no puede usar hasta que venza el bloqueo.
      cuenta.unlock_access! if cuenta.access_locked?

      audit!(tipo: "button", modulo: "admin",
             accion: "cambió la contraseña de #{usuario}",
             detalles: { objetivo: usuario, forzar_cambio: cuenta.debe_cambiar_password })

      render json: {
        ok:               true,
        usuario:          usuario,
        password_temporal: entregar,
        forzar_cambio:    cuenta.debe_cambiar_password,
        mensaje:          cuenta.debe_cambiar_password ?
                            "Contraseña temporal generada. La persona deberá cambiarla al ingresar." :
                            "Contraseña actualizada.",
      }
    end

    # POST /api/admin/eliminar_usuario
    def eliminar_usuario
      usuario = params[:usuario].to_s.strip
      return render json: { ok: false, error: "No puedes eliminarte a ti mismo" } if usuario == current_usuario

      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: usuario))
      return render json: { ok: false, error: "Usuario no encontrado" } if rows.empty?

      row = rows.first
      ch.query(<<~SQL)
        INSERT INTO picapmongoprod.dashboard_users
          (usuario, password_hash, nombre, email, rol, creado_en, activo)
        VALUES
          ('#{QueriesService.lit(usuario)}', '#{QueriesService.lit(row["password_hash"])}', '#{QueriesService.lit(row["nombre"])}', '#{QueriesService.lit(row["email"])}', '#{QueriesService.lit(row["rol"])}', now(), 0)
      SQL

      AuthService.invalidar_rol_cache(usuario)  # v3.3.122: su sesión muere al toque
      audit!(tipo: "button", modulo: "admin", accion: "desactivó al usuario #{usuario}",
             detalles: { objetivo: usuario, rol: row["rol"] })
      render json: { ok: true, mensaje: "Usuario eliminado correctamente" }
    rescue => e
      render_error_publico(e)
    end

    # POST /api/admin/asignar_rol
    def asignar_rol
      usuario = params[:usuario].to_s.strip
      rol     = params[:rol].to_s.strip
      return render json: { ok: false, error: "Datos incompletos" } if usuario.blank? || rol.blank?
      return render json: { ok: false, error: "Rol inválido" } unless ROLES_VALIDOS.include?(rol)

      rows = ch.query(QueriesService.format_lit(QueriesService::Q_USER_BY_USUARIO, usuario: usuario))
      return render json: { ok: false, error: "Usuario no encontrado" } if rows.empty?

      row = rows.first
      ch.query(<<~SQL)
        INSERT INTO picapmongoprod.dashboard_users
          (usuario, password_hash, nombre, email, rol, creado_en, activo)
        VALUES
          ('#{QueriesService.lit(usuario)}', '#{QueriesService.lit(row["password_hash"])}', '#{QueriesService.lit(row["nombre"])}', '#{QueriesService.lit(row["email"])}', '#{QueriesService.lit(rol)}', now(), 1)
      SQL

      AuthService.invalidar_rol_cache(usuario)  # v3.3.122: rol nuevo aplica ya
      audit!(tipo: "button", modulo: "admin", accion: "cambió el rol de #{usuario} a #{rol}",
             detalles: { objetivo: usuario, rol_antes: row["rol"], rol_despues: rol })
      render json: { ok: true, mensaje: "Rol actualizado a #{rol}" }
    rescue => e
      render_error_publico(e)
    end

    private

    # v3.3.171: ¿el handle está vetado? Devuelve el motivo (String) o nil.
    # Vetados: los reservados del incidente, los renombrados `bloqueado_atacante_*`
    # y los que ya existen en dashboard_users desactivados (activo=0) o con rol
    # 'bloqueado' — reactivarlos es una decisión aparte (asignar_rol), no un alta.
    def handle_vetado(usuario)
      return "nombre reservado" if HANDLES_RESERVADOS.include?(usuario)
      return "nombre reservado" if usuario.start_with?(PREFIJO_VETADO)
      return nil if estado_desde_mongo?

      row = ch.query(QueriesService.format_lit(QueriesService::Q_USER_ROL_VIGENTE, usuario: usuario)).first
      return nil unless row
      return "la cuenta está bloqueada" if row["rol"].to_s == "bloqueado"
      return "la cuenta está desactivada en ClickHouse" if row["activo"].to_i != 1

      nil
    end

    # Escape para literales SQL de ClickHouse (mismo criterio que Auditable#sql_audit).
    def escapar(valor)
      QueriesService.lit(valor)
    end

    # ¿El error de CH es "esa columna no existe"? Se usa para degradar sin romper
    # cuando el ALTER TABLE todavía no se corrió en el ambiente.
    def columna_faltante?(error)
      msg = error.message.to_s
      msg.include?("debe_cambiar_password") ||
        msg.include?("Unknown identifier") ||
        msg.include?("NO_SUCH_COLUMN_IN_TABLE")
    end
  end
end
