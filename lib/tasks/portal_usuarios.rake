# lib/tasks/portal_usuarios.rake
#
# Tareas de la migración de identidad de v3.3.170 (incidente 2026-10-01):
# las contraseñas pasan de SHA-256 en ClickHouse a bcrypt en Mongo
# (UsuarioPortal), y se introduce la aprobación por persona asignada.
#
# Orden de uso en el despliegue:
#   1. rake portal:usuarios:migrar          # crea los UsuarioPortal desde ClickHouse
#   2. rake portal:aprobadores:asignar[usuario]   # designa al primer aprobador
#   3. (los usuarios usan "Olvidé mi contraseña" para fijar su bcrypt)
namespace :portal do
  namespace :usuarios do
    # Crea un UsuarioPortal por cada fila de dashboard_users. NO migra la
    # contraseña: el SHA-256 viejo es inservible (y justamente lo que se filtró).
    # Cada cuenta queda aprobada (ya existían y operaban) pero SIN contraseña
    # usable → tienen que pasar por "Olvidé mi contraseña" para fijar su bcrypt.
    # Mientras tanto no pueden entrar, que es el comportamiento correcto tras una
    # filtración de credenciales: las claves viejas quedan muertas.
    desc "Crea los UsuarioPortal (Mongo) a partir de dashboard_users (ClickHouse)"
    task migrar: :environment do
      filas = ClickhouseClient.query(QueriesService::Q_ALL_USERS)
      creados = 0
      ya = 0
      filas.each do |row|
        handle = row["usuario"].to_s.strip.downcase
        next if handle.empty?

        if UsuarioPortal.where(usuario: handle).exists?
          ya += 1
          next
        end

        UsuarioPortal.create!(
          usuario:  handle,
          nombre:   row["nombre"].to_s,
          email:    row["email"].to_s,
          rol:      row["rol"].to_s,
          aprobado: true, # ya existían y operaban; no se los manda a la cola
          aprobado_por: "migracion-v3.3.170",
          aprobado_en:  Time.now,
          # Contraseña aleatoria que nadie conoce: la cuenta no puede entrar
          # hasta fijar una por el flujo de recuperación. Es deliberado.
          password: SecureRandom.hex(32),
          debe_cambiar_password: true,
        )
        creados += 1
        puts "  + #{handle} (#{row["rol"]})"
      rescue => e
        warn "  ! #{handle}: #{e.class}: #{e.message}"
      end

      puts "\nListo. Creados: #{creados}, ya existían: #{ya}, total en ClickHouse: #{filas.size}."
      puts "Cada persona debe usar 'Olvidé mi contraseña' para fijar su clave nueva."
      puts "No olvides: rake portal:aprobadores:asignar[<usuario>]"
    end

    # Crea (o actualiza) UN usuario con contraseña temporal, listo para entrar.
    # Hace las DOS mitades de la identidad nueva:
    #   1. UsuarioPortal (Mongo): aprobado, con bcrypt y debe_cambiar_password.
    #   2. dashboard_users (ClickHouse): la fila con rol + activo=1 que exige la
    #      segunda validación del login.
    # La temporal se imprime UNA vez; la persona la cambia al primer login.
    #
    # Uso: rake "portal:usuarios:crear[usuario,usuario@ejemplo.com,admin,si]"
    #   args: usuario, email, rol (default 'monitoreo'), aprobador si|no (default no)
    desc "Crea un usuario aprobado con contraseña temporal"
    task :crear, [:usuario, :email, :rol, :aprobador] => :environment do |_t, args|
      handle = args[:usuario].to_s.strip.downcase
      email  = args[:email].to_s.strip.downcase
      rol    = args[:rol].to_s.strip.presence || "monitoreo"
      es_aprob = %w[si sí yes true 1].include?(args[:aprobador].to_s.strip.downcase)
      abort "Uso: rake \"portal:usuarios:crear[usuario,email,rol,aprobador]\"" if handle.empty?

      roles_ok = Api::AuthController::ROLES_ACCESO.keys - ["pendiente"]
      abort "Rol inválido '#{rol}'. Opciones: #{roles_ok.join(', ')}" unless roles_ok.include?(rol)

      temporal = AuthService.generar_password_temporal
      cuenta = UsuarioPortal.por_usuario(handle) || UsuarioPortal.new(usuario: handle)
      cuenta.assign_attributes(
        email: email, rol: rol,
        password: temporal, debe_cambiar_password: true,
        aprobado: true, aprobado_por: "rake:crear", aprobado_en: Time.now,
        es_aprobador: es_aprob,
      )
      cuenta.nombre = handle if cuenta.nombre.blank?
      cuenta.save!
      puts "✓ Mongo: UsuarioPortal '#{handle}' (rol=#{rol}, aprobador=#{es_aprob})"

      # Segunda mitad: la fila operativa en ClickHouse. Si CH no está disponible
      # (p.ej. corriendo en local sin credenciales) se avisa y se sigue: la
      # cuenta existe en Mongo pero el login dará 'estado_no_verificable' hasta
      # que la fila exista. En producción esto escribe de verdad.
      begin
        ClickhouseClient.query(<<~SQL)
          INSERT INTO picapmongoprod.dashboard_users
            (usuario, password_hash, nombre, email, rol, creado_en, activo)
          VALUES
            ('#{QueriesService.lit(handle)}', '', '#{QueriesService.lit(cuenta.nombre)}',
             '#{QueriesService.lit(email)}', '#{QueriesService.lit(rol)}', now(), 1)
        SQL
        AuthService.invalidar_rol_cache(handle)
        puts "✓ ClickHouse: fila dashboard_users (activo=1)"
      rescue => e
        puts "⚠ ClickHouse NO disponible (#{e.class}): la fila operativa queda pendiente."
        puts "  En producción corré esta misma tarea o inserta la fila con rol=#{rol}, activo=1."
      end

      puts "\n  usuario:            #{handle}"
      puts "  contraseña temporal: #{temporal}"
      puts "  → entregásela por un canal aparte; la cambia al primer login."
    end
  end

  namespace :aprobadores do
    # Designa al primer aprobador. Es el único camino que no depende de otro
    # aprobador ya existente — por eso exige consola del pod, no basta con ser
    # admin del portal.
    desc "Asigna el permiso de aprobar accesos a un usuario: rake portal:aprobadores:asignar[usuario]"
    task :asignar, [:usuario] => :environment do |_t, args|
      handle = args[:usuario].to_s.strip.downcase
      abort "Uso: rake portal:aprobadores:asignar[usuario]" if handle.empty?

      cuenta = UsuarioPortal.por_usuario(handle)
      abort "No existe un UsuarioPortal '#{handle}'. ¿Corriste portal:usuarios:migrar?" unless cuenta

      cuenta.update!(es_aprobador: true, aprobado: true,
                     aprobado_por: cuenta.aprobado_por.presence || "rake")
      puts "OK: #{handle} ahora puede aprobar accesos."
      puts "Aprobadores actuales: #{UsuarioPortal.aprobadores.pluck(:usuario).join(', ')}"
    end

    desc "Lista quién puede aprobar accesos"
    task listar: :environment do
      lista = UsuarioPortal.aprobadores.map { |u| "#{u.usuario} <#{u.email}>" }
      if lista.empty?
        puts "⚠️  NO hay ningún aprobador. Las solicitudes de registro no le llegan a nadie."
        puts "   Asigná uno: rake portal:aprobadores:asignar[<usuario>]"
      else
        puts "Aprobadores:\n  #{lista.join("\n  ")}"
      end
    end
  end
end
