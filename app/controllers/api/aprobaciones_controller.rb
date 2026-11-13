# app/controllers/api/aprobaciones_controller.rb
module Api
  # ════════════════════════════════════════════════════════════════════════
  # APROBACIÓN DE ACCESOS
  #
  # Una solicitud de registro no la habilita cualquiera: solo una persona con
  # `es_aprobador` asignado explícitamente. Ser admin del portal NO alcanza.
  #
  # Por qué está separado del rol admin (incidente 2026-10-01): el atacante se
  # fabricó una cuenta con rol 'admin' inyectando SQL en el registro. Si "crear
  # accesos" fuera un permiso del rol admin, esa misma cuenta habría podido
  # fabricar más cuentas y sobrevivir a la limpieza. `es_aprobador` es un flag
  # que vive en Mongo, que no se autoasigna y que ningún camino de ClickHouse
  # puede otorgar — ni siquiera uno inyectado.
  #
  # Aprobar hace DOS cosas, y las dos hacen falta para que la persona entre
  # (ver las dos validaciones en AuthController#login):
  #   1. Mongo        → aprobado = true.
  #   2. ClickHouse   → la fila de dashboard_users con su rol y activo = 1.
  # ════════════════════════════════════════════════════════════════════════
  class AprobacionesController < ApplicationController
    before_action :authenticate_user!
    before_action :require_aprobador!

    # GET /api/aprobaciones — solicitudes esperando decisión.
    def index
      pendientes = UsuarioPortal.pendientes_de_aprobacion.map { |u| resumen(u) }
      render json: { ok: true, total: pendientes.size, solicitudes: pendientes }
    end

    # GET /api/aprobaciones/aprobadores — quiénes pueden aprobar hoy.
    def aprobadores
      render json: {
        ok: true,
        aprobadores: UsuarioPortal.aprobadores.map { |u|
          { usuario: u.usuario, nombre: u.nombre, email: u.email }
        },
      }
    end

    # POST /api/aprobaciones/aprobar  { usuario:, rol: }
    def aprobar
      cuenta = buscar_cuenta or return
      rol    = QueriesService.opcion!(params[:rol], roles_asignables, campo: "rol", permitir_vacio: false)

      # ClickHouse primero: si falla, la cuenta queda sin aprobar y se puede
      # reintentar. Al revés quedaría aprobada en Mongo pero sin poder entrar,
      # que es el estado más confuso de diagnosticar.
      escribir_estado_operativo(cuenta, rol)
      cuenta.aprobar!(por: current_usuario)
      cuenta.set(rol: rol)
      AuthService.invalidar_rol_cache(cuenta.usuario)

      audit!(tipo: "button", modulo: "aprobaciones",
             accion: "aprobó el acceso de #{cuenta.usuario} con rol #{rol}",
             detalles: { objetivo: cuenta.usuario, rol: rol })

      notificar(cuenta, aprobada: true)
      render json: { ok: true, mensaje: "Acceso aprobado para #{cuenta.usuario} con rol #{rol}." }
    end

    # POST /api/aprobaciones/rechazar  { usuario:, motivo: }
    def rechazar
      cuenta = buscar_cuenta or return
      cuenta.rechazar!(por: current_usuario, motivo: params[:motivo])
      AuthService.invalidar_rol_cache(cuenta.usuario) # rechazar sube token_version: corta sus sesiones

      audit!(tipo: "button", modulo: "aprobaciones",
             accion: "rechazó el acceso de #{cuenta.usuario}",
             detalles: { objetivo: cuenta.usuario, motivo: params[:motivo].to_s[0, 300] })

      notificar(cuenta, aprobada: false)
      render json: { ok: true, mensaje: "Solicitud de #{cuenta.usuario} rechazada." }
    end

    # POST /api/aprobaciones/asignar_aprobador  { usuario:, puede: true|false }
    #
    # Solo un aprobador designa a otro. No hay forma de autoasignarse el permiso
    # desde la interfaz: el primero se siembra con `rake portal:aprobadores:asignar`,
    # que exige acceso a la consola del pod.
    def asignar_aprobador
      cuenta = buscar_cuenta or return
      puede  = ActiveModel::Type::Boolean.new.cast(params[:puede])
      puede  = true if params[:puede].nil?

      if cuenta.usuario == current_usuario && !puede
        return render json: { ok: false, error: "No podés quitarte a vos mismo el permiso de aprobar." },
                      status: :unprocessable_entity
      end

      # Nunca dejar el portal sin nadie que pueda aprobar: si pasa, las
      # solicitudes nuevas no le llegan a nadie y no hay forma de habilitarlas
      # sin entrar al pod.
      if !puede && UsuarioPortal.aprobadores.count <= 1
        return render json: { ok: false, error: "Es la única persona que puede aprobar. Asigná otra antes de quitarle el permiso." },
                      status: :unprocessable_entity
      end

      unless cuenta.aprobado?
        return render json: { ok: false, error: "Primero aprobá la cuenta de #{cuenta.usuario}." },
                      status: :unprocessable_entity
      end

      cuenta.update!(es_aprobador: puede)
      audit!(tipo: "button", modulo: "aprobaciones",
             accion: "#{puede ? 'asignó' : 'quitó'} el permiso de aprobar a #{cuenta.usuario}",
             detalles: { objetivo: cuenta.usuario, es_aprobador: puede })

      render json: { ok: true, mensaje: "Permiso de aprobar #{puede ? 'asignado a' : 'retirado de'} #{cuenta.usuario}." }
    end

    private

    # Roles que se pueden otorgar al aprobar. Sale del mapa de accesos real, así
    # que no hay forma de aprobar a alguien con un rol que no existe —
    # 'pendiente' queda afuera porque aprobar con rol 'pendiente' no habilita
    # nada y deja a la persona en un limbo. Es un método, no una constante de
    # carga, para no acoplar el orden de autoload con AuthController (una
    # referencia entre clases en el boot puede tumbar el pod — regla 1 CLAUDE.md).
    def roles_asignables
      Api::AuthController::ROLES_ACCESO.keys - ["pendiente"]
    end

    def require_aprobador!
      cuenta = UsuarioPortal.por_usuario(current_usuario)
      return if cuenta&.es_aprobador?

      audit!(tipo: "acceso_denegado", modulo: "aprobaciones",
             accion: "intentó #{action_name} sin ser aprobador")
      render json: {
        ok: false,
        error: "Solo quien tiene asignada la aprobación de accesos puede hacer esto.",
      }, status: :forbidden
    end

    def buscar_cuenta
      cuenta = UsuarioPortal.por_usuario(params[:usuario])
      return cuenta if cuenta

      render json: { ok: false, error: "No existe una solicitud para ese usuario" }, status: :not_found
      nil
    end

    def resumen(u)
      {
        usuario:    u.usuario,
        nombre:     u.nombre,
        email:      u.email,
        solicitado: u.created_at&.iso8601,
        rechazada:  u.rechazado?,
      }
    end

    # Crea (o pisa) la fila de dashboard_users. La tabla es ReplacingMergeTree y
    # todas las lecturas usan FINAL, así que "actualizar" es insertar con
    # creado_en más reciente.
    def escribir_estado_operativo(cuenta, rol)
      ch.query(<<~SQL)
        INSERT INTO picapmongoprod.dashboard_users
          (usuario, password_hash, nombre, email, rol, creado_en, activo)
        VALUES
          ('#{QueriesService.lit(cuenta.usuario)}',
           '',
           '#{QueriesService.lit(cuenta.nombre)}',
           '#{QueriesService.lit(cuenta.email)}',
           '#{QueriesService.lit(rol)}',
           now(), 1)
      SQL
    end

    def notificar(cuenta, aprobada:)
      return if cuenta.email.blank?

      asunto = aprobada ? "Tu acceso a Picap Monitoreo fue aprobado" : "Tu solicitud de acceso no fue aprobada"
      cuerpo = if aprobada
                 "<p>Hola #{ERB::Util.h(cuenta.nombre)},</p>" \
                 "<p>Tu acceso al portal de monitoreo ya está habilitado. " \
                 "Entrá en <a href=\"#{EmailService::APP_URL}\">#{EmailService::APP_URL}</a> con tu usuario " \
                 "<strong>#{ERB::Util.h(cuenta.usuario)}</strong>.</p>"
               else
                 "<p>Hola #{ERB::Util.h(cuenta.nombre)},</p>" \
                 "<p>Tu solicitud de acceso al portal de monitoreo no fue aprobada." \
                 "#{cuenta.motivo_rechazo.present? ? " Motivo: #{ERB::Util.h(cuenta.motivo_rechazo)}." : ''}</p>"
               end

      Thread.new do
        begin
          EmailService.enviar(destinatario: cuenta.email, asunto: asunto, cuerpo_html: cuerpo)
        rescue => e
          Rails.logger.warn("[aprobaciones] no se pudo avisar a #{cuenta.usuario}: #{e.class}: #{e.message}")
        end
      end
    end
  end
end
