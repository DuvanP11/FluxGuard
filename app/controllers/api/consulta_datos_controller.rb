module Api
  # ════════════════════════════════════════════════════════════════════════
  # CONSULTA DE DATOS (todos los roles autenticados)
  # Ficha 360° de una cuenta buscando por cualquiera de sus identificadores:
  # id de usuario, documento, placa, celular, correo o IMEI.
  #
  # Es la consulta que el equipo venía corriendo a mano contra ClickHouse
  # (ver QueriesService::Q_CONSULTA_DATOS): solo LEE, no escribe nada.
  #
  # ⚠️ Devuelve datos personales (documento, correo, teléfono, foto, ubicación
  # aproximada). CADA búsqueda queda en la auditoría con el valor consultado —
  # el punto de un buscador de PII es
  # poder responder después quién consultó a quién.
  # ════════════════════════════════════════════════════════════════════════
  class ConsultaDatosController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_consulta

    # v3.3.162: + activaciones_sac
    #
    # ⚠️ v3.3.170 (incidente 2026-10-01): acá estaba `pendiente`, y `pendiente` es
    # el rol que /api/register le daba a CUALQUIERA que se registrara desde
    # internet. O sea: registrarse y, sin que nadie aprobara nada, buscar
    # documento, correo, celular, IMEI y ubicación de cualquier piloto o
    # pasajero. El rol "sin permisos todavía" nunca puede abrir el buscador de
    # PII — si hace falta sumar un rol nuevo acá, que sea uno ya aprobado.
    #
    # v3.3.171 (revisión post-incidente): el buscador de PII queda en los roles
    # documentados (admin, monitoreo — ver config/routes.rb) más
    # activaciones_sac, que existe justamente para trabajo de identidad
    # (v3.3.162: "bloqueos, RF, cédula, consulta de datos"). financiero, sac,
    # pibox, operaciones, marketing e it_tech no tenían una necesidad que el
    # código justifique; si alguno la tiene, sumarlo acá a propósito.
    # Efecto: la "Ficha del piloto" de Auditoría → Comerciales (que reutiliza
    # este endpoint) solo abre para estos roles.
    ROLES_PERMITIDOS = %w[admin monitoreo activaciones_sac].freeze

    # Tipos de búsqueda soportados → etiqueta para la auditoría.
    TIPOS = {
      "id_usuario" => "ID de usuario",
      "documento"  => "Número de documento",
      "placa"      => "Placa",
      "celular"    => "Número de celular",
      "correo"     => "Correo electrónico",
      "imei"       => "IMEI",
    }.freeze

    LIMITE      = 100
    MAX_LARGO   = 120

    # Nombre de la columna de placa en picapmongoprod.vehicles. No está fijo en
    # el código porque no es la misma en todos los entornos y una consulta rota
    # solo se descubre en producción: se detecta contra system.columns y se puede
    # fijar por ENV (CONSULTA_DATOS_COL_PLACA) si alguna vez hay que forzarla.
    PLACA_CANDIDATAS   = %w[plate placa license_plate plate_number vehicle_plate].freeze
    IDENTIFICADOR_SQL  = /\A[A-Za-z_][A-Za-z0-9_]*\z/

    # GET /api/consulta_datos/buscar?tipo=documento&valor=1010118800
    #   &desde=2026-09-01T00:00&hasta=2026-09-10T23:59   (opcionales, hora Colombia)
    #
    # v3.3.155: el rango acota SOLO el bloque de servicios ("cuántos hizo en
    # tal período"). Los bloqueos y la ficha siguen siendo el histórico
    # completo: un rango que escondiera una expulsión vieja sería peligroso.
    def buscar
      tipo  = params[:tipo].to_s.strip.downcase
      valor = params[:valor].to_s.strip

      return error_param("Tipo de búsqueda inválido. Opciones: #{TIPOS.keys.join(', ')}") unless TIPOS.key?(tipo)
      return error_param("Escribí un valor para buscar")                                  if valor.empty?
      return error_param("El valor es demasiado largo (máx. #{MAX_LARGO} caracteres)")     if valor.length > MAX_LARGO

      rango = rango_servicios(params[:desde], params[:hasta])
      return error_param(rango[:error]) if rango[:error]

      condicion = condicion_para(tipo, valor)
      if condicion.is_a?(Hash) && condicion[:error]
        # Valor con forma inválida: igual se audita (es un intento de búsqueda).
        audit!(tipo: "api_call", modulo: "consulta_datos",
               accion: "consultó por #{TIPOS[tipo]}: #{valor} (valor inválido)",
               detalles: { tipo: tipo, valor: valor, resultados: 0 })
        return error_param(condicion[:error])
      end

      sql   = QueriesService.format(QueriesService::Q_CONSULTA_DATOS, condicion: condicion, limite: LIMITE)
      filas = ch.query(sql, timeout: 120).map { |f| enriquecer(f) }
      filas = agregar_historial(filas, rango)

      audit!(
        tipo: "api_call", modulo: "consulta_datos",
        accion: "consultó por #{TIPOS[tipo]}: #{valor}",
        detalles: { tipo: tipo, valor: valor, resultados: filas.size, desde: rango[:desde], hasta: rango[:hasta] }.compact,
      )

      # v3.3.160: los comentarios crudos de bloqueo ya se resumieron en
      # bloqueo_actual; el texto largo no viaja al front.
      filas.each { |f| f.delete("comentario_user"); f.delete("comentario_expulsion_user"); f.delete("comentario_driver") }

      render json: limpiar({
        ok:     true,
        tipo:   tipo,
        valor:  valor,
        total:  filas.size,
        limite: LIMITE,
        # El rango tal como se aplicó, para que el front lo diga en el título
        # del bloque y no haya que confiar en lo que quedó en los inputs.
        rango_servicios: { desde: rango[:desde], hasta: rango[:hasta] },
        filas:  filas,
        # De dónde salió la foto de reconocimiento facial. Va en la respuesta
        # porque la fuente se detecta sola contra el esquema: que quede a la
        # vista de quien consulta lo hace auditable en vez de tener que creerle.
        fuente_foto_facial: descripcion_fuente_foto,
      })
    rescue => e
      Rails.logger.error("[ConsultaDatosController#buscar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      # v3.3.171: la búsqueda queda auditada aunque falle — quién buscó a quién
      # importa igual si la consulta no devolvió nada.
      audit!(tipo: "api_call", modulo: "consulta_datos",
             accion: "consultó por #{TIPOS[tipo] || tipo}: #{valor} (falló)",
             detalles: { tipo: tipo, valor: valor, resultados: 0, error: e.class.name }) rescue nil
      render_error_publico(e)
    end

    private

    def validar_rol_consulta
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)

      render json: {
        ok:    false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    def error_param(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    # Rango opcional para el bloque de servicios. Acepta lo que manda un
    # <input type="datetime-local"> (2026-09-01T08:30) y también la fecha sola
    # (2026-09-01), que se completa a 00:00:00 en `desde` y a 23:59:59 en
    # `hasta`. Devuelve {desde:, hasta:, filtro:} con el fragmento SQL ya
    # armado, o {error:} si algo no parsea. Sin parámetros → filtro vacío.
    FECHA_HORA_RX = /\A(\d{4}-\d{2}-\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2}))?)?\z/

    def rango_servicios(desde, hasta)
      d = parsear_fecha_hora(desde, "00:00:00")
      h = parsear_fecha_hora(hasta, "23:59:59")
      return { error: "Fecha 'desde' inválida (usá AAAA-MM-DD o AAAA-MM-DDTHH:MM)" } if d == :invalida
      return { error: "Fecha 'hasta' inválida (usá AAAA-MM-DD o AAAA-MM-DDTHH:MM)" } if h == :invalida
      return { error: "El rango está al revés: 'desde' es posterior a 'hasta'" } if d && h && d > h

      filtro = [
        d && "AND b.created_at >= toDateTime('#{d}', 'America/Bogota')",
        h && "AND b.created_at <= toDateTime('#{h}', 'America/Bogota')",
      ].compact.join("\n          ")

      { desde: d, hasta: h, filtro: filtro }
    end

    # nil si viene vacío, :invalida si no tiene forma de fecha, o
    # 'AAAA-MM-DD HH:MM:SS' listo para toDateTime(). Se valida también que la
    # fecha exista: Date.strptime rechaza 2026-02-30 (Time.new lo correría a
    # marzo sin avisar) y la hora se acota a mano porque va dentro del SQL.
    def parsear_fecha_hora(crudo, hora_defecto)
      s = crudo.to_s.strip
      return nil if s.empty?

      m = s.match(FECHA_HORA_RX)
      return :invalida unless m

      Date.strptime(m[1], "%Y-%m-%d")
      if m[2]
        hh, mm, ss = m[2].to_i, m[3].to_i, m[4].to_i
        return :invalida if hh > 23 || mm > 59 || ss > 59

        "#{m[1]} #{format('%02d:%02d:%02d', hh, mm, ss)}"
      else
        "#{m[1]} #{hora_defecto}"
      end
    rescue ArgumentError
      :invalida
    end

    # Fragmento WHERE para Q_CONSULTA_DATOS. Devuelve String, o {error:} si el
    # tipo no se puede resolver (hoy solo la placa, que depende del esquema).
    def condicion_para(tipo, valor)
      v = esc(valor)

      case tipo
      when "id_usuario" then "toString(p._id) = '#{v}'"
      when "documento"  then "trim(toString(pwd.cod_identification)) = '#{v}'"
      when "correo"     then "lower(trim(toString(pwd.txt_email))) = '#{esc(valor.downcase)}'"
      when "imei"       then "toString(s.imei) = '#{v}'"
      when "celular"
        # El teléfono se guarda con formatos distintos según por dónde entró la
        # cuenta (espacios, guiones, prefijo). Se comparan solo los dígitos.
        digitos = valor.gsub(/\D/, "")
        return { error: "El celular debe tener al menos un dígito" } if digitos.empty?

        "replaceRegexpAll(toString(pwd.txt_phone), '[^0-9]', '') = '#{esc(digitos)}'"
      when "placa"
        col = col_placa
        unless col
          return { error: "No se pudo ubicar la columna de placa en picapmongoprod.vehicles. " \
                          "Definí CONSULTA_DATOS_COL_PLACA con el nombre correcto." }
        end
        QueriesService.format(
          QueriesService::Q_CONSULTA_DATOS_POR_PLACA,
          col_placa: col,
          placa:     esc(valor.upcase.gsub(/\s+/, "")),
        )
      end
    end

    # Nombre de la columna de placa, memoizado. Nunca cachea el fallo: si la
    # detección no encuentra nada, el próximo intento vuelve a preguntar.
    def col_placa
      self.class.col_placa
    end

    def self.col_placa
      @col_placa ||= begin
        forzada = ENV["CONSULTA_DATOS_COL_PLACA"].to_s.strip
        forzada.match?(IDENTIFICADOR_SQL) ? forzada : detectar_col_placa
      end
    end

    # Busca en system.columns una columna de vehicles que parezca la placa.
    # Prefiere los nombres conocidos y, si no, cualquiera que contenga
    # plate/placa. Best-effort: si falla, devuelve nil y el front lo dice.
    def self.detectar_col_placa
      cols = ClickhouseClient.query(<<~SQL, timeout: 30).map { |r| r["name"].to_s }
        SELECT name
        FROM system.columns
        WHERE database = 'picapmongoprod' AND table = 'vehicles'
        ORDER BY position
      SQL

      # Se devuelve el nombre TAL CUAL está en el esquema (no el candidato en
      # minúsculas): ClickHouse distingue mayúsculas en los identificadores.
      elegida = PLACA_CANDIDATAS.lazy.filter_map { |c| cols.find { |n| n.downcase == c } }.first ||
                cols.find { |n| n.downcase.include?("plate") || n.downcase.include?("placa") }

      return nil unless elegida.to_s.match?(IDENTIFICADOR_SQL)

      Rails.logger.info("[ConsultaDatos] columna de placa detectada: vehicles.#{elegida}")
      elegida
    rescue => e
      Rails.logger.warn("[ConsultaDatos] no se pudo detectar la columna de placa: #{e.class}: #{e.message}")
      nil
    end

    # Campos derivados para que el front no tenga que interpretar los formatos
    # con que Mongo replicó cada bandera.
    def enriquecer(f)
      f.merge(
        "tipo_cuenta" => (f["status_enrollment"].to_s == "3" ? "Piloto" : "Pasajero"),
        # v3.3.155: cómo está vinculado el piloto. Son las casillas "Conductor
        # Asociado?" / "Conductor Dedicado?" de Trump. nil = sin dato.
        "vinculacion" => {
          "asociado" => bool_ch(f["is_associated_driver"]),
          "dedicado" => bool_ch(f["is_dedicated_driver"]),
        },
        "estado"      => {
          "expulsado"        => bool_ch(f["status_expelled"]),
          "suspendido"       => bool_ch(f["suspended_user"]),
          "piloto_suspendido" => bool_ch(f["is_driver_suspended"]),
          "desactivado"      => bool_ch(f["is_deactivated"]),
          "sesion_bloqueada" => bool_ch(f["blocked_session"]),
        },
      )
    end

    # `expelled` y compañía llegan desde Mongo como Bool, UInt8 o String según
    # la cuenta. nil = sin dato (el front lo muestra como "—", no como "No").
    def bool_ch(v)
      s = v.to_s.strip.downcase
      return nil if s.empty? || s == "null"

      %w[true 1 t yes si sí].include?(s)
    end

    # ────────────────────────────────────────────────────────────────────
    # HISTORIAL DE LA CUENTA
    # Tres consultas extra, una por bloque, resueltas de una sola vez para
    # todas las cuentas del resultado en vez de una por ficha.
    #
    # Las tres son BEST-EFFORT y cada una falla por separado: la ficha de datos
    # ya está resuelta a esta altura y un timeout contra `bookings` no puede
    # dejar sin respuesta una búsqueda que sí encontró a la persona.
    #
    # Cuando un bloque falla queda en nil, NO en cero: el front tiene que poder
    # decir "no se pudo consultar" en vez de afirmar "no tuvo bloqueos" o
    # "no hizo servicios", que es una respuesta distinta y equivocada.
    # ────────────────────────────────────────────────────────────────────
    def agregar_historial(filas, rango)
      ids = filas.map { |f| f["id_user"].to_s }.reject(&:empty?).uniq
      return filas if ids.empty?

      # En hilos porque las cuatro son independientes: en serie el peor caso es
      # la SUMA de los timeouts y una búsqueda podía tardar minutos. Se puede
      # porque ClickhouseClient abre una conexión HTTP por consulta y no guarda
      # estado, y porque acá no se toca ActiveRecord.
      bloqueos, servicios, fotos, conexiones = [
        ["bloqueos",        -> { bloqueos_por_usuario(ids) }],
        ["servicios",       -> { servicios_por_usuario(ids, rango[:filtro]) }],
        ["foto facial",     -> { foto_facial_por_usuario(ids) }],
        ["última conexión", -> { ultima_conexion_por_usuario(ids) }],
      ].map { |nombre, tarea| Thread.new { seccion(nombre, &tarea) } }.map(&:value)

      filas.map do |f|
        id = f["id_user"].to_s
        f = f.merge(
          "bloqueos"        => bloqueos   && (bloqueos[id]   || BLOQUEOS_VACIO),
          "servicios"       => servicios  && (servicios[id]  || servicios_vacio),
          "foto_facial"     => fotos      && (fotos[id]      || FOTO_VACIA),
          "ultima_conexion" => conexiones && (conexiones[id] || CONEXION_VACIA),
        )
        # v3.3.160: va después del merge porque cruza las banderas de la cuenta
        # (ficha) con la última suspensión (histórico de bloqueos).
        f.merge("bloqueo_actual" => bloqueo_actual(f))
      end
    end

    # Cuenta sin filas en la consulta = cuenta sin bloqueos / sin servicios /
    # sin sesiones. Se distingue de nil, que es "la consulta no se pudo resolver".
    BLOQUEOS_VACIO  = {
      "suspensiones" => 0, "expulsiones" => 0, "total" => 0, "ultimo" => nil,
      "ultimo_motivo" => nil, "ultimo_permanente" => nil, "ultimo_desde" => nil, "ultimo_hasta" => nil,
    }.freeze
    FOTO_VACIA      = { "url" => nil, "fecha" => nil }.freeze
    CONEXION_VACIA  = { "fecha" => nil, "lat" => nil, "lon" => nil, "app_version" => nil, "os" => nil, "modelo" => nil }.freeze

    # Tipos y estados con los que se arma la matriz de servicios. El orden es
    # el orden en que el front los muestra; los nombres son los que devuelve
    # Q_CONSULTA_DATOS_SERVICIOS.
    TIPOS_SERVICIO   = %w[mensajeria_b2b mensajeria_b2c rent].freeze
    ESTADOS_SERVICIO = %w[finalizado cancelado_piloto cancelado_usuario cancelado_plataforma expirado en_curso otro].freeze

    # Matriz vacía: { tipo => { estado => 0, "total" => 0 }, "total" => { … } }.
    # Se construye en cada llamada porque después se muta al sumar.
    def matriz_servicios_vacia
      fila = -> { ESTADOS_SERVICIO.each_with_object({}) { |e, h| h[e] = 0 }.merge("total" => 0) }
      TIPOS_SERVICIO.each_with_object({}) { |t, h| h[t] = fila.call }.merge("total" => fila.call)
    end

    def servicios_vacio
      { "piloto" => matriz_servicios_vacia, "usuario" => matriz_servicios_vacia }
    end

    def seccion(nombre)
      yield
    rescue => e
      Rails.logger.warn("[ConsultaDatos] no se pudo cargar #{nombre}: #{e.class}: #{e.message}")
      nil
    end

    # Histórico completo de bloqueos: cuántas veces suspendido y cuántas
    # expulsado. Sin rango de fechas — es el acumulado de la cuenta.
    def bloqueos_por_usuario(ids)
      sql  = QueriesService.format(QueriesService::Q_CONSULTA_DATOS_BLOQUEOS, ids: lista_ids(ids))
      filas = ch.query(sql, timeout: 90)

      filas.each_with_object({}) do |f, acc|
        # v3.3.160: motivo CORTO de la última suspensión, con el mismo mapeo
        # que usa Bloqueos (MotivoMapper: texto libre → falta del catálogo).
        # El mensaje completo no se manda: la ficha muestra la falta, no el
        # "mensajote" que le llegó al usuario.
        acc[f["user_id"].to_s] = {
          "suspensiones"      => f["suspensiones"].to_i,
          "expulsiones"       => f["expulsiones"].to_i,
          "total"             => f["total_bloqueos"].to_i,
          "ultimo"            => presencia(f["ultimo_bloqueo"]),
          "ultimo_motivo"     => MotivoMapper.mapear(presencia(f["ultimo_mensaje"])),
          "ultimo_permanente" => f["ultimo_permanente"].to_i == 1,
          "ultimo_desde"      => presencia(f["ultimo_desde"]),
          "ultimo_hasta"      => presencia(f["ultimo_hasta"]),
          "ultimo_origen"     => presencia(f["ultimo_origen"]),
          # ¿La última suspensión sigue corriendo? (empezó, no terminó y nadie
          # la tocó después). Importa porque una suspensión por tipo de servicio
          # (p. ej. solo Pibox) NO prende is_driver_suspended en la cuenta.
          "ultimo_vigente"    => f["ultimo_vigente"].to_i == 1,
          "ultimo_tipos"      => presencia(f["ultimo_tipos"]),
        }
      end
    end

    # v3.3.160: ¿está bloqueada HOY y por qué? Cruza las banderas vivas de la
    # cuenta (expelled / suspended / is_driver_suspended / is_deactivated) con
    # la última suspensión registrada. El motivo sale de:
    #   1. el `message` de la última suspensión (mapeado a la falta del catálogo),
    #   2. si no hay, los comentarios de la cuenta del MISMO lado (mismo criterio
    #      que MotivoMapper.mapear_estricto en Bloqueos: expulsión → comentario
    #      de expulsión; piloto suspendido → comentario driver; suspendido →
    #      comentario user),
    #   3. si no hay nada, nil → el front dice "sin motivo registrado".
    # Cuando no está bloqueada, igual devuelve la última suspensión (si hubo)
    # para que la ficha diga "hoy no, pero el último fue por X".
    def bloqueo_actual(f)
      e  = f["estado"] || {}
      b  = f["bloqueos"]
      tipo =
        if    e["expulsado"]        then "Expulsado"
        elsif e["suspendido"]       then "Suspendido"
        elsif e["piloto_suspendido"] then "Piloto suspendido"
        elsif e["desactivado"]      then "Desactivado"
        end
      # Segunda fuente: la última suspensión sigue vigente aunque las banderas
      # de la cuenta no lo reflejen (pasa con las suspensiones por tipo de
      # servicio, p. ej. "solo Pibox"). Se dice explícitamente en `fuente`.
      fuente = tipo ? "banderas" : nil
      if tipo.nil? && b && b["ultimo_vigente"]
        tipo   = b["ultimo_permanente"] ? "Expulsión vigente" : "Suspensión vigente"
        tipo  += " (#{servicios_suspendidos(b['ultimo_tipos'])})" if servicios_suspendidos(b["ultimo_tipos"])
        fuente = "suspension"
      end
      activo = !tipo.nil?

      motivo = b && b["ultimo_motivo"]
      if motivo.nil?
        candidatos =
          case tipo
          when "Expulsado"         then [f["comentario_expulsion_user"], f["comentario_user"], f["comentario_driver"]]
          when "Piloto suspendido" then [f["comentario_driver"]]
          when "Suspendido"        then [f["comentario_user"], f["comentario_expulsion_user"]]
          else []
          end
        crudo  = candidatos.map { |c| c.to_s.strip }.find { |c| !c.empty? }
        motivo = MotivoMapper.mapear(crudo)
      end

      {
        "activo"      => activo,
        "tipo"        => tipo,
        "motivo"      => motivo,
        "desde"       => b && b["ultimo_desde"],
        "hasta"       => b && !b["ultimo_permanente"] ? b["ultimo_hasta"] : nil,
        "permanente"  => b ? b["ultimo_permanente"] : nil,
        "ultimo"      => b && b["ultimo"],
        # "banderas" = lo dicen expelled/suspended/…; "suspension" = lo dice la
        # última suspensión vigente aunque las banderas estén apagadas.
        "fuente"      => fuente,
        # nil = no se pudo consultar el histórico (la fila de bloqueos falló)
        "historico_ok" => !b.nil?,
      }
    end

    # 'pibox' / 'picap' / 'pibox,picap' → texto corto. picap = Rent.
    def servicios_suspendidos(raw)
      t = raw.to_s.downcase
      partes = []
      partes << "Pibox" if t.include?("pibox")
      partes << "Rent"  if t.include?("picap") || t.include?("rent")
      partes.empty? ? nil : partes.join(" + ")
    end

    # Servicios por tipo (Mensajería B2B / B2C / Rent) y por estado (finalizado,
    # cancelado por quién, expirado, en curso…), separados por el rol con el que
    # la cuenta participó. Devuelve, por cuenta:
    #   { "piloto"  => { "mensajeria_b2b" => { "finalizado" => 118, …, "total" => 130 },
    #                    …, "total" => { "finalizado" => 118, …, "total" => 130 } },
    #     "usuario" => { … } }
    # `filtro_fecha` es el fragmento SQL del rango elegido ('' = histórico).
    def servicios_por_usuario(ids, filtro_fecha)
      sql = QueriesService.format(
        QueriesService::Q_CONSULTA_DATOS_SERVICIOS,
        ids:          lista_ids(ids),
        tipos_pibox:  QueriesService::LISTA_SQL_TIPOS_PIBOX,
        filtro_fecha: filtro_fecha.to_s,
      )
      filas = ch.query(sql, timeout: 120)

      filas.each_with_object({}) do |f, acc|
        id     = f["user_id"].to_s
        rol    = f["rol"].to_s
        tipo   = f["tipo"].to_s
        estado = f["estado"].to_s
        n      = f["n"].to_i
        next unless %w[piloto usuario].include?(rol)
        next unless TIPOS_SERVICIO.include?(tipo) && ESTADOS_SERVICIO.include?(estado)

        acc[id] ||= servicios_vacio
        m = acc[id][rol]
        m[tipo][estado]    += n
        m[tipo]["total"]   += n
        m["total"][estado] += n
        m["total"]["total"] += n
      end
    end

    # Última sesión de la cuenta: cuándo y desde qué posición GPS. Una fila por
    # cuenta (ROW_NUMBER en la query). lat/lon pueden venir nil si la sesión
    # nunca reportó posición; el front muestra la fecha igual.
    def ultima_conexion_por_usuario(ids)
      sql = QueriesService.format(QueriesService::Q_CONSULTA_DATOS_ULTIMA_CONEXION, ids: lista_ids(ids))

      ch.query(sql, timeout: 60).each_with_object({}) do |f, acc|
        acc[f["user_id"].to_s] = {
          "fecha"       => presencia(f["fecha"]),
          "lat"         => presencia(f["lat"]),
          "lon"         => presencia(f["lon"]),
          "app_version" => presencia(f["app_version"]),
          "os"          => presencia(f["os"]),
          "modelo"      => presencia(f["modelo"]),
        }
      end
    end

    # ────────────────────────────────────────────────────────────────────
    # FOTO DE RECONOCIMIENTO FACIAL
    # La última foto de validación biométrica del piloto. NO es la misma que
    # `pssg_photo_url`, que es la foto de perfil que la persona se puso: por eso
    # se muestra aparte y no se hace fallback de una a la otra.
    #
    # Dónde vive esa foto no se pudo verificar contra el esquema real desde el
    # entorno de desarrollo — el mismo caso de la columna de la placa. Así que
    # la fuente se resuelve en runtime contra system.columns y se puede fijar
    # con CONSULTA_DATOS_FUENTE_FOTO, que gana siempre:
    #
    #   tabla:<tabla>:<col_usuario>:<col_url>[:<col_fecha>]
    #   columna:<col_url>     ← una columna de passengers_w_data
    #
    # Si no se resuelve, el bloque queda en nil y el front lo dice.
    # ────────────────────────────────────────────────────────────────────
    FACIAL_RX  = /face|facial|rekognition|recognition|selfie|liveness|biometr/i
    URL_RX     = /url|photo|image|picture|foto|imagen/i
    # `photo_id` / `image_updated_at` matchean URL_RX pero no son la url. Se
    # descartan por sufijo para no terminar mostrando un id como si fuera foto.
    NO_URL_RX  = /(_id|_at|_cd|_count|_width|_height|_size)\z/i
    USER_COLS  = %w[passenger_id driver_id user_id].freeze
    FECHA_COLS = %w[created_at updated_at inserted_at taken_at _sdc_batched_at].freeze

    def foto_facial_por_usuario(ids)
      fuente = self.class.fuente_foto
      return nil unless fuente

      sql =
        if fuente[:tabla]
          fecha = fuente[:col_fecha]
          QueriesService.format(
            QueriesService::Q_CONSULTA_DATOS_FOTO_FACIAL,
            tabla:     fuente[:tabla],
            col_user:  fuente[:col_user],
            col_url:   fuente[:col_url],
            # Sin columna de fecha no se puede saber cuál es la última: se
            # ordena por la url para que al menos sea estable entre consultas,
            # y la fecha va vacía en vez de inventada.
            orden:     fecha || fuente[:col_url],
            fecha_sel: fecha ? "formatDateTime(toTimeZone(#{fecha}, 'America/Bogota'), '%Y-%m-%d %H:%i')" : "''",
            ids:       lista_ids(ids),
          )
        else
          QueriesService.format(
            QueriesService::Q_CONSULTA_DATOS_FOTO_FACIAL_PWD,
            col_url: fuente[:col_url],
            ids:     lista_ids(ids),
          )
        end

      ch.query(sql, timeout: 60).each_with_object({}) do |f, acc|
        url = presencia(f["url"])
        next unless url

        acc[f["user_id"].to_s] = { "url" => url, "fecha" => presencia(f["fecha"]) }
      end
    end

    def descripcion_fuente_foto
      f = self.class.fuente_foto
      return nil unless f

      f[:tabla] ? "#{f[:tabla]}.#{f[:col_url]}" : "passengers_w_data.#{f[:col_url]}"
    end

    # Memoizada. Nunca cachea el fallo: si la detección no encuentra nada, el
    # próximo intento vuelve a preguntar.
    def self.fuente_foto
      @fuente_foto ||= fuente_foto_env || detectar_fuente_foto
    end

    def self.fuente_foto_env
      crudo = ENV["CONSULTA_DATOS_FUENTE_FOTO"].to_s.strip
      return nil if crudo.empty?

      modo, *partes = crudo.split(":").map(&:strip)
      ok = ->(s) { s.to_s.match?(IDENTIFICADOR_SQL) }

      fuente =
        case modo
        when "tabla"
          tabla, col_user, col_url, col_fecha = partes
          if ok[tabla] && ok[col_user] && ok[col_url] && (col_fecha.nil? || ok[col_fecha])
            { tabla: tabla, col_user: col_user, col_url: col_url, col_fecha: col_fecha }
          end
        when "columna"
          { col_url: partes[0] } if ok[partes[0]]
        end

      Rails.logger.warn("[ConsultaDatos] CONSULTA_DATOS_FUENTE_FOTO mal formado, se ignora: #{crudo}") unless fuente
      fuente
    end

    # Busca la fuente de la foto facial en el esquema: primero una tabla cuyo
    # nombre hable de reconocimiento facial y que tenga a quién y una url;
    # si no hay, una columna de passengers_w_data que cumpla lo mismo.
    def self.detectar_fuente_foto
      cols = ClickhouseClient.query(<<~SQL, timeout: 30)
        SELECT table, name
        FROM system.columns
        WHERE database = 'picapmongoprod'
          AND (match(table, '(?i)face|facial|rekognition|recognition|selfie|liveness|biometr')
               OR table = 'passengers_w_data')
        ORDER BY table, position
      SQL

      por_tabla = cols.group_by { |c| c["table"].to_s }
                      .transform_values { |v| v.map { |c| c["name"].to_s }.select { |n| n.match?(IDENTIFICADOR_SQL) } }

      fuente = detectar_tabla_foto(por_tabla) || detectar_columna_foto(por_tabla["passengers_w_data"] || [])
      if fuente
        Rails.logger.info("[ConsultaDatos] fuente de foto facial detectada: #{fuente.inspect}")
      else
        Rails.logger.warn("[ConsultaDatos] no se pudo ubicar la foto de reconocimiento facial en el esquema. " \
                          "Fijala con CONSULTA_DATOS_FUENTE_FOTO.")
      end
      fuente
    rescue => e
      Rails.logger.warn("[ConsultaDatos] falló la detección de la foto facial: #{e.class}: #{e.message}")
      nil
    end

    def self.detectar_tabla_foto(por_tabla)
      candidatas = por_tabla.reject { |t, _| t == "passengers_w_data" }
                            .select { |t, _| t.match?(FACIAL_RX) }

      candidatas.each do |tabla, nombres|
        col_user = USER_COLS.find { |c| nombres.any? { |n| n.downcase == c } }
        col_url  = col_url_entre(nombres)
        next unless col_user && col_url

        # Se devuelven los nombres TAL CUAL están en el esquema: ClickHouse
        # distingue mayúsculas en los identificadores.
        return {
          tabla:     tabla,
          col_user:  nombres.find { |n| n.downcase == col_user },
          col_url:   col_url,
          col_fecha: FECHA_COLS.filter_map { |c| nombres.find { |n| n.downcase == c } }.first,
        }
      end

      nil
    end

    def self.detectar_columna_foto(nombres)
      # `rekognition_metadata` queda afuera solo: es el JSON del OCR
      # (fiscal_number y compañía), no una url de foto.
      col = col_url_entre(nombres.select { |n| n.match?(FACIAL_RX) })
      col ? { col_url: col } : nil
    end

    # La columna que más parece una url de foto. Se prefiere la que dice `url`
    # explícitamente antes que un `..._photo` genérico.
    def self.col_url_entre(nombres)
      candidatas = nombres.reject { |n| n.match?(NO_URL_RX) }
      candidatas.find { |n| n.match?(/url/i) } || candidatas.find { |n| n.match?(URL_RX) }
    end

    def presencia(v)
      s = v.to_s.strip
      s.empty? || s == "null" ? nil : s
    end

    # Lista de ids lista para pegar dentro de un IN (…).
    def lista_ids(ids)
      ids.map { |i| "'#{esc(i)}'" }.join(", ")
    end

    # v3.3.170 (incidente 2026-10-01): esta función tenía su propia versión del
    # escape — `gsub("'", "''")` — que es exactamente la que el incidente probó
    # insuficiente en ClickHouse: un `\'` en la entrada reabre la inyección.
    # Había SEIS copias distintas repartidas por los controllers y arreglar una
    # no arreglaba las otras. Ahora todas delegan en el único escape auditado.
    def esc(valor) = QueriesService.lit(valor)
  end
end
