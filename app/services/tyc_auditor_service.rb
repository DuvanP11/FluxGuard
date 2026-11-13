# app/services/tyc_auditor_service.rb
# v3.3.94 — Auditor de TyC: recibe estructura del TyC + driver_id, genera SQL
# dinámica que aplica las reglas, ejecuta contra ClickHouse y devuelve veredicto.
#
# Input esperado:
#   tyc = {
#     "nombre"                  => "VUELVE Y LLEVATE ...",
#     "id_campana"              => "6a243cba677d7f15633561f4" (opcional, para cruzar pago real),
#     "pais"                    => "Colombia",
#     "fecha_inicio"            => "2026-06-06 00:00:00",
#     "fecha_fin"               => "2026-06-12 23:59:59",
#     "tiers"                   => [{count: 20, bono: 50000}, ...],
#     "servicios_validos"       => ["Espero tranqui", "Mensajería", ...],
#     "requiere_inactividad"    => false,
#     "dias_inactividad"        => 60,
#     "excluye_picap_max"       => false,
#     "distancia_minima_m"      => 0,
#     "anula_pasajero_repetido" => true,
#     "mensajeria_no_corp"      => true
#   }
#   driver_id     = "66b2ea967cf9fb0454ca066e" (24 hex chars)
#   ignored_rules = ["pasajero_repetido", "distancia", "inactividad", ...] (opcional)
#
# Output:
#   {
#     veredicto: "GANA" | "NO GANA",
#     razon_veredicto: "Tier 50v alcanzado" | "Pasajero repetido",
#     tier_alcanzado: "Tier 50v · $400.000",
#     bono_que_deberia_recibir: 400000,
#     valor_efectivamente_pagado: 400000,
#     conteos: { ... }
#   }

