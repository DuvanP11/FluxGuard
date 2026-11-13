# app/services/campanas_ganadores_export_service.rb
#
# v3.3.141 — Export completo del submódulo "Pilotos Ganadores" (Picap Campañas
# Activas), en CSV y en Excel, con UNA hoja por cada tarjeta de la pantalla.
#
# ¿Por qué el front manda lo que ya tiene en pantalla en vez de que acá se
# recalcule todo desde ClickHouse?
#   Los KPIs, el ranking, el agregado por piloto y el agregado por campaña se
#   calculan en el navegador sobre el resultado de Q_CAMPANAS_GANADORES, y ahí
#   viven además los filtros de país/moneda/campaña. Si eso se recalculara acá,
#   el criterio quedaría escrito dos veces y el archivo terminaría diciendo algo
#   distinto de la pantalla que el usuario está mirando — que es exactamente lo
#   que el export tiene que evitar ("que traigan toda la info que se vea en este
#   submódulo, según lo que se consulte").
#
# Lo ÚNICO que se resuelve del lado del servidor son los servicios: la pantalla
# los carga bajo demanda (un fetch por piloto al desplegarlo), y un export de
# miles de pilotos no puede hacer miles de requests. Acá se traen TODOS los de
# los pilotos ganadores en una sola pasada a ClickHouse.
#
# COSTO MEDIDO (rango de 30 días, 2026-07-19 → 2026-08-18, sin filtros):
#   4.067 pilotos · 91.340 servicios · ClickHouse 7,0s · xlsx 13,4s / 5,0 MB
#   (el xlsx, con ruby 2.6; producción corre 3.2 y es más rápido) · pico de
#   RSS ~380 MB. Total del request ~25s, así que va SÍNCRONO: no hace falta el
#   patrón de job + polling de ConsolidadoCashOut. Si algún día un rango mucho
#   más ancho lo empuja contra el timeout del proxy, ESE es el patrón a copiar,
#   no subir timeouts.
class CampanasGanadoresExportService
  # Tope de filas de la hoja "Servicios". No es un número de gusto: la query
  # ordena por fecha DESC, así que un tope alcanzado RECORTA los servicios más
  # viejos del rango. Por eso, cuando se toca, el archivo lo dice en la hoja
  # (fila de advertencia) en vez de entregar un recorte silencioso.
  LIMITE_SERVICIOS = 200_000
  # Tope de pilotos por export. 50k ids × ~26 bytes ≈ 1.3 MB de lista, holgado
  # para el max_query_size de 20M y lejos del MAX_SQL_BYTES del cliente. Más que
  # eso es, en la práctica, un abuso (v3.3.170).
  MAX_IDS = 50_000

  # v3.3.148: la query de fechas escanea la misma ventana que
  # Q_CAMPANAS_GANADORES pero sin los CTE de reversiones, así que es más barata
  # que la que ya corre la pantalla en cada consulta.
  TIMEOUT_FECHAS = 120

  # Encabezados compartidos entre CSV y Excel: una sola definición para que las
  # dos salidas no se desincronicen.
  COLS_PILOTOS = [
    "#", "Piloto", "ID Piloto", "País", "Moneda", "# Campañas ganadas",
    "Cant. pagos", "Valor pagado", "Cant. reversados", "Valor reversado",
    "Dif. cantidad", "Dif. valor (real pagado)",
  ].freeze

  COLS_PILOTOS_DET = (COLS_PILOTOS + [
    "Campaña", "ID Campaña",
    "Cant. pagos (campaña)", "Valor pagado (campaña)",
    "Cant. reversados (campaña)", "Valor reversado (campaña)",
    "Dif. cantidad (campaña)", "Dif. valor / real pagado (campaña)",
    # v3.3.148: cuándo se le pagó. Una campaña escalonada le paga al mismo
    # piloto varias veces, así que van TODAS las fechas de esa fila en una sola
    # celda, en orden cronológico y separadas por ' · '. La cantidad de fechas
    # coincide con "Cant. pagos (campaña)" — las dos son brutas, o sea que
    # incluyen los pagos que después se reversaron.
    "Fechas de pago (campaña)",
  ]).freeze

  COLS_CAMPANAS = [
    "Campaña", "ID Campaña", "Moneda", "# Pilotos ganadores",
    "Cant. pagos", "Valor pagado", "Cant. reversados", "Valor reversado",
    "Dif. cantidad", "Dif. valor (real pagado)",
    "Piloto", "ID Piloto",
    "Cant. pagos (piloto)", "Valor pagado (piloto)",
    "Cant. reversados (piloto)", "Valor reversado (piloto)",
    "Dif. cantidad (piloto)", "Dif. valor / real pagado (piloto)",
  ].freeze

  COLS_SERVICIOS = [
    "ID Servicio (booking)", "Fecha", "Piloto", "ID Piloto", "Servicio",
    "Pasajero / Cliente", "Tipo contraparte", "ID Pasajero", "IMEI del pasajero",
    "¿Llegó al destino?", "Repite pasajero en el día", "Repite por",
    "IMEI ausente", "Regla Trump", "Servicios del piloto en el rango",
  ].freeze

  def initialize(payload, ch: ClickhouseClient)
    @p  = payload || {}
    @ch = ch
  end

  # v3.3.171: desde/hasta vienen del body JSON y terminan en
  # toDateTime('%{fecha_desde}') — se validan como fecha real (ParametroInvalido
  # → 400 en el controller) en vez de entrar crudos.
  def desde = @desde ||= QueriesService.fecha!(@p["desde"], campo: "desde")
  def hasta = @hasta ||= QueriesService.fecha!(@p["hasta"], campo: "hasta")

  def pilotos     = Array(@p["pilotos"])
  def campanas    = Array(@p["campanas"])
  def kpis        = Array(@p["kpis"])
  def top_camps   = Array(@p["top_campanas"])
  # El Top 10 viene aparte y no se deriva de `pilotos` acá: es el front el que
  # decide cuáles son (y con el buscador activo son los 10 mejores del conjunto
  # filtrado, no los 10 primeros de la lista tal como llega).
  def top_pilotos
    tp = Array(@p["top_pilotos"])
    tp.any? ? tp : pilotos.first(10)
  end

  def filtros
    f = @p["filtros"] || {}
    [
      ["País",    f["pais"].to_s.presence    || "Todos"],
      ["Moneda",  f["moneda"].to_s.presence  || "Todas"],
      ["Campaña", f["campana"].to_s.presence || "(sin filtro)"],
      # El buscador de la tarjeta "Detalle de pilotos ganadores". Si tiene algo
      # escrito, el front reagrega desde las filas crudas antes de mandar el
      # payload, así que TODAS las hojas —KPIs incluidos— hablan sólo de los
      # pilotos que coinciden.
      ["Búsqueda de piloto (aplicada a todo el archivo)", f["piloto"].to_s.presence || "(sin filtro)"],
    ]
  end

  # ── Servicios de TODOS los pilotos ganadores, en una sola query ───────────
  # Se reutiliza Q_CV_SERVICIOS_PILOTO (la misma de la pantalla y la del
  # Campaign Validator) cambiándole solo el filtro de piloto: `IN (lista)` en
  # vez de `= 'uno'`. Si el criterio de "llegó al destino" o el de "repite
  # pasajero" viviera aparte para el export, el Excel y la pantalla podrían
  # decir cosas distintas del MISMO servicio.
  def servicios
    return @servicios if defined?(@servicios)

    ids = (pilotos + top_pilotos).map { |p| p["id"].to_s }
                                 .select { |id| id =~ /\A[a-fA-F0-9]{24}\z/ }
                                 .uniq
    if ids.empty?
      @truncado = false
      return @servicios = []
    end

    # v3.3.170: tope de cardinalidad. El payload viene del front (lo que la
    # persona tiene en pantalla) y se leía sin cota: cientos de miles de ids
    # generaban una query de decenas de MB con timeout de 600s — un hilo de Puma
    # y CPU de ClickHouse atados por request. Con MAX_IDS la lista queda acotada
    # y el resto se reporta como truncado.
    if ids.size > MAX_IDS
      ids = ids.first(MAX_IDS)
      @lista_truncada = true
    end

    lista = ids.map { |id| "'#{QueriesService.lit(id)}'" }.join(",")
    sql = QueriesService.format(
      QueriesService::Q_CV_SERVICIOS_PILOTO,
      fecha_desde:   "#{desde} 00:00:00",
      fecha_hasta:   "#{hasta} 23:59:59",
      filtro_driver: "AND b.driver_id IN (#{lista})",
      limite:        LIMITE_SERVICIOS
    )

    t0 = Time.now
    # max_query_size: la lista de IDs va en el texto de la query (~26 bytes por
    # piloto). Con el default de 256 KB, un rango con muchos ganadores la haría
    # fallar con SYNTAX_ERROR "Max query size exceeded".
    rows = @ch.query(sql, timeout: 600, settings: { max_query_size: 20_000_000 })
    Rails.logger.info(
      "[CampanasGanadores export] servicios: #{rows.size} filas de #{ids.size} pilotos " \
      "en #{(Time.now - t0).round(1)}s (#{desde}→#{hasta})"
    )
    @truncado = rows.size >= LIMITE_SERVICIOS || @lista_truncada
    Rails.logger.warn("[CampanasGanadores export] servicios TRUNCADOS en #{LIMITE_SERVICIOS}") if rows.size >= LIMITE_SERVICIOS
    Rails.logger.warn("[CampanasGanadores export] lista de pilotos recortada a #{MAX_IDS}") if @lista_truncada

    # Las dos señales de "repitió pasajero" se resuelven igual que en el
    # endpoint de pantalla (`servicios_piloto`): mismo criterio, misma salida.
    @servicios = rows.map do |r|
      pax  = r["servicios_mismo_pasajero_dia"].to_i
      imei = r["servicios_mismo_imei_dia"].to_i
      r.merge(
        "repite_pasajero_dia" => pax > 1 || imei > 1,
        "repite_por"          => [("pasajero" if pax > 1), ("IMEI" if imei > 1)].compact.join(" y "),
        "imei_ausente"        => r["imei"].to_s.strip.empty?,
      )
    end
  end

  def truncado?
    servicios # fuerza el cálculo
    !!@truncado
  end

  # ═══════════════════════════ EXCEL ═══════════════════════════
  def xlsx
    ExcelExportService.build("Picap_Pilotos_Ganadores_#{desde}_#{hasta}") do |x|
      hoja_resumen(x)
      hoja_top_campanas(x)
      hoja_top_pilotos(x)
      hoja_detalle_pilotos(x)
      hoja_campanas(x)
      hoja_servicios(x)
    end
  end

  # ═══════════════════════════ CSV ═════════════════════════════
  # Un CSV no tiene hojas, así que cada tarjeta baja como una SECCIÓN del mismo
  # archivo: título, encabezados y filas, separadas por una línea en blanco.
  # Es el equivalente más cercano a las hojas del Excel sin partir la descarga
  # en varios archivos.
  def csv
    out = []
    sec = ->(titulo, cols, filas) do
      out << [titulo]
      out << cols
      filas.each { |f| out << f }
      out << []
    end

    out << ["Picap — Detalle de pilotos ganadores"]
    out << ["Rango consultado", "#{desde} → #{hasta}"]
    filtros.each { |l, v| out << [l, v] }
    out << []
    sec.("KPIs", ["Indicador", "Valor"], kpis.map { |k| [k["label"], k["valor"]] })
    sec.("Top 10 campañas por pilotos ganadores",
         ["Campaña", "# Pilotos ganadores"],
         top_camps.map { |c| [c["nombre"], c["n_pilotos"]] })
    sec.("Top 10 pilotos ganadores", COLS_PILOTOS_DET, filas_pilotos(top_pilotos))
    sec.("Detalle de pilotos ganadores (todos)", COLS_PILOTOS_DET, filas_pilotos(pilotos))
    sec.("Campañas ganadas", COLS_CAMPANAS, filas_campanas)
    sec.("Servicios de los pilotos ganadores", COLS_SERVICIOS, filas_servicios)
    out << ["⚠ Servicios recortados en #{LIMITE_SERVICIOS} filas (se conservaron los más recientes del rango)"] if truncado?

    texto = out.map { |fila| Array(fila).map { |v| esc_csv(v) }.join(";") }.join("\r\n")
    {
      data:     "﻿#{texto}",
      filename: "Picap_Pilotos_Ganadores_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv",
      mimetype: "text/csv; charset=utf-8",
    }
  end

  private

  def esc_csv(v)
    s = v.nil? ? "" : v.to_s
    s.match?(/[";\r\n]/) ? %("#{s.gsub('"', '""')}") : s
  end

  # ── Fechas de cada pago, por (piloto, campaña) ───────────────────────────
  #
  # v3.3.148. Es el segundo dato que se resuelve del lado del servidor, por la
  # misma razón que los servicios: la pantalla no lo necesita y meterlo en el
  # payload le sumaría ~1 KB por fila piloto×campaña al request de TODOS los
  # usuarios —con ~8.000 filas, varios MB— para que lo aproveche sólo quien
  # exporta. Acá es UNA query, una vez, y el navegador no se entera.
  #
  # No se filtra por piloto: la query devuelve las parejas del rango completo y
  # el filtrado lo hace el `payload` (sólo se consultan las parejas que están en
  # sus filas). Una lista de 4.000 ids en el texto del SQL costaría más que las
  # filas de más, que son las mismas que la pantalla ya maneja.
  #
  # Si la query falla, la columna queda vacía y el export sale igual: es
  # información de apoyo, no puede tumbar el archivo.
  #
  # Devuelve { [driver_id, id_camp] => "dd/mm/YYYY HH:MM:SS · dd/mm/YYYY …" }.
  def fechas_pagos
    return @fechas_pagos if defined?(@fechas_pagos)

    sql = QueriesService.format(
      QueriesService::Q_CAMPANAS_GANADORES_FECHAS,
      fecha_desde: "#{desde} 00:00:00",
      fecha_hasta: "#{hasta} 23:59:59",
    )
    t0    = Time.now
    filas = @ch.query(sql, timeout: TIMEOUT_FECHAS)
    @fechas_pagos = filas.each_with_object({}) do |f, h|
      h[[f["driver_id"].to_s, f["id_camp"].to_s]] = f["fechas"].to_s
    end
    Rails.logger.info("[CampanasGanadoresExport] fechas de pago: #{filas.size} parejas en #{(Time.now - t0).round(1)}s")
    @fechas_pagos
  rescue StandardError => e
    Rails.logger.error("[CampanasGanadoresExport] fechas de pago FALLÓ: #{e.class}: #{e.message}")
    @fechas_pagos = {}
  end

  # ── Filas (compartidas por CSV y Excel) ──────────────────────────────────
  # Un piloto por campaña ganada: la fila repite los totales del piloto y
  # agrega el desglose de esa campaña. Es la forma que ya usaba el CSV viejo y
  # la que sirve para tabla dinámica.
  def filas_pilotos(lista)
    lista.flat_map do |p|
      base = [
        p["rank"], p["nombre"], p["id"], p["pais"], p["moneda"], p["n_camps"],
        p["pagos"], num(p["valor"]), p["rev"], num(p["valor_rev"]),
        dif_cant(p), num(dif_valor(p)),
      ]
      det = Array(p["det"])
      next [base + Array.new(COLS_PILOTOS_DET.size - COLS_PILOTOS.size)] if det.empty?

      det.map do |c|
        base + [
          c["nombre"], c["id"],
          c["pagos"], num(c["valor"]), c["rev"], num(c["valor_rev"]),
          dif_cant(c), num(dif_valor(c)),
          fechas_pagos[[p["id"].to_s, c["id"].to_s]].to_s,
        ]
      end
    end
  end

  def filas_campanas
    campanas.flat_map do |a|
      base = [
        a["nombre"], a["id"], a["moneda"], a["n_pilotos"],
        a["pagos"], num(a["valor"]), a["rev"], num(a["valor_rev"]),
        dif_cant(a), num(dif_valor(a)),
      ]
      det = Array(a["det"])
      next [base + Array.new(COLS_CAMPANAS.size - base.size)] if det.empty?

      det.map do |p|
        base + [
          p["nombre"], p["id"],
          p["pagos"], num(p["valor"]), p["rev"], num(p["valor_rev"]),
          dif_cant(p), num(dif_valor(p)),
        ]
      end
    end
  end

  def filas_servicios
    servicios.map do |s|
      [
        s["id_booking"].to_s, s["fecha"].to_s, s["nombre_piloto"].to_s, s["id_driver"].to_s,
        s["tipo_servicio"].to_s, s["nombre_contraparte"].to_s, s["tipo_contraparte"].to_s,
        s["id_pasajero"].to_s, s["imei"].to_s,
        etiqueta_llegada(s["regla_monitoreo"]),
        s["repite_pasajero_dia"] ? "Sí" : "No",
        s["repite_por"].to_s,
        s["imei_ausente"] ? "Sí" : "No",
        s["regla_trump"].to_s,
        s["numero_de_servicios"].to_i,
      ]
    end
  end

  def etiqueta_llegada(regla)
    case regla
    when "LLEGO_AL_DESTINO"    then "Llegó"
    when "NO_LLEGO_AL_DESTINO" then "No llegó"
    else                            "Sin coordenadas"
    end
  end

  # Mismas dos diferencias que muestra la pantalla: cantidad neta y valor REAL
  # pagado (bruto menos reversado).
  def dif_cant(h)  = h["pagos"].to_i - h["rev"].to_i
  def dif_valor(h) = h["valor"].to_f - h["valor_rev"].to_f
  def num(v)       = v.to_f.round

  # ── Hojas ────────────────────────────────────────────────────────────────
  def hoja_resumen(x)
    x.add_sheet("Resumen") do |s|
      s.banner("Pilotos ganadores — Picap Campañas Activas",
               "Rango consultado: #{desde} → #{hasta}", 4)
      s.headers(["Filtro aplicado", "Valor"])
      filtros.each { |l, v| s.data_row([l, v]) }
      s.data_row([])
      s.headers(["Indicador", "Valor"])
      kpis.each { |k| s.data_row([k["label"].to_s, k["valor"]], right_align: [2]) }
      if truncado?
        s.data_row([])
        s.data_row(["⚠ Aviso", "La hoja «Servicios» se recortó en #{LIMITE_SERVICIOS} filas " \
                               "(se conservaron los más recientes del rango)."])
      end
      s.finalize(freeze_row: 4)
    end
  end

  def hoja_top_campanas(x)
    x.add_sheet("Top 10 campañas") do |s|
      s.banner("Top 10 campañas por pilotos ganadores",
               "#{desde} → #{hasta}  ·  según el rango consultado y los filtros", 2)
      s.headers(["Campaña", "# Pilotos ganadores"])
      top_camps.each { |c| s.data_row([c["nombre"].to_s, c["n_pilotos"].to_i], right_align: [2]) }
      s.finalize(freeze_row: 5)
    end
  end

  def hoja_top_pilotos(x)
    x.add_sheet("Top 10 pilotos") do |s|
      s.banner("Top 10 pilotos ganadores",
               "#{desde} → #{hasta}  ·  ordenados por valor REAL pagado (ya descontadas las reversiones)", 12)
      s.headers(COLS_PILOTOS_DET)
      filas_pilotos(top_pilotos).each { |f| s.data_row(f, money_cols: MONEY_PILOTOS, text_cols: TEXTO_PILOTOS) }
      s.finalize(freeze_row: 5)
    end
  end

  def hoja_detalle_pilotos(x)
    x.add_sheet("Detalle pilotos") do |s|
      s.banner("Detalle de pilotos ganadores (todos)",
               "#{desde} → #{hasta}  ·  #{pilotos.size} pilotos únicos  ·  una fila por piloto y campaña ganada", 12)
      s.headers(COLS_PILOTOS_DET)
      filas_pilotos(pilotos).each { |f| s.data_row(f, money_cols: MONEY_PILOTOS, text_cols: TEXTO_PILOTOS) }
      s.finalize(freeze_row: 5)
    end
  end

  def hoja_campanas(x)
    x.add_sheet("Campañas ganadas") do |s|
      s.banner("Campañas ganadas",
               "#{desde} → #{hasta}  ·  #{campanas.size} campañas  ·  una fila por campaña y piloto ganador", 10)
      s.headers(COLS_CAMPANAS)
      filas_campanas.each { |f| s.data_row(f, money_cols: MONEY_CAMPANAS, text_cols: TEXTO_CAMPANAS) }
      s.finalize(freeze_row: 5)
    end
  end

  def hoja_servicios(x)
    x.add_sheet("Servicios") do |s|
      s.banner("Servicios de los pilotos ganadores",
               "#{desde} → #{hasta}  ·  #{servicios.size} servicios finalizados" \
               "#{truncado? ? " (RECORTADO en #{LIMITE_SERVICIOS})" : ''}", 15)
      s.headers(COLS_SERVICIOS)
      # El ID del booking y el del piloto van forzados a texto: son hex de 24
      # caracteres y a veces sólo dígitos, y ahí Excel los toma como número y
      # los muestra en notación científica (5e+23), destruyendo el ID.
      filas_servicios.each { |f| s.data_row(f, text_cols: [1, 4, 8, 9], right_align: [15]) }
      s.finalize(freeze_row: 5)
    end
  end

  # Índices 1-based (posición dentro de COLS_*) de las columnas monetarias y de
  # las que van forzadas a TEXTO. Si se agrega o mueve una columna en COLS_*,
  # estos índices se corren: van juntos a propósito para que se vean de una.
  MONEY_PILOTOS  = [8, 10, 12, 16, 18, 20].freeze          # valores pagados/reversados/netos
  TEXTO_PILOTOS  = [3, 14, 21].freeze                      # ID Piloto, ID Campaña, Fechas de pago
  MONEY_CAMPANAS = [6, 8, 10, 14, 16, 18].freeze
  TEXTO_CAMPANAS = [2, 12].freeze                          # ID Campaña, ID Piloto
end
