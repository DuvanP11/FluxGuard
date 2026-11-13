# app/services/alertas_creacion/motor.rb
# Motor de reglas del submódulo "Alertas por Creación de Servicios".
#
# Corre cada regla registrada sobre cada servicio y devuelve 1 fila por servicio
# analizado (anotada con sus alertas) + estadísticas agregadas. Cada regla se
# envuelve en un rescue individual: una regla que falle no tumba a las demás.
#
# Escalabilidad: para agregar una regla nueva basta crear una subclase de
# ReglaBase y sumarla a REGLAS. El resto (tabla, filtros, KPIs, export) no cambia.
module AlertasCreacion
  class Motor
    REGLAS = [
      AlertasCreacion::ReglaMadrugada.new,
      AlertasCreacion::ReglaHorarioSede.new,
    ].freeze

    ESTADOS = { 4 => "Finalizado", 107 => "Completado", 108 => "Completado" }.freeze
    SEV_ORDEN = { "critica" => 4, "alta" => 3, "media" => 2, "informativa" => 1, "" => 0 }.freeze

    def self.analizar(servicios)
      filas = servicios.map { |s| fila_de(s) }
      { filas: filas, estadisticas: estadisticas(filas) }
    end

    def self.fila_de(servicio)
      alertas = REGLAS.filter_map do |regla|
        begin
          regla.evaluar(servicio)
        rescue => e
          Rails.logger.error("[AlertasCreacion::#{regla.codigo}] #{e.class}: #{e.message}")
          nil
        end
      end

      t     = parse_time(servicio["fecha_servicio"])
      tiene = alertas.any?
      sev   = alertas.map { |a| a[:severidad] }.max_by { |x| SEV_ORDEN[x.to_s] || 0 } || ""
      hs    = alertas.find { |a| a[:codigo] == "horario_sede" }

      {
        booking_id:        servicio["booking_id"].to_s,
        fecha_servicio:    servicio["fecha_servicio"].to_s,
        fecha:             t ? t.strftime("%Y-%m-%d") : servicio["fecha_servicio"].to_s[0, 10],
        mes:               t ? t.strftime("%Y-%m") : servicio["fecha_servicio"].to_s[0, 7],
        hora:              t ? t.strftime("%H:%M") : "",
        hora_min:          t ? (t.hour * 60 + t.min) : -1,
        hora_franja:       t ? format("%02d:00", t.hour) : "",
        pais:              servicio["pais"].to_s,
        pais_cd:           servicio["pais_cd"].to_s,
        ciudad:            servicio["ciudad"].to_s.presence || "Sin ciudad",
        coordenadas:       servicio["coordenadas"].to_s,
        valor_servicio:    servicio["valor_servicio"].to_f.round(2),
        moneda:            servicio["moneda"].to_s,
        cliente_nombre:    servicio["cliente_nombre"].to_s.presence || "N/A",
        sede_nombre:       servicio["sede_nombre"].to_s.presence || "N/A",
        modalidad:         modalidad_cv(servicio["cliente_nombre"]),
        sede_mod:          sede_con_modalidad(servicio["sede_nombre"], servicio["cliente_nombre"]),
        passenger_id:      servicio["passenger_id"].to_s,
        driver_id:         servicio["driver_id"].to_s,
        status_cd:         servicio["status_cd"].to_i,
        estado:            ESTADOS[servicio["status_cd"].to_i] || "Estado #{servicio['status_cd']}",
        tiene_alerta:      tiene,
        tipos:             alertas.map { |a| a[:tipo_alerta] },
        tipo_alerta:       tiene ? alertas.map { |a| a[:tipo_alerta] }.join(" + ") : "Sin alerta",
        descripcion:       tiene ? alertas.map { |a| a[:descripcion] }.join(" ") : "",
        horario_permitido: hs ? hs[:horario_permitido] : "—",
        hora_real:         t ? t.strftime("%H:%M") : "",
        resultado:         tiene ? alertas.map { |a| a[:resultado] }.join(" · ") : "OK",
        severidad:         sev,
        es_madrugada:      alertas.any? { |a| a[:codigo] == "madrugada" },
        es_fuera_horario:  alertas.any? { |a| a[:codigo] == "horario_sede" },
        alertas:           alertas,
      }
    end

    # Estadísticas agregadas sobre un conjunto de filas.
    def self.estadisticas(filas)
      total     = filas.size
      con_alert = filas.count { |f| f[:tiene_alerta] }
      madrugada = filas.count { |f| f[:es_madrugada] }
      horario   = filas.count { |f| f[:es_fuera_horario] }

      {
        total_servicios:    total,
        total_alertas:      con_alert,
        alertas_madrugada:  madrugada,
        alertas_horario:    horario,
        pct_alertas:        total.positive? ? (con_alert * 100.0 / total).round(1) : 0.0,
        top_clientes:       top(filas.select { |f| f[:tiene_alerta] }, :cliente_nombre),
        top_sedes:          top(filas.select { |f| f[:tiene_alerta] }, :sede_mod),
        por_pais:           conteo(filas, :pais),
        por_pais_alerta:    conteo(filas.select { |f| f[:tiene_alerta] }, :pais),
        por_fecha:          conteo(filas.select { |f| f[:tiene_alerta] }, :fecha),
        por_hora:           conteo(filas.select { |f| f[:tiene_alerta] }, :hora_franja),
        sedes_sin_horario:  sedes_sin_horario(filas),
        # ── Gráficos ──
        por_mes:            por_mes(filas),
        por_tipo_alerta:    por_tipo_alerta(filas),
        por_modalidad:      por_grupo(filas, :modalidad) { |v| v ? "CV #{v}" : "Otros clientes" },
        por_ciudad:         por_grupo(filas, :ciudad),
      }
    end

    # Tendencia mes a mes: servicios, con alerta y por regla.
    def self.por_mes(filas)
      filas.group_by { |f| f[:mes].to_s }.reject { |k, _| k.empty? }.sort.map do |mes, g|
        { mes: mes,
          total: g.size,
          alertas: g.count { |f| f[:tiene_alerta] },
          madrugada: g.count { |f| f[:es_madrugada] },
          horario: g.count { |f| f[:es_fuera_horario] } }
      end
    end

    # Una fila puede disparar las dos reglas, así que los porcentajes son sobre
    # los servicios con alerta y pueden sumar más de 100.
    def self.por_tipo_alerta(filas)
      con = filas.count { |f| f[:tiene_alerta] }
      REGLAS.map(&:tipo).map do |tipo|
        n = filas.count { |f| (f[:tipos] || []).include?(tipo) }
        { nombre: tipo, alertas: n, pct: con.positive? ? (n * 100.0 / con).round(1) : 0.0 }
      end
    end

    # Servicios y alertas por grupo, ordenado por alertas. `pct` es la parte de
    # las alertas totales que aporta el grupo; `tasa` es su % de servicios con
    # alerta.
    def self.por_grupo(filas, campo)
      con = filas.count { |f| f[:tiene_alerta] }
      filas.group_by { |f| block_given? ? yield(f[campo]) : f[campo].to_s }.map do |k, g|
        a = g.count { |f| f[:tiene_alerta] }
        { nombre: k.to_s.presence || "—", total: g.size, alertas: a,
          pct: con.positive? ? (a * 100.0 / con).round(1) : 0.0,
          tasa: g.size.positive? ? (a * 100.0 / g.size).round(1) : 0.0 }
      end.sort_by { |x| [-x[:alertas], -x[:total]] }
    end

    # Sedes CV cuyo horario no está en el maestro (brecha de cobertura).
    def self.sedes_sin_horario(filas)
      cv = filas.select { |f| f[:sede_nombre].to_s.downcase.match?(/cruz|cv|salud/) }
      cv.map { |f| f[:sede_nombre] }
        .reject { |n| HorariosCv.sede(n) }
        .uniq.size
    end

    def self.top(filas, campo, n = 10)
      conteo(filas, campo).first(n).map { |k, v| { nombre: k, total: v } }
    end

    def self.conteo(filas, campo)
      filas.each_with_object(Hash.new(0)) { |f, h| h[f[campo].to_s] += 1 unless f[campo].to_s.empty? }
           .sort_by { |_k, v| -v }
    end

    def self.parse_time(v)
      v.is_a?(Time) ? v : Time.parse(v.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    # Modalidad Cruz Verde a partir del nombre del cliente. Se detecta por
    # substring (no por igualdad exacta) para tolerar acentos/encoding de
    # "Integración". Devuelve "Integración" | "Mostrador" | nil (no CV).
    def self.modalidad_cv(cliente)
      c = cliente.to_s.downcase
      return "Integración" if c.include?("integr")
      return "Mostrador"   if c.include?("mostr")
      nil
    end

    # Etiqueta de sede con su modalidad CV, para el ranking "Sede con más
    # alertas": "174 Cv Parque Turbay · CV Mostrador". Si el cliente no es CV,
    # queda solo el nombre de la sede.
    def self.sede_con_modalidad(sede, cliente)
      base = sede.to_s.presence || "N/A"
      mod  = modalidad_cv(cliente)
      mod ? "#{base} · CV #{mod}" : base
    end
  end
end
