# app/services/gamification/datos.rb — de ClickHouse a Metricas.
#
# Corre db/gamification/01..06 ANCLADOS a una fecha de corte: now()/today() se
# reemplazan por esa fecha (las consultas traen `AND created_at <= now()` en cada
# ventana, así que quedan acotadas por los dos lados) y arma las Metricas que consume
# Gamification::Engine — port de `score/io.py::cargar_datos` del repo Gamification_SU,
# sólo que las filas vienen del cliente (JSONCompact) y no de CSV.
require "date"

module Gamification
  module Datos
    SQL_DIR = Rails.root.join("db", "gamification")
    # archivo → clave de tabla (02, 05 y 06 son las tres fuentes de eventos)
    EXTRACCION = [["01_pilotos.sql", :pilotos], ["02_eventos.sql", :eventos], ["03_recaudos.sql", :recaudos],
                  ["04_documentos.sql", :documentos], ["05_suspensiones.sql", :eventos], ["06_conducta.sql", :eventos]].freeze
    TIMEOUT = 900

    CAMPOS_INT = %w[dias_antiguedad n_finalizados n_cancel_piloto n_cancel_pasajero n_cancel_plataforma n_otros_atribuibles
                    n_sin_novedad_a_tiempo n_alto_valor n_alto_valor_ok n_res_cumplidas n_res_incumplidas_atrib
                    n_res_cancel_atrib n_res_no_atrib vc_n_cancel_piloto vc_n_finalizados vc_n_otros_atribuibles
                    vc_n_no_atribuibles vn_n_finalizados vn_n_sin_novedad_a_tiempo n_calificados suma_calificaciones].freeze
    CAMPOS_CERO = %w[n_finalizados n_cancel_piloto n_cancel_pasajero n_cancel_plataforma n_otros_atribuibles].freeze

    module_function

    # now()/today() → la fecha de corte (fin del día, hora Colombia). Y sin el FORMAT
    # final: el cliente del portal pide JSONCompact por su cuenta.
    def anclar(sql, corte)
      hasta = "toDateTime('#{corte.iso8601} 23:59:59', 'America/Bogota')"
      sql.gsub(/\bnow\(\)/, hasta).gsub(/\btoday\(\)/, "toDate('#{corte.iso8601}')")
         .sub(/\bFORMAT\s+\w+\s*\z/i, "")
    end

    # Las mismas seis consultas, pero sólo para UN piloto: se inyecta el filtro en cada
    # lectura de bookings (universo de pilotos) y en la tabla de conducta. Es lo que hace
    # viable el historial mensual (un corte por mes en segundos, no en minutos).
    def filtrar_piloto(sql, piloto_id)
      raise ArgumentError, "piloto_id inválido" unless piloto_id.to_s.match?(/\A[0-9a-fA-F]{24}\z/)
      sql.gsub(/FROM picapmongoprod\.bookings(\s+)WHERE /) { "FROM picapmongoprod.bookings#{Regexp.last_match(1)}WHERE toString(driver_id) = '#{piloto_id}' AND " }
         .sub("WHERE sujeto_rol = 'Piloto'", "WHERE subject_id = '#{piloto_id}' AND sujeto_rol = 'Piloto'")
    end

    # Devuelve { pilotos: [...], eventos: [...], recaudos: [...], documentos: [...] } con las
    # filas crudas, y va llamando `log` con el avance (para el job asíncrono).
    def extraer(corte, log: nil, piloto_id: nil)
      tablas = { pilotos: [], eventos: [], recaudos: [], documentos: [] }
      EXTRACCION.each do |archivo, clave|
        t0 = Time.now
        sql = anclar(File.read(SQL_DIR.join(archivo), encoding: "utf-8"), corte)
        sql = filtrar_piloto(sql, piloto_id) if piloto_id
        filas = ClickhouseClient.query(sql, timeout: TIMEOUT)
        tablas[clave].concat(filas)
        log&.call("#{archivo}: #{filas.size} filas en #{(Time.now - t0).round(1)}s")
      end
      tablas
    end

    # ── conversiones (mismas reglas que io.py) ──
    def vacio?(v)
      v.nil? || (v.is_a?(String) && ["", "\\N", "NULL", "null", "nan"].include?(v.strip))
    end

    def int(v)
      vacio?(v) ? nil : Float(v.to_s).to_i
    rescue ArgumentError
      nil
    end

    def flt(v)
      vacio?(v) ? nil : Float(v.to_s)
    rescue ArgumentError
      nil
    end

    def fecha_opc(v)
      s = v.to_s.strip
      return nil if vacio?(v) || s.start_with?("1970-01-01")
      Date.strptime(s[0, 10], "%Y-%m-%d")
    rescue ArgumentError
      nil
    end

    def dt(v)
      s = v.to_s.strip
      return nil if vacio?(v)
      s.length > 10 ? Time.strptime(s[0, 19], "%Y-%m-%d %H:%M:%S") : Time.strptime(s, "%Y-%m-%d")
    rescue ArgumentError
      nil
    end

    def verdadero?(v)
      %w[1 true True].include?(v.to_s.strip)
    end

    # ── armado de Metricas ──
    def construir(tablas)
      eventos = Hash.new { |h, k| h[k] = [] }
      flags = Hash.new { |h, k| h[k] = [] }
      con_historial = {}
      tablas[:eventos].each do |r|
        tipo = r["tipo_evento"].to_s
        raise "tipo_evento desconocido: #{tipo}" unless Engine::EVENTOS.include?(tipo)
        sev = r["severidad"].to_s.strip
        ev = Engine::Evento.new(tipo, fecha_opc(r["fecha"]), verdadero?(r["activo"]), sev.empty? ? nil : sev.to_f, r["subtipo"].to_s.strip)
        origen = r["origen"].to_s.strip
        if origen == "flag"
          flags[r["piloto_id"].to_s] << ev
        else
          eventos[r["piloto_id"].to_s] << ev
          con_historial[[r["piloto_id"].to_s, tipo]] = true if origen == "historial"
        end
      end
      # el flag sin fecha se descarta si hay historial fechado del mismo tipo
      flags.each { |pid, evs| evs.each { |ev| eventos[pid] << ev unless con_historial[[pid, ev.tipo]] } }

      recaudos = Hash.new { |h, k| h[k] = [] }
      tablas[:recaudos].each do |r|
        recaudos[r["piloto_id"].to_s] << Engine::Recaudo.new(dt(r["fecha_recaudo"]), dt(r["fecha_abono"]), flt(r["monto"]),
                                                             dt(r["fecha_saldado"]), r["booking_id"].to_s)
      end

      documentos = {}
      tablas[:documentos].each do |r|
        documentos[r["piloto_id"].to_s] = Engine::Documentos.new(
          licencia_estado: r["licencia_estado"].to_s.strip, licencia_vence: fecha_opc(r["licencia_vence"]),
          licencia_categorias: r["licencia_categorias"].to_s.strip, runt_driver_state: int(r["runt_driver_state"]),
          runt_mssg: r["runt_mssg"].to_s.strip, runt_consultado: fecha_opc(r["runt_consultado"]),
          policia_pendientes: int(r["policia_pendientes"]), policia_consultado: fecha_opc(r["policia_consultado"]),
          policia_recheck_nuevo: int(r["policia_recheck_nuevo"]), policia_recheck_fecha: fecha_opc(r["policia_recheck_fecha"]),
          soat_vence: fecha_opc(r["soat_vence"]), tecno_vence: fecha_opc(r["tecno_vence"]))
      end

      tablas[:pilotos].map do |r|
        pid = r["piloto_id"].to_s
        attrs = { piloto_id: pid, tipo: r["tipo"].to_s.strip.upcase, nombre: r["nombre"].to_s, caso: r["caso"].to_s.strip,
                  driver_id: r["driver_id"].to_s.strip, passenger_id: r["passenger_id"].to_s.strip,
                  activado_piloto: fecha_opc(r["activado_piloto"]), activado_pasajero: fecha_opc(r["activado_pasajero"]),
                  ultimo_servicio: fecha_opc(r["ultimo_servicio"]),
                  calif_gamification: flt(r["calif_gamification"]), calif_app: flt(r["calif_app"]),
                  gamif_puntos: flt(r["gamif_puntos"]), gamif_final: flt(r["gamif_final"]),
                  activacion_express: int(r["activacion_express"]) }
        CAMPOS_INT.each do |c|
          v = int(r[c])
          v = 0 if v.nil? && CAMPOS_CERO.include?(c)
          attrs[c.to_sym] = v
        end
        attrs[:eventos] = eventos.fetch(pid, [])
        attrs[:recaudos] = recaudos.fetch(pid, [])
        attrs[:documentos] = documentos[pid]
        attrs[:reglas_activas] = []
        Engine::Metricas.new(attrs)
      end
    end
  end
end