class TycAuditorService
  IGNORABLES = %w[inactividad distancia mensajeria_no_corp pasajero_repetido picap_max].freeze

  def self.auditar(tyc:, driver_id:, ch:, ignored_rules: [])
    new(tyc, driver_id, ch, ignored_rules).call
  end

  def initialize(tyc, driver_id, ch, ignored_rules)
    @tyc       = tyc.is_a?(String) ? JSON.parse(tyc) : tyc.deep_stringify_keys
    @driver_id = driver_id.to_s.strip
    @ch        = ch
    @ignored   = (ignored_rules || []).map(&:to_s) & IGNORABLES
    # v3.3.97: override manual de ID/slug de campaña (si el frontend lo pasa)
    @campaign_override = @tyc["campaign_id_override"].to_s.strip
    # v3.3.117: bono diario — el escalón se calcula POR DÍA y se suma cada día que gane
    # (el frontend lo detecta del TyC). Fallback server-side por nombre de campaña.
    @es_diario = @tyc["es_diario"] == true || @tyc["es_diario"].to_s == "true" ||
                 @tyc["nombre"].to_s.downcase.include?("pícale al bono") ||
                 @tyc["nombre"].to_s.downcase.include?("picale al bono")
    # v3.3.139: ventana RELATIVA al piloto. Los TyC de onboarding dejaron de traer
    # fechas: "el plazo es de siete (7) días calendario contados desde tu primer
    # servicio completado". No hay una vigencia común que aplicar — cada piloto
    # tiene la suya y se calcula en SQL a partir de su primer servicio.
    vr = @tyc["ventana_relativa"]
    vr = vr.transform_keys(&:to_s) if vr.respond_to?(:transform_keys)
    @dias_relativos = vr.is_a?(Hash) ? vr["dias"].to_i : 0
    @dias_relativos = 0 unless (1..365).cover?(@dias_relativos)
    validate!
  end

  def call
    sql = build_query
    Rails.logger.info("[TycAuditor] driver=#{@driver_id} override=#{@campaign_override.presence || '-'}")
    Rails.logger.info("[TycAuditor] SQL:\n#{sql}")
    rows = @ch.query(sql, timeout: 60)
    Rails.logger.info("[TycAuditor] Row: #{(rows.first || {}).inspect[0, 800]}")
    build_result(rows.first || {})
  end

  private

  def validate!
    raise ArgumentError, "driver_id inválido (hex 24 chars)" unless @driver_id =~ /\A[a-fA-F0-9]{24}\z/
    unless relativa?
      raise ArgumentError, "TyC sin fecha_inicio" if @tyc["fecha_inicio"].to_s.strip.empty?
      raise ArgumentError, "TyC sin fecha_fin"    if @tyc["fecha_fin"].to_s.strip.empty?
    end
    tiers = @tyc["tiers"]
    raise ArgumentError, "TyC sin tiers"          unless tiers.is_a?(Array) && tiers.any?
  end

  def relativa?
    @dias_relativos > 0
  end

  def ignored?(rule)
    @ignored.include?(rule.to_s)
  end

  def fmt_money(n)
    n.to_i.to_s.reverse.scan(/.{1,3}/).join('.').reverse
  end

  # Asegura formato 'YYYY-MM-DD HH:MM:SS'. Acepta 'YYYY-MM-DD' y le completa la
  # hora según de qué extremo del periodo se trate.
  #
  # v3.3.139: al cierre le pone 23:59:59, no 00:00:00. Un TyC que dice
  # "VIGENCIA 2026-06-06 → 2026-06-12" vale hasta el final del 12, pero se
  # auditaba hasta la medianoche que ABRE ese día: se perdía el último día
  # completo de campaña y el piloto podía salir NO GANA por servicios que el
  # TyC sí le contaba. Es el mismo criterio que la ventana relativa.
  # v3.3.170: valida antes de interpolar. @tyc llega de params (to_unsafe_h) y
  # estas fechas entraban crudas a toDateTime('#{...}') — inyección directa.
  # fecha_hora! acepta 'AAAA-MM-DD' o con hora y rechaza cualquier otra cosa.
  def normalize_dt(s, fin: false)
    base = s.to_s.strip.split(/\s+/).first.to_s   # parte de fecha
    fecha = QueriesService.fecha!(base, campo: "fecha del TyC")
    "#{fecha} #{fin ? '23:59:59' : '00:00:00'}"
  end

  def build_query
    # v3.3.139: el periodo se interpola como EXPRESIÓN SQL, no como fecha, para
    # que el resto de la query sea idéntica en los dos casos:
    #   · vigencia fija    → las fechas del TyC;
    #   · ventana relativa → la calcula `ventana` a partir del primer servicio
    #     completado de ESTE piloto (los TyC de onboarding ya no traen fechas).
    ini_expr, fin_expr =
      if relativa?
        ["(SELECT ini_dt FROM ventana)", "(SELECT fin_dt FROM ventana)"]
      else
        ["toDateTime('#{normalize_dt(@tyc["fecha_inicio"])}', 'America/Bogota')",
         "toDateTime('#{normalize_dt(@tyc["fecha_fin"], fin: true)}', 'America/Bogota')"]
      end

    # El cierre es el FINAL del día +N, no el instante exacto: el TyC lo dice con
    # todas las letras — "si tu primer servicio lo completas un martes, tienes
    # plazo hasta el martes siguiente".
    ventana_cte = if relativa?
      <<~SQL
        ventana AS (
            SELECT min(b.created_at) AS ini_dt,
                   toStartOfDay(toTimeZone(min(b.created_at), 'America/Bogota'))
                     + INTERVAL #{@dias_relativos + 1} DAY - INTERVAL 1 SECOND AS fin_dt
            FROM picapmongoprod.bookings b
            WHERE toString(b.driver_id) = '#{@driver_id}'
              AND b.status_cd = 4
        ),
      SQL
    else
      ""
    end

    # v3.3.116: el país del TyC ya NO se usa para filtrar (ver bookings_con_tipo).

    # Reglas activas (no ignoradas)
    inactividad_sql = if @tyc["requiere_inactividad"] && !ignored?("inactividad")
      dias = (@tyc["dias_inactividad"] || 60).to_i
      # v3.3.139: la ventana previa se calcula en SQL desde el inicio del periodo
      # (antes con Date.parse sobre la fecha del TyC, que con ventana relativa no
      # existe). Mismo resultado para el caso de vigencia fija.
      <<~SQL
        (SELECT count() FROM picapmongoprod.bookings b
         WHERE toString(b.driver_id) = '#{@driver_id}'
           AND b.status_cd = 4
           AND b.created_at >= toStartOfDay(toTimeZone(#{ini_expr}, 'America/Bogota')) - INTERVAL #{dias} DAY
           AND b.created_at <  toStartOfDay(toTimeZone(#{ini_expr}, 'America/Bogota')))
      SQL
    else
      "0"
    end

    distancia_filter = if @tyc["distancia_minima_m"].to_i > 0 && !ignored?("distancia")
      "AND distancia_m IS NOT NULL AND distancia_m > #{@tyc["distancia_minima_m"].to_i}"
    else
      ""
    end

    mensajeria_filter = if @tyc["mensajeria_no_corp"] && !ignored?("mensajeria_no_corp")
      "AND (positionCaseInsensitive(nombre_st, 'mensajer') = 0 OR empty(company_id_str))"
    else
      ""
    end

    # Filtro de tipos de servicio (LIKE por primera palabra de cada nombre)
    service_name_clauses = (@tyc["servicios_validos"] || []).map do |s|
      key = s.to_s.downcase.split.first.to_s.gsub(/[^a-záéíóúñ]/, '')
      next nil if key.length < 3
      "positionCaseInsensitive(JSONExtractString(name, 'es'), '#{key}') > 0"
    end.compact.join(" OR ")
    service_name_clauses = "true" if service_name_clauses.empty?

    # v3.3.116: NO filtramos por el país del TyC. Auditamos UN piloto (driver_id
    # fijo) → sus servicios ya son de su propio mercado. El país del TyC puede venir
    # mal detectado (familias multi-país NI/CO/MX) y antes descartaba el 100% de los
    # servicios ("Tras filtro tipo/país/moneda: 0"). El país/moneda reales del piloto
    # se detectan abajo (pais_piloto / moneda_piloto) solo para mostrar.

    # multiIf de tier alcanzado (orden descendente)
    tiers_sorted = @tyc["tiers"].sort_by { |t| -t["count"].to_i }
    multiif_tier = tiers_sorted.map { |t|
      "(SELECT count() FROM bookings_validos) >= #{t["count"].to_i}, " \
      "'Tier #{t["count"].to_i}v · $#{fmt_money(t["bono"])}'"
    }.join(",\n            ")
    multiif_bono = tiers_sorted.map { |t|
      "(SELECT count() FROM bookings_validos) >= #{t["count"].to_i}, #{t["bono"].to_i}"
    }.join(",\n            ")
    # v3.3.117: mismo multiIf pero sobre 'n' (conteo POR DÍA) para el bono diario.
    multiif_bono_dia = tiers_sorted.map { |t|
      "n >= #{t["count"].to_i}, #{t["bono"].to_i}"
    }.join(",\n            ")

    pasajero_check_sql = if @tyc["anula_pasajero_repetido"] && !ignored?("pasajero_repetido")
      <<~SQL
        (SELECT countIf(rep > 1) FROM (
            SELECT passenger_id, count() AS rep FROM bookings_validos
            WHERE notEmpty(passenger_id) GROUP BY passenger_id
        ))
      SQL
    else
      "0"
    end

    # v3.3.97: filtro de familia de campañas — busca en picapmongoprod.campaigns
    # por hex (si el TyC trae id_campana o el user pasó override) o por palabras
    # clave del nombre del TyC (matchea "VUELVE Y LLEVATE EL BONO" → todos los escalones).
    campanas_filter = build_campanas_filter

    <<~SQL
      WITH
      #{ventana_cte}campanas_familia AS (
          SELECT toString(_id)              AS campaign_id,
                 any(name)                  AS campaign_name
          FROM picapmongoprod.campaigns
          WHERE 1=1 #{campanas_filter}
          GROUP BY _id
      ),
      pagos_piloto_raw AS (
          -- v3.3.99: SIN filtro 'campaign_id IN campanas_familia'.
          -- v3.3.100: case exacto en _type + LEFT JOIN.
          -- v3.3.101: dedup por _id + flag post_periodo (pagos retroactivos
          -- al cierre del TyC son los validos; pagos dentro del periodo son
          -- sospechosos o reversados).
          SELECT toString(wat._id)         AS tx_id,
                 toString(wat.campaign_id) AS campaign_id,
                 intDiv(toInt64OrZero(JSONExtractString(wat.amount, 'cents')), 100) AS amount_cop,
                 wat.created_at,
                 if(wat.created_at > #{fin_expr}, 1, 0) AS post_periodo,
                 if(toString(wat.campaign_id) IN (SELECT campaign_id FROM campanas_familia), 1, 0) AS in_familia,
                 ROW_NUMBER() OVER (PARTITION BY wat._id ORDER BY wat.created_at DESC) AS rn
          FROM picapmongoprod.wallet_account_transactions AS wat
          LEFT JOIN picapmongoprod.wallet_accounts AS wa ON wa._id = wat.account_id
          WHERE wat._type = 'WalletAccountTransactionPromoCampaign'
            AND toString(wa.passenger_id) = '#{@driver_id}'
            AND wat.created_at >= #{ini_expr}
            AND wat.created_at <= #{fin_expr} + INTERVAL 14 DAY
      ),
      pagos_piloto AS (SELECT * FROM pagos_piloto_raw WHERE rn = 1),
      service_types_validos AS (
          SELECT _id FROM picapmongoprod.service_types FINAL
          WHERE #{service_name_clauses}
      ),
      bookings_periodo AS (
          SELECT
              b._id AS booking_id,
              toString(b.driver_id) AS driver_id,
              toString(b.passenger_id) AS passenger_id,
              toString(b.requested_service_type_id) AS service_type_id,
              ifNull(toString(b.company_id), '') AS company_id_str,
              JSONExtractString(b.final_cost, 'currency_iso') AS currency_iso,
              b.g_country,
              toDate(toTimeZone(b.created_at, 'America/Bogota')) AS dia,  -- v3.3.117: para bono diario
              toFloat64OrNull(JSONExtractString(b.origin_geojson, 'coordinates', 1)) AS origin_lon,
              toFloat64OrNull(JSONExtractString(b.origin_geojson, 'coordinates', 2)) AS origin_lat,
              toFloat64OrNull(JSONExtractString(b.end_geojson,    'coordinates', 1)) AS end_lon,
              toFloat64OrNull(JSONExtractString(b.end_geojson,    'coordinates', 2)) AS end_lat,
              ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
          FROM picapmongoprod.bookings b
          WHERE toString(b.driver_id) = '#{@driver_id}'
            AND b.status_cd = 4
            AND b.created_at >= #{ini_expr}
            AND b.created_at <= #{fin_expr}
      ),
      bookings_dedup AS (SELECT * FROM bookings_periodo WHERE rn = 1),
      bookings_con_tipo AS (
          -- v3.3.116: filtra SOLO por tipo de servicio válido (INNER JOIN a
          -- service_types_validos). Sin filtro país/moneda del TyC (ver build_query).
          SELECT bd.*,
                 JSONExtractString(st.name, 'es') AS nombre_st,
                 if(bd.origin_lon IS NOT NULL AND bd.origin_lat IS NOT NULL
                    AND bd.end_lon IS NOT NULL AND bd.end_lat IS NOT NULL,
                    round(geoDistance(bd.origin_lon, bd.origin_lat, bd.end_lon, bd.end_lat), 0),
                    NULL) AS distancia_m
          FROM bookings_dedup AS bd
          INNER JOIN picapmongoprod.service_types AS st FINAL
              ON st._id = bd.service_type_id
          INNER JOIN service_types_validos AS sv ON sv._id = bd.service_type_id
      ),
      bookings_validos AS (
          SELECT * FROM bookings_con_tipo
          WHERE 1=1
            #{distancia_filter}
            #{mensajeria_filter}
      ),
      -- v3.3.117: bono DIARIO — por cada día, el escalón más alto alcanzado (no acumulable
      -- entre días). El bono total del piloto = suma del bono de cada día que ganó.
      tier_bono_por_dia AS (
          SELECT dia, count() AS n,
                 multiIf(#{multiif_bono_dia}, 0) AS bono_dia
          FROM bookings_validos
          GROUP BY dia
      )

      SELECT
          -- v3.3.139: periodo REALMENTE auditado. Con ventana relativa cada piloto
          -- tiene el suyo, así que hay que devolverlo para poder mostrarlo: sin
          -- esto el veredicto no sería reproducible por nadie que lo revise.
          toString(toTimeZone(#{ini_expr}, 'America/Bogota')) AS ventana_ini,
          toString(toTimeZone(#{fin_expr}, 'America/Bogota')) AS ventana_fin,
          (SELECT count() FROM bookings_dedup)         AS total_servicios_status4_en_periodo,
          (SELECT count() FROM bookings_con_tipo)      AS servicios_tipo_pais_validos,
          (SELECT count() FROM bookings_validos)       AS servicios_validos_finales,
          -- v3.3.116: país/moneda REALES del piloto (solo informativos)
          (SELECT g_country FROM bookings_dedup WHERE notEmpty(toString(g_country))
             GROUP BY g_country ORDER BY count() DESC LIMIT 1)  AS pais_piloto,
          (SELECT currency_iso FROM bookings_dedup WHERE notEmpty(currency_iso)
             GROUP BY currency_iso ORDER BY count() DESC LIMIT 1) AS moneda_piloto,
          #{inactividad_sql}                            AS servicios_en_inactividad_previa,
          #{pasajero_check_sql}                         AS pasajeros_repetidos,
          multiIf(#{multiif_tier},
                  'NO ALCANZÓ TIER MÍNIMO')             AS tier_alcanzado,
          multiIf(#{multiif_bono}, 0)                   AS bono_que_deberia_recibir,

          -- v3.3.117: bono diario (suma por día del escalón alcanzado) + desglose
          (SELECT ifNull(sum(bono_dia), 0) FROM tier_bono_por_dia)     AS bono_diario_total,
          (SELECT countIf(bono_dia > 0) FROM tier_bono_por_dia)        AS dias_con_bono,
          (SELECT count() FROM tier_bono_por_dia)                      AS dias_con_servicios,
          (SELECT arrayStringConcat(
                    arrayMap(x -> concat(toString(x.1), '|', toString(x.2), '|', toString(x.3)),
                             groupArray((dia, n, bono_dia))),
                    '\\n')
             FROM tier_bono_por_dia)                                   AS bono_por_dia_raw,

          -- v3.3.97: campañas conectadas al TyC
          (SELECT count() FROM campanas_familia)        AS campanas_familia_count,
          (SELECT arrayStringConcat(
                    arrayMap(x -> concat(x.1, '|', x.2),
                             groupArray((campaign_id, campaign_name))),
                    '\\n')
             FROM campanas_familia)                     AS campanas_familia_raw,

          -- v3.3.97/99/101: pagos del piloto en el rango (con dedup + flags)
          (SELECT count() FROM pagos_piloto)                                  AS pagos_count,
          (SELECT countIf(in_familia = 1) FROM pagos_piloto)                  AS pagos_familia_match_count,
          (SELECT countIf(post_periodo = 1) FROM pagos_piloto)                AS pagos_post_periodo_count,
          -- v3.3.101: valor_efectivamente_pagado solo cuenta pagos POST fecha_fin del TyC
          -- (los pagos durante el periodo son sospechosos: anticipos/reversales/otras promos)
          (SELECT ifNull(sumIf(amount_cop, post_periodo = 1), 0) FROM pagos_piloto) AS valor_efectivamente_pagado,
          (SELECT ifNull(sum(amount_cop), 0) FROM pagos_piloto)               AS valor_pagado_total_rango,
          (SELECT arrayStringConcat(
                    arrayMap(x -> concat(x.1, '|', toString(x.2), '|', toString(x.3), '|', toString(x.4), '|', toString(x.5)),
                             groupArray((campaign_id, amount_cop, created_at, in_familia, post_periodo))),
                    '\\n')
             FROM pagos_piloto)                                               AS pagos_raw
    SQL
  end

  # v3.3.97: construye el filtro WHERE para campanas_familia.
  # Estrategia:
  #   1) Si user pasó override hex 24 → match exacto por _id
  #   2) Si user pasó slug → LIKE por nombre/slug
  #   3) Si TyC trae id_campana hex 24 → match exacto
  #   4) Si TyC trae slug → LIKE por nombre/slug
  #   5) Fallback: 2-3 palabras clave del nombre del TyC
  def build_campanas_filter
    override = @campaign_override
    return "AND toString(_id) = '#{override}'" if override =~ /\A[a-fA-F0-9]{24}\z/

    slug = override.presence ||
           (@tyc["id_campana"].to_s if @tyc["id_campana"].to_s !~ /\A[a-fA-F0-9]{24}\z/)

    if slug && slug.length > 8
      slug_root = slug.gsub(/-target\d+$/, '')   # 'vuelve-y-...-target40' → 'vuelve-y-...'
      # v3.3.170: lit() — slug sale de @tyc (params) y entraba crudo.
      return "AND positionCaseInsensitive(name, '#{QueriesService.lit(slug_root)}') > 0"
    end

    if @tyc["id_campana"].to_s =~ /\A[a-fA-F0-9]{24}\z/
      return "AND toString(_id) = '#{@tyc["id_campana"]}'"
    end

    # Fallback: 2-3 palabras significativas del nombre
    stop = %w[para con sobre como solo bono campana campaña the and los las del]
    words = @tyc["nombre"].to_s.downcase
                              .gsub(/[¡!¿?·\.\,]/, ' ')
                              .split(/\s+/)
                              .map { |w| w.gsub(/[^a-záéíóúñ]/i, '') }
                              .reject { |w| w.length < 4 || stop.include?(w) }
                              .first(3)
    return "AND 1 = 0" if words.empty?

    # v3.3.98: no filtramos por begin_at (no existe en el schema de campaigns)
    # Si hay falsos positivos por palabras genéricas, el user puede usar override.
    words.map { |w| "AND positionCaseInsensitive(name, '#{w}') > 0" }.join("\n        ")
  end

  def build_result(row)
    r = row.respond_to?(:transform_keys) ? row.transform_keys(&:to_s) : row

    inact   = r["servicios_en_inactividad_previa"].to_i
    pasrep  = r["pasajeros_repetidos"].to_i
    val_ok  = r["servicios_validos_finales"].to_i
    total4  = r["total_servicios_status4_en_periodo"].to_i
    tier    = r["tier_alcanzado"].to_s
    bono    = r["bono_que_deberia_recibir"].to_i
    pagado  = r["valor_efectivamente_pagado"].to_i
    pais_p  = r["pais_piloto"].to_s
    mon_p   = r["moneda_piloto"].to_s

    # v3.3.116/117: datos para armar una explicación clara del veredicto.
    tiers_asc      = @tyc["tiers"].sort_by { |t| t["count"].to_i }
    tier_min_count = tiers_asc.first ? tiers_asc.first["count"].to_i : 0
    tier_alcanz    = @tyc["tiers"].sort_by { |t| -t["count"].to_i }.find { |t| val_ok >= t["count"].to_i }
    tier_alc_count = tier_alcanz ? tier_alcanz["count"].to_i : 0
    tipos          = Array(@tyc["servicios_validos"]).reject { |s| s.to_s.strip.empty? }.join(", ")
    tipos          = "cualquier tipo" if tipos.strip.empty?
    dias_inact     = (@tyc["dias_inactividad"] || 60).to_i

    # v3.3.117: desglose por día (bono diario). El bono total = suma de escalones por día.
    dias_bono     = parse_pipe_list(r["bono_por_dia_raw"], 3)
                      .map { |d| { dia: d[0], servicios: d[1].to_i, bono: d[2].to_i } }
                      .sort_by { |d| d[:dia] }
    bono_diario   = r["bono_diario_total"].to_i
    dias_con_bono = r["dias_con_bono"].to_i

    # v3.3.117: en modo DIARIO el premio y el "tier" se recalculan sobre la suma por día.
    if @es_diario
      bono = bono_diario
      tier = dias_con_bono > 0 ? "Bono diario · #{dias_con_bono} día(s) con bono" : "NO ALCANZÓ TIER MÍNIMO"
    end

    # v3.3.139: el periodo auditado de verdad. Con ventana relativa sale del
    # primer servicio del piloto; si no tiene ninguno, ClickHouse devuelve la
    # época y hay que decirlo en vez de mostrar un rango de 1970.
    ventana_ini   = r["ventana_ini"].to_s
    ventana_fin   = r["ventana_fin"].to_s
    sin_servicios = relativa? && ventana_ini.start_with?("1970")

    # v3.3.116/117: razón detallada y legible — dice EXACTAMENTE por qué gana o no.
    veredicto, razon =
      if sin_servicios
        ["NO GANA",
         "El piloto no tiene ningún servicio completado en la plataforma, y el plazo " \
         "de esta campaña se cuenta desde el primer servicio: nunca llegó a arrancar."]
      elsif @tyc["requiere_inactividad"] && !ignored?("inactividad") && inact > 0
        ["NO GANA",
         "No era elegible: el TyC exige inactividad previa de #{dias_inact} días, " \
         "pero el piloto tuvo #{inact} servicio(s) en ese periodo previo."]
      elsif @tyc["anula_pasajero_repetido"] && !ignored?("pasajero_repetido") && pasrep > 0
        ["NO GANA",
         "Anulado por TyC: la campaña no permite repetir pasajero y se detectaron " \
         "#{pasrep} caso(s) de pasajero repetido entre sus servicios válidos."]
      elsif @es_diario
        if bono_diario > 0
          detalle = dias_bono.select { |d| d[:bono] > 0 }
                             .map { |d| "#{d[:dia]}: #{d[:servicios]} viajes → $#{fmt_money(d[:bono])}" }
                             .join(" · ")
          ["GANA",
           "Cumple el TyC (bono DIARIO): ganó en #{dias_con_bono} día(s) → suma total " \
           "$#{fmt_money(bono_diario)}. Detalle por día: #{detalle}. El escalón se calcula " \
           "por día y NO se acumula entre días."]
        else
          ["NO GANA",
           "No ganó: el bono es DIARIO (exige mínimo #{tier_min_count} viajes en un MISMO día) " \
           "y ningún día alcanzó ese mínimo. Hizo #{val_ok} servicio(s) válido(s) repartidos en " \
           "#{dias_bono.size} día(s)."]
        end
      elsif bono == 0
        faltan = [tier_min_count - val_ok, 0].max
        ["NO GANA",
         "No alcanzó el tier mínimo: completó #{val_ok} servicio(s) válido(s) " \
         "(de tipo #{tipos}) de #{total4} finalizados, pero el tier más bajo exige " \
         "#{tier_min_count}. Le faltaron #{faltan} servicio(s) válido(s)."]
      else
        ["GANA",
         "Cumple el TyC: completó #{val_ok} servicio(s) válido(s) (de tipo #{tipos}), " \
         "alcanzando el tier de #{tier_alc_count} viaje(s) → bono $#{fmt_money(bono)}."]
      end

    # v3.3.97: parse de listas codificadas como string (CH no devuelve arrays directos)
    campanas_list = parse_pipe_list(r["campanas_familia_raw"], 2)
      .map { |c| { campaign_id: c[0], campaign_name: c[1] } }
    pagos_list = parse_pipe_list(r["pagos_raw"], 5)
      .map { |p| { campaign_id: p[0], amount_cop: p[1].to_i, fecha: p[2],
                   in_familia: p[3].to_i == 1, post_periodo: p[4].to_i == 1 } }

    tier_min = tiers_asc.first
    tier_max = tiers_asc.last

    # v3.3.97: comparación pago debido vs pago real
    diferencia    = pagado - bono
    estado_pago = if pagado == 0 && bono > 0
                    "Sin pago aún"
                  elsif pagado == 0 && bono == 0
                    "No aplica (no ganó)"
                  elsif diferencia == 0
                    "Pagado correcto"
                  elsif diferencia > 0
                    "Sobrepago de $#{fmt_money(diferencia)}"
                  else
                    "Subpago de $#{fmt_money(-diferencia)}"
                  end

    {
      veredicto:                  veredicto,
      razon_veredicto:            razon,
      periodo_auditado: {
        desde:           sin_servicios ? nil : ventana_ini,
        hasta:           sin_servicios ? nil : ventana_fin,
        relativa:        relativa?,
        dias:            @dias_relativos,
        vigencia_origen: @tyc["vigencia_origen"].to_s,
        manual:          @tyc["vigencia_manual"] == true || @tyc["vigencia_manual"].to_s == "true",
        nota: if sin_servicios
                "El piloto no tiene ningún servicio completado, así que no hay plazo que contar."
              elsif relativa?
                "Plazo de #{@dias_relativos} días desde el primer servicio completado del piloto " \
                "(cierra al final del día #{@dias_relativos == 1 ? 'siguiente' : "+#{@dias_relativos}"})."
              end,
      },
      tier_alcanzado:             tier,
      bono_que_deberia_recibir:   bono,
      valor_efectivamente_pagado: pagado,
      pago_comparacion: {
        debido:                     bono,
        pagado:                     pagado,
        diferencia:                 diferencia,
        estado:                     estado_pago,
        pagos_count:                r["pagos_count"].to_i,
        pagos_post_periodo_count:   r["pagos_post_periodo_count"].to_i,
        pagos_familia_match_count:  r["pagos_familia_match_count"].to_i,
        valor_pagado_total_rango:   r["valor_pagado_total_rango"].to_i,
        pagos_list:                 pagos_list,
      },
      campanas_asociadas: {
        count: r["campanas_familia_count"].to_i,
        list:  campanas_list,
      },
      # v3.3.117: desglose de bono diario (escalón por día, se suma cada día)
      bono_diario: {
        es_diario:          @es_diario,
        total:              bono_diario,
        dias_con_bono:      dias_con_bono,
        dias_con_servicios: r["dias_con_servicios"].to_i,
        por_dia:            dias_bono,
      },
      tiers_resumen: {
        tier_minimo: tier_min ? { count: tier_min["count"].to_i, bono: tier_min["bono"].to_i } : nil,
        tier_maximo: tier_max ? { count: tier_max["count"].to_i, bono: tier_max["bono"].to_i } : nil,
      },
      reglas_aplicadas: {
        inactividad_check:        @tyc["requiere_inactividad"]    && !ignored?("inactividad"),
        distancia_check:          @tyc["distancia_minima_m"].to_i > 0 && !ignored?("distancia"),
        mensajeria_no_corp_check: @tyc["mensajeria_no_corp"]      && !ignored?("mensajeria_no_corp"),
        pasajero_repetido_check:  @tyc["anula_pasajero_repetido"] && !ignored?("pasajero_repetido"),
      },
      reglas_ignoradas: @ignored,
      conteos: {
        total_servicios_status4_en_periodo: total4,
        servicios_tipo_pais_validos:        r["servicios_tipo_pais_validos"].to_i,
        servicios_validos_finales:          val_ok,
        servicios_en_inactividad_previa:    inact,
        pasajeros_repetidos:                pasrep,
        pais_piloto:                        pais_p,
        moneda_piloto:                      mon_p,
      }
    }
  end

  # v3.3.97: parsea "v1|v2\nv1|v2\n…" en arreglo de arreglos
  def parse_pipe_list(raw, fields)
    return [] if raw.to_s.empty?
    raw.to_s.split("\n").map { |line| line.split("|", fields) }.reject { |a| a.empty? || a.first.to_s.empty? }
  end
end
