module Api
  # ════════════════════════════════════════════════════════════════════════
  # CONDUCTA INAPROPIADA (acoso / lenguaje abusivo en chats)
  # Lee la tabla `dashboard_conducta_inapropiada` que escribe el batch
  # (fraud_bot / ch_writer.py). El portal NO clasifica con IA; solo muestra,
  # filtra y exporta lo ya clasificado. Roles: admin / monitoreo / sac.
  #
  # Sí escribe, en cambio, la REVISIÓN del analista (Sin Novedad / Con Novedad)
  # en `dashboard_conducta_revisiones` — ver Conducta::Revisiones. De ahí salen
  # la lista blanca/negra y el silencio a los 3 "Sin Novedad" seguidos.
  #
  # Expulsados: un sujeto ya expulsado (`passengers.expelled`) no es accionable
  # —la sanción ya está aplicada— y solo hacía ruido en la bandeja. Por defecto
  # no se trae; `ver_expulsados=1` los muestra para auditar el histórico.
  #
  # Fechas: la fila trae `run_date` (día del último mensaje del chat), pero los
  # viajes que el batch adjunta como evidencia pueden ser de meses anteriores.
  # Por eso cada booking se resuelve contra `bookings.created_at` y, por
  # defecto, solo se muestran los viajes DENTRO del rango consultado.
  # ════════════════════════════════════════════════════════════════════════
  class ConductaInapropiadaController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_conducta

    ROLES_PERMITIDOS = %w[admin monitoreo sac it_tech].freeze

    # Chunk para el IN de bookings (mismo criterio que Pibox: no reventar
    # max_query_size de ClickHouse) y tope de ids a resolver por request.
    BATCH_BOOKINGS = 500
    MAX_BOOKINGS   = 5_000

    # Mismo criterio para el IN de sujetos al resolver quién está expulsado.
    BATCH_SUJETOS = 500
    MAX_SUJETOS   = 5_000

    # GET /api/conducta_inapropiada/cargar
    def cargar
      res = cargar_filas

      render json: limpiar({
        ok:              true,
        fecha_desde:     desde_param,
        fecha_hasta:     hasta_param,
        filas:           res[:filas],
        total:           res[:filas].size,
        estadisticas:    resumen(res[:filas]).merge(
          silenciados:          res[:ocultos_silenciados],
          expulsados:           res[:ocultos_expulsados],
          fuera_de_rango:       res[:ocultos_fuera_rango],
          viajes_fuera_rango:   res[:viajes_fuera_rango],
        ),
        revisiones_disponibles: res[:revisiones_disponibles],
        umbral_silencio:        Conducta::Revisiones::UMBRAL_SILENCIO,
      })
    rescue => e
      Rails.logger.error("[ConductaInapropiadaController#cargar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render json: { ok: false, error: mensaje_error(e) }, status: :internal_server_error
    end

    # GET /api/conducta_inapropiada/estadisticas
    def estadisticas
      sql = QueriesService.format(
        QueriesService::Q_CONDUCTA_STATS,
        fecha_desde:         desde_param,
        fecha_hasta:         hasta_param,
        filtros_adicionales: build_filtros.join("\n          "),
      )
      rows = ch.query(sql, timeout: 120)

      render json: limpiar({
        ok:          true,
        fecha_desde: desde_param,
        fecha_hasta: hasta_param,
        tops:        rows.group_by { |r| r["grupo"] },
      })
    rescue => e
      Rails.logger.error("[ConductaInapropiadaController#estadisticas] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_error(e) }, status: :internal_server_error
    end

    # GET /api/conducta_inapropiada/historico?meses=3|6|12
    # Tendencias de los gráficos del módulo, por mes y SIN el rango de fechas de
    # arriba (cada gráfico tiene su propio filtro de 3/6/12 meses):
    #   revisiones → Con / Sin Novedad por mes del caso (run_date), de
    #                dashboard_conducta_revisiones.
    #   categorias → casos Acoso/Sexual y Lenguaje abusivo por mes, de
    #                dashboard_conducta_inapropiada.
    def historico
      lista = ultimos_meses(meses_param)
      desde = "#{lista.first}-01"
      hasta = Date.today.strftime("%Y-%m-%d")

      historial = Conducta::Revisiones.historial
      revs = Array(historial).select { |r| r["run_date"].to_s >= desde }
                             .group_by { |r| r["run_date"].to_s[0, 7] }

      cats = ch.query(<<~SQL, timeout: 60).index_by { |r| r["mes"].to_s }
        SELECT substring(toString(run_date), 1, 7)            AS mes,
               countIf(classification = 'PROSTITUTION_FRAUD') AS acoso_sexual,
               countIf(classification = 'ABUSIVE_LANGUAGE')   AS lenguaje_abusivo
        FROM picapmongoprod.dashboard_conducta_inapropiada FINAL
        WHERE run_date BETWEEN '#{desde}' AND '#{hasta}'
        GROUP BY mes
      SQL

      render json: limpiar({
        ok:                     true,
        meses:                  lista.size,
        desde:                  desde,
        hasta:                  hasta,
        revisiones_disponibles: !historial.nil?,
        revisiones: lista.map { |mes|
          g = revs[mes] || []
          { mes: mes,
            con_novedad: g.count { |r| r["resultado"] == "con_novedad" },
            sin_novedad: g.count { |r| r["resultado"] == "sin_novedad" } }
        },
        categorias: lista.map { |mes|
          r = cats[mes] || {}
          { mes: mes, acoso_sexual: r["acoso_sexual"].to_i, lenguaje_abusivo: r["lenguaje_abusivo"].to_i }
        },
      })
    rescue => e
      Rails.logger.error("[ConductaInapropiadaController#historico] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_error(e) }, status: :internal_server_error
    end

    # POST /api/conducta_inapropiada/marcar
    # { subject_type, subject_id, run_date, resultado: sin_novedad|con_novedad,
    #   subject_name?, ciudad?, clasificacion?, nota? }
    #
    # Re-marcar el MISMO caso (mismo sujeto + mismo run_date) sobrescribe: no
    # se puede llegar a 3 "Sin Novedad" haciendo clic tres veces en la misma fila.
    def marcar
      tipo = params[:subject_type].to_s.strip
      id   = params[:subject_id].to_s.strip
      dia  = params[:run_date].to_s.strip
      resu = params[:resultado].to_s.strip

      return error_param("Tipo de sujeto inválido")   unless Conducta::Revisiones::SUBJECT_TYPES.include?(tipo)
      return error_param("ID de sujeto inválido")     if id.empty? || id.length > 64
      return error_param("Fecha inválida")            unless dia.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      return error_param("Resultado inválido")        unless Conducta::Revisiones::RESULTADOS.include?(resu)

      Conducta::Revisiones.registrar(
        subject_type:  tipo,
        subject_id:    id,
        run_date:      dia,
        resultado:     resu,
        usuario:       current_usuario.to_s,
        subject_name:  params[:subject_name].to_s[0, 200],
        ciudad:        params[:ciudad].to_s[0, 100],
        clasificacion: params[:clasificacion].to_s[0, 60],
        nota:          params[:nota].to_s[0, 1000],
      )

      audit!(
        tipo: "button", modulo: "conducta_inapropiada",
        accion: "marcó #{resu} · #{tipo} #{id} (#{dia})",
        detalles: { subject_type: tipo, subject_id: id, run_date: dia, resultado: resu },
      )

      resumen_sujeto = Conducta::Revisiones.resumen_por_sujeto[Conducta::Revisiones.clave(tipo, id)] || {}
      render json: limpiar({
        ok:                true,
        resultado:         resu,
        sin_novedad:       resumen_sujeto[:sin_novedad].to_i,
        con_novedad:       resumen_sujeto[:con_novedad].to_i,
        racha_sin_novedad: resumen_sujeto[:racha_sin_novedad].to_i,
        silenciado:        !!resumen_sujeto[:silenciado],
        umbral_silencio:   Conducta::Revisiones::UMBRAL_SILENCIO,
      })
    rescue => e
      Rails.logger.error("[ConductaInapropiadaController#marcar] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_error_revisiones(e) }, status: :internal_server_error
    end

    # GET /api/conducta_inapropiada/listas — lista blanca / lista negra.
    def listas
      rows   = Conducta::Revisiones.historial
      listas = Conducta::Revisiones.listas(Conducta::Revisiones.resumen_por_sujeto(rows))

      render json: limpiar({
        ok:              true,
        disponible:      !rows.nil?,
        blanca:          listas[:blanca],
        negra:           listas[:negra],
        umbral_silencio: Conducta::Revisiones::UMBRAL_SILENCIO,
      })
    rescue => e
      Rails.logger.error("[ConductaInapropiadaController#listas] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_error_revisiones(e) }, status: :internal_server_error
    end

    # GET /api/conducta_inapropiada/export — Excel (1 hoja con el detalle filtrado)
    def export
      res   = cargar_filas
      filas = res[:filas]

      xlsx = ExcelExportService.build("conducta_inapropiada") do |x|
        x.add_sheet("Conducta Inapropiada") do |s|
          s.banner("Conducta Inapropiada — Chats",
                   "#{desde_param} → #{hasta_param}  ·  Registros: #{filas.size}", 16)
          s.headers([
            "Fecha", "Tipo de Usuario", "Tipo", "ID Sujeto", "Nombre", "Expulsado", "Clasificación",
            "Confianza", "Motivo", "QA", "Mensajes", "Servicios", "Ciudad", "Revisión",
            "Sin Novedad (racha)", "Booking IDs sospechosos", "Mensajes sospechosos",
          ])
          filas.each do |f|
            s.data_row(
              [
                f["run_date"].to_s, tipo_usuario_es(f["subject_type"]),
                tipo_es(f["subject_type"]), f["subject_id"],
                f["subject_name"], (f["expulsado"] ? "Sí" : "No"),
                clasif_es(f["classification"]),
                (f["confidence"].to_f).round(2), f["reason"], f["qa_tag"],
                f["total_messages"].to_i, f["servicios"].to_i, f["ciudad"],
                revision_es(f["revision"]), f["racha_sin_novedad"].to_i,
                booking_ids_con_fecha(f), f["suspicious_messages"],
              ],
              right_align: [8, 11, 12, 15],
            )
          end
          s.finalize(freeze_row: 5)
        end
      end

      send_xlsx(xlsx)
    rescue => e
      Rails.logger.error("[ConductaInapropiadaController#export] #{e.class}: #{e.message}")
      render json: { ok: false, error: mensaje_error(e) }, status: :internal_server_error
    end

    private

    def validar_rol_conducta
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)

      render json: {
        ok:    false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    def error_param(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    # ── Carga + enriquecimiento ─────────────────────────────────────────────
    # Compartido por #cargar y #export para que el Excel salga EXACTAMENTE con
    # lo que el analista está viendo en pantalla (mismos filtros, mismo silencio).
    def cargar_filas
      sql = QueriesService.format(
        QueriesService::Q_CONDUCTA_INAPROPIADA,
        fecha_desde:         desde_param,
        fecha_hasta:         hasta_param,
        filtros_adicionales: build_filtros.join("\n      "),
      )
      filas = ch.query(sql, timeout: 120)

      historial = Conducta::Revisiones.historial
      resumen   = Conducta::Revisiones.resumen_por_sujeto(historial)
      fechas    = fechas_de_bookings(filas)
      expulsion = expulsados_de(filas)

      ocultos_silenciados = 0
      ocultos_expulsados  = 0
      ocultos_fuera_rango = 0
      viajes_fuera_rango  = 0

      filas = filas.filter_map do |f|
        anotar_revision!(f, resumen)
        f["expulsado"] = !!expulsion[f["subject_id"].to_s]
        fuera = anotar_bookings!(f, fechas)
        viajes_fuera_rango += fuera

        # El sujeto ya está expulsado: la sanción está aplicada y la alerta no
        # deja nada que hacer. Se descarta antes que el silencio para que un
        # expulsado no se cuente además como silenciado.
        if f["expulsado"] && !ver_expulsados?
          ocultos_expulsados += 1
          next nil
        end
        if f["silenciado"] && !ver_silenciados?
          ocultos_silenciados += 1
          next nil
        end
        # Fila cuyos viajes de evidencia son TODOS de fuera del rango filtrado:
        # es la que hacía que "filtrar julio" abriera un servicio de junio.
        if !incluir_fuera_rango? && f["_sin_viajes_en_rango"]
          ocultos_fuera_rango += 1
          next nil
        end
        f.except("_sin_viajes_en_rango")
      end

      {
        filas:                  filas,
        ocultos_silenciados:    ocultos_silenciados,
        ocultos_expulsados:     ocultos_expulsados,
        ocultos_fuera_rango:    ocultos_fuera_rango,
        viajes_fuera_rango:     viajes_fuera_rango,
        revisiones_disponibles: !historial.nil?,
      }
    end

    # 3, 6 o 12 (por defecto 6) — el filtro de los gráficos históricos.
    def meses_param
      m = params[:meses].to_i
      [3, 6, 12].include?(m) ? m : 6
    end

    # ["2026-04", …, "2026-09"]: los últimos n meses, el actual incluido.
    def ultimos_meses(n)
      hoy = Date.today
      (0...n).map { |i| (hoy << (n - 1 - i)).strftime("%Y-%m") }
    end

    def ver_silenciados?     = %w[1 true].include?(params[:ver_silenciados].to_s)
    def ver_expulsados?      = %w[1 true].include?(params[:ver_expulsados].to_s)
    def incluir_fuera_rango? = %w[1 true].include?(params[:incluir_fuera_rango].to_s)

    # Marca de revisión del caso + acumulado del sujeto (racha y silencio).
    def anotar_revision!(f, resumen)
      r = resumen[Conducta::Revisiones.clave(f["subject_type"], f["subject_id"])]
      rev = r && r[:por_fecha][f["run_date"].to_s]

      f["revision"]          = rev ? rev[:resultado] : ""
      f["revision_usuario"]  = rev ? rev[:usuario]   : ""
      f["revision_nota"]     = rev ? rev[:nota]      : ""
      f["sin_novedad"]       = r ? r[:sin_novedad].to_i       : 0
      f["con_novedad"]       = r ? r[:con_novedad].to_i       : 0
      f["racha_sin_novedad"] = r ? r[:racha_sin_novedad].to_i : 0
      f["silenciado"]        = r ? !!r[:silenciado] : false
    end

    # Adjunta la fecha de creación de cada viaje sospechoso y separa los que
    # caen fuera del rango consultado. Devuelve cuántos quedaron fuera.
    #
    # Un booking cuya fecha NO se pudo resolver NUNCA se descarta: sin dato no
    # se puede afirmar que esté fuera del rango.
    def anotar_bookings!(f, fechas)
      ids = parse_json_array(f["suspicious_booking_ids"])
      if ids.empty?
        f["viajes"]                  = []
        f["viajes_fuera_rango"]      = 0
        f["_sin_viajes_en_rango"]    = false
        return 0
      end

      desde = desde_param
      hasta = hasta_param
      viajes = ids.map do |id|
        fecha     = fechas[id.to_s].to_s
        en_rango  = fecha.empty? ? true : (fecha >= desde && fecha <= hasta)
        { "booking_id" => id.to_s, "fecha" => fecha, "en_rango" => en_rango }
      end

      dentro = viajes.select { |v| v["en_rango"] }
      fuera  = viajes.size - dentro.size

      f["viajes"]               = incluir_fuera_rango? ? viajes : dentro
      f["viajes_fuera_rango"]   = fuera
      f["_sin_viajes_en_rango"] = dentro.empty?
      # "Serv." pasa a ser los viajes que realmente quedan visibles, para que el
      # número de la columna cuadre con la lista que se despliega debajo.
      f["servicios"]            = f["viajes"].size
      # La evidencia se guarda como "<booking_id>:<mensaje>": si el viaje se
      # ocultó por ser de otro mes, su mensaje tampoco puede seguir mostrándose.
      ocultar_evidencia_de!(f, viajes.reject { |v| v["en_rango"] }) unless incluir_fuera_rango?
      fuera
    end

    def ocultar_evidencia_de!(f, viajes_fuera)
      return if viajes_fuera.empty?

      ids = viajes_fuera.map { |v| v["booking_id"].to_s }
      msgs = parse_json_array(f["suspicious_messages"]).reject do |m|
        i = m.to_s.index(":")
        i && i.positive? && ids.include?(m.to_s[0...i])
      end
      f["suspicious_messages"] = msgs.to_json
    end

    # { booking_id => 'YYYY-MM-DD' } resolviendo contra bookings.created_at.
    # Best-effort: si falla o hay demasiados ids, devuelve lo que alcanzó y el
    # filtro por fecha simplemente no descarta nada.
    def fechas_de_bookings(filas)
      ids = filas.flat_map { |f| parse_json_array(f["suspicious_booking_ids"]) }
                 .map(&:to_s).reject(&:empty?).uniq
      return {} if ids.empty?

      if ids.size > MAX_BOOKINGS
        Rails.logger.warn("[ConductaInapropiada] #{ids.size} bookings a resolver (> #{MAX_BOOKINGS}): se resuelven los primeros")
        ids = ids.first(MAX_BOOKINGS)
      end

      out = {}
      ids.each_slice(BATCH_BOOKINGS) do |chunk|
        lista = chunk.map { |i| "'#{esc(i)}'" }.join(",")
        ch.query(<<~SQL, timeout: 60).each { |r| out[r["bid"].to_s] = r["fecha"].to_s }
          SELECT toString(_id)                     AS bid,
                 toString(toDate(min(created_at))) AS fecha
          FROM picapmongoprod.bookings
          WHERE toString(_id) IN (#{lista})
          GROUP BY _id
        SQL
      end
      out
    rescue => e
      Rails.logger.warn("[ConductaInapropiada] no se pudieron resolver fechas de bookings: #{e.class}: #{e.message}")
      {}
    end

    # { subject_id => true } con los sujetos que hoy figuran expulsados.
    #
    # `expelled` llega replicado desde Mongo y puede venir como Bool, UInt8 o
    # String ('true'/'false'), por eso se normaliza contra toString(). Se toma la
    # ÚLTIMA versión de la fila (argMax por _sdc_batched_at, el mismo criterio de
    # dedup que usa el resto del portal): una expulsión revertida no puede seguir
    # ocultando al usuario.
    #
    # Best-effort igual que fechas_de_bookings: si la consulta falla se devuelve
    # {} y no se oculta a nadie. Fallar acá no puede dejar la bandeja vacía.
    def expulsados_de(filas)
      ids = filas.map { |f| f["subject_id"].to_s }.reject(&:empty?).uniq
      return {} if ids.empty?

      if ids.size > MAX_SUJETOS
        Rails.logger.warn("[ConductaInapropiada] #{ids.size} sujetos a resolver (> #{MAX_SUJETOS}): se resuelven los primeros")
        ids = ids.first(MAX_SUJETOS)
      end

      out = {}
      ids.each_slice(BATCH_SUJETOS) do |chunk|
        lista = chunk.map { |i| "'#{esc(i)}'" }.join(",")
        ch.query(<<~SQL, timeout: 60).each { |r| out[r["sid"].to_s] = r["expulsado"].to_i == 1 }
          SELECT toString(_id) AS sid,
                 argMax(if(lower(toString(expelled)) IN ('true', '1', 't'), 1, 0),
                        _sdc_batched_at) AS expulsado
          FROM picapmongoprod.passengers
          WHERE toString(_id) IN (#{lista})
          GROUP BY _id
        SQL
      end
      out
    rescue => e
      Rails.logger.warn("[ConductaInapropiada] no se pudo resolver expulsados: #{e.class}: #{e.message}")
      {}
    end

    def parse_json_array(js)
      arr = JSON.parse(js.to_s.empty? ? "[]" : js.to_s)
      arr.is_a?(Array) ? arr.compact.reject { |v| v.to_s.empty? } : []
    rescue JSON::ParserError
      []
    end

    # Fragmentos WHERE extra (cada uno inicia con AND). Compartido cargar/estadisticas/export.
    def build_filtros
      filtros = []

      tipo = params[:subject_type].to_s.strip.downcase
      filtros << "AND subject_type = '#{esc(tipo)}'" if %w[passenger driver passenger_to_driver driver_to_passenger].include?(tipo)

      clasif = params[:classification].to_s.strip.upcase
      if %w[PROSTITUTION_FRAUD ABUSIVE_LANGUAGE SAFE_USER].include?(clasif)
        filtros << "AND classification = '#{esc(clasif)}'"
      elsif params[:solo_flagged].to_s == "1" || params[:solo_flagged].to_s == "true"
        filtros << "AND classification != 'SAFE_USER'"
      end

      ciudad = params[:ciudad].to_s.strip
      filtros << "AND lower(ciudad) LIKE '%#{esc(ciudad.downcase)}%'" unless ciudad.empty?

      q = params[:q].to_s.strip
      unless q.empty?
        e = esc(q)
        filtros << "AND (subject_id = '#{e}' OR lower(subject_name) LIKE '%#{esc(q.downcase)}%' " \
                   "OR position(suspicious_booking_ids, '#{e}') > 0)"
      end

      filtros
    end

    # v3.3.170 (incidente 2026-10-01): esta función tenía su propia versión del
    # escape — `gsub("'", "''")` — que es exactamente la que el incidente probó
    # insuficiente en ClickHouse: un `\'` en la entrada reabre la inyección.
    # Había SEIS copias distintas repartidas por los controllers y arreglar una
    # no arreglaba las otras. Ahora todas delegan en el único escape auditado.
    def esc(valor) = QueriesService.lit(valor)

    # KPIs de resumen sobre las filas ya cargadas.
    def resumen(filas)
      flagged = filas.reject { |r| r["classification"] == "SAFE_USER" }
      {
        total:              filas.size,
        flagged:            flagged.size,
        prostitution_fraud: filas.count { |r| r["classification"] == "PROSTITUTION_FRAUD" },
        abusive_language:   filas.count { |r| r["classification"] == "ABUSIVE_LANGUAGE" },
        safe_user:          filas.count { |r| r["classification"] == "SAFE_USER" },
        pasajeros:          filas.count { |r| r["subject_type"] == "passenger" },
        conductores:        filas.count { |r| r["subject_type"] == "driver" },
        acoso_conductor:    filas.count { |r| r["subject_type"] == "passenger_to_driver" },
        acoso_pasajero:     filas.count { |r| r["subject_type"] == "driver_to_passenger" },
        sin_revisar:        filas.count { |r| r["revision"].to_s.empty? },
        revisados_sin_nov:  filas.count { |r| r["revision"] == "sin_novedad" },
        revisados_con_nov:  filas.count { |r| r["revision"] == "con_novedad" },
      }
    end

    # "id (2026-07-27)" por viaje — en el Excel la fecha del servicio va al lado
    # del id, que es justo el dato que obligaba a abrir el portal uno por uno.
    def booking_ids_con_fecha(f)
      Array(f["viajes"]).map { |v|
        v["fecha"].to_s.empty? ? v["booking_id"].to_s : "#{v['booking_id']} (#{v['fecha']})"
      }.join(", ")
    end

    def revision_es(r)
      { "sin_novedad" => "Sin Novedad", "con_novedad" => "Con Novedad" }[r.to_s] || "Sin revisar"
    end

    def clasif_es(c)
      {
        "PROSTITUTION_FRAUD" => "Acoso/Sexual",
        "ABUSIVE_LANGUAGE"   => "Lenguaje abusivo",
        "SAFE_USER"          => "Sin novedad",
      }[c.to_s] || c.to_s
    end

    # Tipo de usuario MARCADO (el sujeto). Se deriva del subject_type.
    def tipo_usuario_es(t)
      %w[driver driver_to_passenger].include?(t.to_s) ? "Piloto" : "Pasajero"
    end

    def tipo_es(t)
      {
        "passenger"           => "Pasajero",
        "driver"              => "Conductor",
        "passenger_to_driver" => "Acoso a conductor",
        "driver_to_passenger" => "Acoso a pasajero",
      }[t.to_s] || t.to_s
    end

    # Si la tabla aún no existe (batch nunca corrió / falta el DDL), dar un hint claro.
    def mensaje_error(e)
      msg = e.message.to_s
      if msg.include?("dashboard_conducta_inapropiada") || msg.downcase.include?("doesn't exist") ||
         msg.downcase.include?("unknown table")
        return "La tabla 'dashboard_conducta_inapropiada' aún no existe o está vacía. " \
               "Corré el DDL (db/clickhouse/dashboard_conducta_inapropiada.sql) y el batch fraud_bot con --write-ch."
      end
      ApplicationController.error_publico(e)
    end

    def mensaje_error_revisiones(e)
      msg = e.message.to_s
      if msg.include?("dashboard_conducta_revisiones") || msg.downcase.include?("doesn't exist") ||
         msg.downcase.include?("unknown table")
        return "Falta la tabla 'dashboard_conducta_revisiones' en ClickHouse. " \
               "Corré db/clickhouse/dashboard_conducta_revisiones.sql (lo hace Fernando si el portal no tiene CREATE)."
      end
      ApplicationController.error_publico(e)
    end
  end
end
