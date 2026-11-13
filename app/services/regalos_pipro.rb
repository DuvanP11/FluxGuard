# app/services/regalos_pipro.rb
# ════════════════════════════════════════════════════════════════════════
# CONTROL DE REGALOS PIPRO — de los PiPro REGALADOS, ¿cuáles estaban bien
# regalados y cuáles no?
#
# Qué es el regalo: el FREE TRIAL que el sistema le activa al piloto al
# enrolarse. En driver_pro_benefits es benefit_type_cd = 0,
# activation_trigger_cd = 0, sin driver_pro_plan_id y con la nota "Free trial
# automático por primer enrolamiento como conductor". No pasa por la billetera
# (no hay checkout): se ve en el perfil del piloto, donde passengers
# .driver_plan_ini_date / driver_plan_end_date quedan con las mismas fechas
# del beneficio (verificado contra ClickHouse el 2026-10-07).
#
# ⚠️ Versiones anteriores (#208–#214): tomaban como regalo cualquier beneficio
# sin compra cercana y le estimaban el valor con la primera compra del piloto
# ($60.000, $68.571…), y exigían un regalo de 7 días contra un free trial de
# 30: casi todo salía "MAL PAGADO" y la suma se inflaba.
#
# Unidad de análisis: el PILOTO. Su primer free trial del rango
# (n_beneficios cuenta cuántos recibió en el rango).
#
# Parámetros:
#   · rango      → fecha en que se activó el PiPro gratis (granted_at, hora
#                  Bogotá; = driver_plan_ini_date del perfil).
#   · ids        → búsqueda por ID (piloto/pasajero comparten passengers._id);
#                  si viene, reemplaza al rango (todos sus free trial).
#   · moneda     → la del país del piloto (passengers.g_country).
#   · condiciones→ reglas de la campaña (CONDICIONES_DEF), ajustables desde el
#                  panel "Condiciones de la campaña".
#
# "BIEN REGALADO" con los valores por defecto:
#   piloto nuevo (primer enrolamiento como piloto 0–30 días antes del regalo y
#   SIN servicios como conductor antes del regalo; haber sido pasajero no
#   importa), sin
#   expulsión ni suspensión vigente al regalo, sin free trial previo, regalo
#   de 30 días y SIN cobro de PiPro al activarlo. Cualquier cobro de PiPro a
#   ± tolerancia min del regalo es falla: el regalo vale lo del plan semanal
#   (VALOR_REGALO) y no se cobra.
#
#   estado_pago  BIEN PAGADO  cumplía y se le regaló   (GASTO VALIDO) → bien
#                MAL PAGADO   se le regaló sin cumplir (PERDIDA)      → mal
# ════════════════════════════════════════════════════════════════════════
module RegalosPipro
  module_function

  ID_RE        = /\A[0-9a-f]{24}\z/.freeze
  # El rango siempre es la fecha del regalo (se dejó el parámetro por
  # compatibilidad con enlaces/exports viejos que mandan base=…).
  BASES        = %w[regalo compra activacion].freeze
  BASE_DEF     = "regalo"
  BASES_TXT    = Hash.new("por fecha de activación del PiPro gratis").freeze
  MAX_IDS      = 500

  # Valor de un regalo: el del plan semanal ("Semana" en driver_pro_plans) de
  # cada moneda. El free trial no trae plan ni precio.
  VALOR_REGALO = { "COP" => 14_000, "MXN" => 50, "NIO" => 116 }.freeze
  MONEDA_PAIS  = { "CO" => "COP", "MX" => "MXN", "NI" => "NIO", "GT" => "GTQ", "PE" => "PEN" }.freeze

  # Reglas de la campaña.
  CONDICIONES_DEF = {
    umbral:           30,              # días que dura el PiPro gratis
    margen_dias:      0,               # se acepta umbral ± margen (0 = exacto)
    dias_min:         0,               # días entre la activación del piloto y el regalo:
    dias_max:         30,              #   nuevo = se activó como piloto hasta 30 días antes
    fecha_activacion: "enrolamiento",  # enrolamiento = first_time_enrolled_as_driver
    req_activacion:   true,            # sin fecha de activación no gana
    sin_expulsion:    true,            # expulsión vigente al momento del regalo → no gana
    sin_suspension:   true,            # suspensión vigente al momento del regalo → no gana
    tolerancia_min:   10,              # cobro de PiPro a ± N min del regalo = se le cobró (falla)
  }.freeze

  FECHAS_ACTIVACION = {
    "enrolamiento" => "parseDateTimeBestEffortOrNull(toString(p.first_time_enrolled_as_driver))",
    "registro"     => "parseDateTimeBestEffortOrNull(toString(p.created_at))",
    "actual"       => "parseDateTimeBestEffortOrNull(toString(p.finished_enrollment_at))",
    "primera"      => "nullIf(a1.primera_activacion_piloto, toDateTime(0))",
    "segunda"      => "nullIf(a1.segunda_activacion_piloto, toDateTime(0))",
  }.freeze
  FECHAS_ACTIVACION_TXT = {
    "enrolamiento" => "primera activación como piloto", "registro" => "creación de la cuenta",
    "actual" => "fecha de activación actual",
    "primera" => "1ª activación", "segunda" => "2ª activación",
  }.freeze

  ESTADOS = {
    "BIEN PAGADO" => "bien",
    "SIN DERECHO" => "bien",
    "MAL PAGADO"  => "mal",
    "NO PAGADO"   => "mal",
  }.freeze

  # Free trial = beneficio automático sin plan (ver cabecera).
  FREE_TRIAL_WHERE = "_sdc_deleted_at IS NULL AND benefit_type_cd = 0 AND activation_trigger_cd = 0 " \
                     "AND ifNull(toString(driver_pro_plan_id), '') = ''"

  # ⚠️ En ClickHouse un alias del SELECT le gana a la columna del mismo nombre
  # en TODO el nivel de la query. Por eso calculo expone act_dt / act1_dt /
  # act2_dt / moneda_pais y la salida final los renombra: si la salida usara
  # el mismo nombre (activacion_piloto…), las condiciones evaluarían el texto
  # ya formateado ('' nunca es NULL) en vez de la fecha.
  SQL = <<~SQL.freeze
    WITH
    -- Free trial activados en el rango (o de los IDs buscados).
    regalos_rango AS (
        SELECT
            toString(_id)       AS ben_id,
            toString(driver_id) AS id_driver,
            granted_at,
            ifNull(toString(benefit_type_cd), '')       AS tipo_cd,
            ifNull(toString(activation_trigger_cd), '') AS trigger_cd,
            ifNull(toString(geo_fence_id), '')          AS geo_id,
            round(dateDiff('second', granted_at, expires_at) / 86400.0, 2) AS dias
        FROM picapmongoprod.driver_pro_benefits FINAL
        WHERE #{FREE_TRIAL_WHERE}
          AND %{filtro_beneficio}
    ),
    -- Un piloto = una fila: su primer free trial del rango (y cuántos recibió).
    regalo_piloto AS (
        SELECT
            id_driver,
            min(granted_at)                 AS regalo_at,
            argMin(dias, granted_at)        AS dias_regalo,
            argMin(tipo_cd, granted_at)     AS regalo_tipo,
            argMin(trigger_cd, granted_at)  AS regalo_trigger,
            argMin(geo_id, granted_at)      AS regalo_geo,
            count()                         AS n_regalos
        FROM regalos_rango
        WHERE id_driver != ''
        GROUP BY id_driver
    ),
    -- Free trial que el piloto ya había recibido ANTES (el regalo es uno solo).
    trials_previos AS (
        SELECT r.id_driver AS id_driver,
               countIf(t.granted_at < r.regalo_at - INTERVAL 1 HOUR) AS previos
        FROM regalo_piloto AS r
        INNER JOIN (
            SELECT toString(driver_id) AS id_driver, granted_at
            FROM picapmongoprod.driver_pro_benefits FINAL
            WHERE #{FREE_TRIAL_WHERE}
              AND toString(driver_id) IN (SELECT id_driver FROM regalo_piloto)
        ) AS t ON t.id_driver = r.id_driver
        GROUP BY r.id_driver
    ),
    -- Servicios terminados como conductor ANTES del regalo: si ya los tenía,
    -- era piloto antiguo aunque first_time_enrolled_as_driver diga otra cosa
    -- (a 119 de 957 pilotos de oct-2026 ese campo se les reescribió con la
    -- fecha del regalo).
    servicios_previos AS (
        SELECT r.id_driver AS id_driver,
               countIf(b.creado < r.regalo_at - INTERVAL 1 DAY) AS servicios,
               minIf(b.creado, b.creado < r.regalo_at - INTERVAL 1 DAY) AS primer_servicio
        FROM regalo_piloto AS r
        INNER JOIN (
            SELECT toString(driver_id) AS id_driver, created_at AS creado
            FROM picapmongoprod.bookings
            WHERE status_cd IN (4, 107, 108)
              AND toString(driver_id) IN (SELECT id_driver FROM regalo_piloto)
            LIMIT 1 BY _id
        ) AS b ON b.id_driver = r.id_driver
        GROUP BY r.id_driver
    ),
    -- Moneda de la ciudad donde se otorgó el regalo (g_country del perfil no
    -- es confiable: hay pilotos de Bogotá con 'PY').
    moneda_geo AS (
        SELECT toString(ci._id) AS geo_id, ifNull(toString(co.default_money_iso), '') AS moneda
        FROM picapmongoprod.cities AS ci FINAL
        ANY LEFT JOIN picapmongoprod.countries AS co FINAL ON co._id = ci._country_id
        WHERE toString(ci._id) IN (SELECT regalo_geo FROM regalo_piloto)
    ),
    -- Cobros de PiPro (checkout = débito) alrededor de los regalos. Sin FINAL:
    -- se acota por created_at y se deduplica por _id.
    compras AS (
        SELECT tx_id, id_driver, creacion_tx, valor_tx, moneda_tx, comp_plan_id
        FROM (
            SELECT
                toString(wat._id)         AS tx_id,
                toString(wa.passenger_id) AS id_driver,
                wat.created_at            AS creacion_tx,
                abs(toFloat64OrZero(JSONExtractString(ifNull(wat.amount, ''), 'cents')) / 100) AS valor_tx,
                JSONExtractString(ifNull(wat.amount, ''), 'currency_iso') AS moneda_tx,
                ifNull(toString(wat.driver_pro_plan_id), '') AS comp_plan_id
            FROM picapmongoprod.wallet_account_transactions AS wat
            ANY LEFT JOIN picapmongoprod.wallet_accounts AS wa FINAL ON wa._id = wat.account_id
            WHERE wat._type = 'WalletAccountTransactionDriverProPlanCheckout'
              AND toFloat64OrZero(JSONExtractString(ifNull(wat.amount, ''), 'cents')) < 0
              AND wat.created_at >= (SELECT min(regalo_at) FROM regalo_piloto) - INTERVAL 1 DAY
              AND wat.created_at <= (SELECT max(regalo_at) FROM regalo_piloto) + INTERVAL 1 DAY
        )
        WHERE id_driver IN (SELECT id_driver FROM regalo_piloto)
        LIMIT 1 BY tx_id
    ),
    cobros_regalo AS (
        SELECT
            r.id_driver AS id_driver,
            countIf(c.tx_id != '' AND abs(dateDiff('minute', r.regalo_at, c.creacion_tx)) <= %{tolerancia}) AS n_cobros,
            sumIf(c.valor_tx, c.tx_id != '' AND abs(dateDiff('minute', r.regalo_at, c.creacion_tx)) <= %{tolerancia}) AS valor_cobrado,
            minIf(c.creacion_tx, c.tx_id != '' AND abs(dateDiff('minute', r.regalo_at, c.creacion_tx)) <= %{tolerancia}) AS cobro_dt,
            argMinIf(c.comp_plan_id, c.creacion_tx, c.tx_id != '' AND abs(dateDiff('minute', r.regalo_at, c.creacion_tx)) <= %{tolerancia}) AS cobro_plan_id,
            argMinIf(c.moneda_tx, c.creacion_tx, c.tx_id != '' AND abs(dateDiff('minute', r.regalo_at, c.creacion_tx)) <= %{tolerancia}) AS cobro_moneda
        FROM regalo_piloto AS r
        LEFT JOIN compras AS c ON c.id_driver = r.id_driver
        GROUP BY r.id_driver
    ),
    historial_piloto AS (
        SELECT
            toString(_id) AS id_driver,
            _sdc_batched_at AS version_ts,
            driver_enrollment_status_cd AS status_cd,
            parseDateTimeBestEffortOrNull(toString(finished_enrollment_at)) AS fin_enroll,
            parseDateTimeBestEffortOrNull(toString(updated_at)) AS updated
        FROM picapmongoprod.passengers
        WHERE toString(_id) IN (SELECT id_driver FROM regalo_piloto)
    ),
    historial_ordenado AS (
        SELECT *,
               row_number() OVER (PARTITION BY id_driver ORDER BY version_ts ASC, fin_enroll ASC) AS rn
        FROM historial_piloto
    ),
    con_anterior AS (
        SELECT a.*, b.status_cd AS status_anterior
        FROM historial_ordenado AS a
        LEFT JOIN historial_ordenado AS b ON a.id_driver = b.id_driver AND a.rn = b.rn + 1
    ),
    activaciones AS (
        SELECT *,
               row_number() OVER (PARTITION BY id_driver ORDER BY version_ts ASC, fin_enroll ASC) AS n_activacion
        FROM con_anterior
        WHERE status_cd = 3 AND ifNull(status_anterior, 0) != 3
    ),
    activaciones_1_2 AS (
        SELECT
            id_driver,
            minIf(coalesce(fin_enroll, toDateTime(version_ts)), n_activacion = 1) AS primera_activacion_piloto,
            minIf(coalesce(fin_enroll, toDateTime(version_ts)), n_activacion = 2) AS segunda_activacion_piloto
        FROM activaciones
        GROUP BY id_driver
    ),
    planes AS (
        SELECT
            toString(_id) AS pl_id,
            ifNull(days, 0) + ifNull(weeks, 0) * 7
                            + ifNull(months, 0) * 30
                            + ifNull(years, 0) * 365 AS plan_dias,
            ifNull(toString(subtitle), '') AS plan_nombre
        FROM picapmongoprod.driver_pro_plans FINAL
    ),
    -- Vigencia por ESTADO: status_cd 1 = vigente, 2 = levantada. Al levantar
    -- una suspensión indefinida o una expulsión, ends_at (+100 años) no cambia:
    -- solo pasa a status_cd 2 y updated_at queda con la fecha en que se levantó
    -- (constatado 2026-10-21). Por fechas, 77 de 91 bloqueos de sep–oct 2026
    -- salían vigentes ya levantados. Estado y updated_at: los de la última
    -- versión sincronizada.
    bloqueos AS (
        SELECT
            user_id,
            suspension_id,
            max(permanent_flag)               AS permanent_flag,
            min(starts)                       AS starts,
            argMax(ends, version_ts)          AS ends,
            argMax(estado_cd, version_ts)     AS estado_cd,
            argMax(actualizado, version_ts)   AS actualizado
        FROM (
            SELECT
                toString(passenger_id) AS user_id,
                toString(_id)          AS suspension_id,
                multiIf(lower(ifNull(toString(permanent), '')) IN ('true', '1'), 1, 0) AS permanent_flag,
                parseDateTimeBestEffortOrNull(toString(starts_at)) AS starts,
                parseDateTimeBestEffortOrNull(toString(ends_at))   AS ends,
                ifNull(toString(status_cd), '')                    AS estado_cd,
                parseDateTimeBestEffortOrNull(toString(updated_at)) AS actualizado,
                _sdc_batched_at                                    AS version_ts
            FROM picapmongoprod.passenger_suspensions
            WHERE toString(passenger_id) IN (SELECT id_driver FROM regalo_piloto)
            UNION ALL
            SELECT
                toString(driver_id) AS user_id,
                toString(_id)       AS suspension_id,
                multiIf(ifNull(permanent, false) = true, 1, 0) AS permanent_flag,
                parseDateTimeBestEffortOrNull(toString(starts_at)) AS starts,
                parseDateTimeBestEffortOrNull(toString(ends_at))   AS ends,
                ifNull(toString(status_cd), '')                    AS estado_cd,
                parseDateTimeBestEffortOrNull(toString(updated_at)) AS actualizado,
                _sdc_batched_at                                    AS version_ts
            FROM picapmongoprod.driver_suspensions
            WHERE toString(driver_id) IN (SELECT id_driver FROM regalo_piloto)
        )
        GROUP BY user_id, suspension_id
    ),
    -- Bloqueos vigentes en el momento del REGALO: ya había empezado y sigue
    -- en estado 1, o se levantó (estado 2) después del regalo.
    estado_al_regalo AS (
        SELECT
            r.id_driver AS id_driver,
            countIf(b.permanent_flag = 1
                    AND b.starts <= r.regalo_at
                    AND (b.estado_cd = '1' OR (b.estado_cd = '2' AND b.actualizado > r.regalo_at))) AS expulsiones_vigentes,
            countIf(b.permanent_flag = 0
                    AND b.starts <= r.regalo_at
                    AND (b.estado_cd = '1' OR (b.estado_cd = '2' AND b.actualizado > r.regalo_at))
                    AND (b.ends IS NULL OR b.ends >= r.regalo_at))    AS suspensiones_vigentes
        FROM regalo_piloto AS r
        LEFT JOIN bloqueos AS b ON b.user_id = r.id_driver
        GROUP BY r.id_driver
    ),
    calculo AS (
        SELECT
            r.id_driver                                  AS id_driver,
            cb.n_cobros                                  AS n_cobros,
            cb.valor_cobrado                             AS valor_cobrado,
            if(cb.n_cobros > 0, cb.cobro_dt, NULL)       AS cobro_at,
            cb.cobro_moneda                              AS cobro_moneda,
            plc.plan_nombre                              AS plan_cobrado,
            plc.plan_dias                                AS plan_cobrado_dias,
            multiIf(ifNull(mg.moneda, '') != '', mg.moneda,
                    ifNull(toString(p.g_country), '') = 'CO', 'COP',
                    ifNull(toString(p.g_country), '') IN ('MX', 'México', 'Mexico'), 'MXN',
                    ifNull(toString(p.g_country), '') = 'NI', 'NIO', ifNull(toString(p.g_country), '') = 'GT', 'GTQ',
                    ifNull(toString(p.g_country), '') = 'PE', 'PEN', cb.cobro_moneda) AS moneda_pais,
            %{expr_activacion}                           AS act_dt,
            ifNull(toString(p.name), '')                 AS nombre,
            ifNull(toString(p.g_country), '')            AS pais,
            ifNull(toString(p.g_adm_area_lv_1), '')      AS ciudad,
            parseDateTimeBestEffortOrNull(toString(p.created_at)) AS registro_dt,
            parseDateTimeBestEffortOrNull(toString(p.driver_plan_ini_date)) AS perfil_ini_dt,
            parseDateTimeBestEffortOrNull(toString(p.driver_plan_end_date)) AS perfil_fin_dt,
            e.expulsiones_vigentes                       AS expulsiones_vigentes,
            e.suspensiones_vigentes                      AS suspensiones_vigentes,
            ifNull(tp.previos, 0)                        AS trials_previos,
            ifNull(sp.servicios, 0)                      AS servicios_previos,
            if(ifNull(sp.servicios, 0) > 0, sp.primer_servicio, NULL) AS primer_servicio_dt,
            round(dateDiff('second', act_dt, r.regalo_at) / 86400.0, 3) AS dias_desde_activacion,
            r.dias_regalo                                AS dias_primer_pipro,
            'REGALADO'                                   AS primer_pipro_origen,
            r.regalo_at                                  AS primer_pipro_granted,
            r.regalo_tipo                                AS primer_pipro_tipo,
            r.regalo_trigger                             AS primer_pipro_trigger,
            r.n_regalos                                  AS n_beneficios,
            a1.primera_activacion_piloto                 AS act1_dt,
            a1.segunda_activacion_piloto                 AS act2_dt
        FROM regalo_piloto AS r
        ANY LEFT JOIN cobros_regalo                 AS cb  ON cb.id_driver = r.id_driver
        ANY LEFT JOIN picapmongoprod.passengers     AS p FINAL ON p._id = r.id_driver
        ANY LEFT JOIN estado_al_regalo              AS e   ON e.id_driver = r.id_driver
        ANY LEFT JOIN trials_previos                AS tp  ON tp.id_driver = r.id_driver
        ANY LEFT JOIN servicios_previos             AS sp  ON sp.id_driver = r.id_driver
        ANY LEFT JOIN moneda_geo                    AS mg  ON mg.geo_id = r.regalo_geo
        ANY LEFT JOIN planes                        AS plc ON plc.pl_id = cb.cobro_plan_id
        ANY LEFT JOIN activaciones_1_2              AS a1  ON a1.id_driver = r.id_driver
    )

    SELECT
        id_driver,
        nombre,
        pais,
        ciudad,
        moneda_pais AS moneda,
        ifNull(formatDateTime(toTimeZone(cobro_at, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS fecha_compra,
        valor_cobrado AS valor_compra,
        plan_cobrado AS plan_compra,
        plan_cobrado_dias AS plan_compra_dias,
        n_cobros AS n_compras_pipro,
        ifNull(formatDateTime(toTimeZone(act_dt, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS activacion_piloto,
        ifNull(formatDateTime(toTimeZone(nullIf(act1_dt, toDateTime(0)), 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS primera_activacion_piloto,
        ifNull(formatDateTime(toTimeZone(nullIf(act2_dt, toDateTime(0)), 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS segunda_activacion_piloto,
        ifNull(formatDateTime(toTimeZone(perfil_ini_dt, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS pipro_inicio_perfil,
        ifNull(formatDateTime(toTimeZone(perfil_fin_dt, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS pipro_fin_perfil,
        ifNull(formatDateTime(toTimeZone(registro_dt, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS fecha_registro,
        toInt64(floor(dateDiff('second', registro_dt, primer_pipro_granted) / 86400.0)) AS dias_registrado,
        dias_desde_activacion,
        expulsiones_vigentes,
        suspensiones_vigentes,
        trials_previos,
        servicios_previos,
        ifNull(formatDateTime(toTimeZone(primer_servicio_dt, 'America/Bogota'), '%Y-%m-%d'), '') AS primer_servicio_piloto,
        ifNull(formatDateTime(toTimeZone(primer_pipro_granted, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS fecha_primer_pipro,
        dias_primer_pipro,
        primer_pipro_tipo,
        primer_pipro_trigger,
        n_beneficios,
        if(%{cond_gana}, 'SI GANABA', 'NO GANABA') AS gana_pipro,
        primer_pipro_origen AS se_le_cargo_pipro,
        if(%{cond_gana}, 'GASTO VALIDO', 'PERDIDA') AS clasificacion,
        arrayStringConcat(arrayFilter(x -> x != '', [
            %{motivos}
        ]), ' | ') AS motivo_no_gana
    FROM calculo
    WHERE id_driver != '' %{filtro_moneda}
    ORDER BY clasificacion DESC, id_driver
    LIMIT 1 BY id_driver
  SQL

  # ── Condiciones de la campaña ───────────────────────────────────────────
  # Normaliza lo que manda el panel (strings de un query string) contra
  # CONDICIONES_DEF. Lo que no tiene forma válida es ParametroInvalido (400):
  # estos valores terminan dentro del SQL, así que se validan, no se escapan.
  def condiciones(raw = {})
    raw = (raw || {}).to_h.transform_keys(&:to_sym)
    c = CONDICIONES_DEF.dup
    entero = lambda do |k, rango, nombre|
      v = raw[k].to_s.strip
      return if v.empty?
      n = Integer(v, exception: false)
      raise QueriesService::ParametroInvalido, "#{nombre} debe ser un entero entre #{rango.min} y #{rango.max}" unless n && rango.cover?(n)
      c[k] = n
    end
    entero.(:umbral,         1..365,     "Días del regalo")
    entero.(:margen_dias,    0..30,      "Margen de días del regalo")
    entero.(:dias_min,       -365..3650, "Días mínimos desde la activación")
    entero.(:dias_max,       -365..3650, "Días máximos desde la activación")
    entero.(:tolerancia_min, 0..1440,    "Tolerancia en minutos")
    raise QueriesService::ParametroInvalido, "Los días mínimos no pueden superar a los máximos" if c[:dias_min] > c[:dias_max]

    fa = raw[:fecha_activacion].to_s.strip
    unless fa.empty?
      raise QueriesService::ParametroInvalido, "Fecha de activación inválida" unless FECHAS_ACTIVACION.key?(fa)
      c[:fecha_activacion] = fa
    end
    %i[req_activacion sin_expulsion sin_suspension].each do |k|
      v = raw[k].to_s.strip.downcase
      next if v.empty?
      raise QueriesService::ParametroInvalido, "Valor inválido para #{k}" unless %w[1 0 true false].include?(v)
      c[k] = %w[1 true].include?(v)
    end
    c
  end

  def condiciones_por_defecto?(c) = c == CONDICIONES_DEF

  def rango_regalo(c) = [c[:umbral] - c[:margen_dias], c[:umbral] + c[:margen_dias]]

  def umbral_txt(c) = c[:margen_dias].zero? ? "#{c[:umbral]} días" : "#{c[:umbral]} ± #{c[:margen_dias]} días"

  # Texto corto para informes y el email.
  def resumen_condiciones(c)
    partes = ["regalo de #{umbral_txt(c)}",
              "regalo entre #{c[:dias_min]} y #{c[:dias_max]} días desde la #{FECHAS_ACTIVACION_TXT[c[:fecha_activacion]]}",
              "sin servicios previos como piloto, cobro ni free trial previo"]
    bloq = [("sin expulsión" if c[:sin_expulsion]), ("sin suspensión" if c[:sin_suspension])].compact
    partes << (bloq.size == 2 ? "sin expulsión ni suspensión" : bloq.first) unless bloq.empty?
    partes << "no exige fecha de activación" unless c[:req_activacion]
    partes << "cobro de PiPro a ±#{c[:tolerancia_min]} min = falla"
    partes.join(" · ")
  end

  def cond_gana(c)
    lo, hi   = rango_regalo(c)
    ventana  = "dias_desde_activacion >= #{c[:dias_min]} AND dias_desde_activacion <= #{c[:dias_max]}"
    [
      "n_cobros = 0",
      "trials_previos = 0",
      "servicios_previos = 0",
      ("expulsiones_vigentes = 0" if c[:sin_expulsion]),
      ("suspensiones_vigentes = 0" if c[:sin_suspension]),
      c[:req_activacion] ? "act_dt IS NOT NULL AND #{ventana}" : "(act_dt IS NULL OR (#{ventana}))",
      "dias_primer_pipro IS NOT NULL AND round(dias_primer_pipro) BETWEEN #{lo} AND #{hi}",
    ].compact.join("\n            AND ")
  end

  def motivos_sql(c)
    lo, hi = rango_regalo(c)
    [
      "if(n_cobros > 0, concat('se le cobro ', toString(toInt64(round(valor_cobrado))), ' ', cobro_moneda,
               ' de PiPro al activarlo: no debio tomarse como regalo'), '')",
      "if(trials_previos > 0, concat('ya habia recibido ', toString(trials_previos), ' free trial antes'), '')",
      "if(servicios_previos > 0, concat('ya era piloto: ', toString(servicios_previos), ' servicios antes del regalo (el primero el ',
               formatDateTime(toTimeZone(primer_servicio_dt, 'America/Bogota'), '%Y-%m-%d'), ')'), '')",
      ("if(expulsiones_vigentes > 0,  'estaba expulsado', '')" if c[:sin_expulsion]),
      ("if(suspensiones_vigentes > 0, 'estaba suspendido', '')" if c[:sin_suspension]),
      ("if(act_dt IS NULL, 'sin fecha de activacion como piloto', '')" if c[:req_activacion]),
      "if(act_dt IS NOT NULL AND dias_desde_activacion > #{c[:dias_max]},
               concat('no era nuevo (', toString(toInt64(ceil(dias_desde_activacion))), ' dias desde activacion)'), '')",
      "if(act_dt IS NOT NULL AND dias_desde_activacion < #{c[:dias_min]},
               concat('se activo como piloto ', toString(toInt64(ceil(-dias_desde_activacion))), ' dias despues del regalo'), '')",
      "if(dias_primer_pipro IS NULL, 'sin registro en driver_pro_benefits', '')",
      "if(dias_primer_pipro IS NOT NULL
               AND round(dias_primer_pipro) NOT BETWEEN #{lo} AND #{hi},
               concat('el regalo fue de ',
                      toString(toInt64(round(dias_primer_pipro))), ' dias, no de #{umbral_txt(c).sub(' días', '')}'), '')",
    ].compact.join(",\n            ")
  end

  # ── Consulta ────────────────────────────────────────────────────────────
  # Todos los valores llegan ya validados por el controller (fechas con
  # fecha!, moneda con opcion!, ids contra ID_RE, condiciones con condiciones).
  def consultar(desde:, hasta:, base: BASE_DEF, cond: CONDICIONES_DEF, ids: [], moneda: "")
    filtro_beneficio =
      if ids.any?
        "toString(driver_id) IN (#{ids.map { |i| "'#{i}'" }.join(', ')})"
      else
        "toDate(toTimeZone(granted_at, 'America/Bogota')) BETWEEN toDate('#{desde}') AND toDate('#{hasta}')"
      end
    filtro_moneda = moneda.to_s.empty? ? "" : "AND moneda = '#{QueriesService.lit(moneda)}'"

    sql = QueriesService.format(SQL, filtro_beneficio: filtro_beneficio, filtro_moneda: filtro_moneda,
                                     cond_gana: cond_gana(cond), motivos: motivos_sql(cond),
                                     tolerancia: cond[:tolerancia_min],
                                     expr_activacion: FECHAS_ACTIVACION.fetch(cond[:fecha_activacion]))
    # Un piloto = una fila. LIMIT 1 BY ya lo garantiza en la query; se repite
    # aquí normalizando el ID (mayúsculas/espacios) por si llega con otra forma.
    filas = ClickhouseClient.query(sql, timeout: 600)
    filas.each { |f| f["id_driver"] = f["id_driver"].to_s.strip.downcase }
    unicas = filas.uniq { |f| f["id_driver"] }
    Rails.logger.warn("[RegalosPipro] #{filas.size - unicas.size} filas duplicadas descartadas") if defined?(Rails) && unicas.size < filas.size
    unicas.map { |f| enriquecer(f, cond) }
  end

  # ── Estado de pago, categoría y observación por piloto ─────────────────
  # Sin join_use_nulls, un LEFT JOIN sin pareja deja '' o 1970-01-01 en vez de
  # NULL (y minIf sin filas, igual): se limpian antes de clasificar.
  FECHAS = %w[fecha_primer_pipro activacion_piloto primera_activacion_piloto segunda_activacion_piloto
              pipro_inicio_perfil pipro_fin_perfil fecha_compra fecha_registro].freeze

  def enriquecer(f, cond = CONDICIONES_DEF)
    FECHAS.each { |k| f[k] = "" if f[k].to_s.start_with?("1970") }
    f["se_le_cargo_pipro"] = "SIN BENEFICIO" if f["se_le_cargo_pipro"].to_s.empty?
    # valor_compra = lo cobrado de PiPro al activar el regalo (positivo).
    f["valor_compra"]      = f["valor_compra"].to_f.abs
    f["valor_plan_regalo"] = VALOR_REGALO.fetch(f["moneda"].to_s, 0)
    dias_act  = f["dias_desde_activacion"]
    nuevo     = if f["activacion_piloto"].to_s.empty? || dias_act.nil?
                  !cond[:req_activacion]
                else
                  dias_act.to_f.between?(cond[:dias_min], cond[:dias_max])
                end
    sin_bloq  = (!cond[:sin_expulsion] || f["expulsiones_vigentes"].to_i.zero?) &&
                (!cond[:sin_suspension] || f["suspensiones_vigentes"].to_i.zero?)
    regalado  = f["se_le_cargo_pipro"] == "REGALADO"
    estado =
      if f["clasificacion"] == "GASTO VALIDO" then "BIEN PAGADO"
      elsif f["clasificacion"] == "PERDIDA"   then "MAL PAGADO"
      elsif nuevo && sin_bloq && !regalado    then "NO PAGADO"
      else "SIN DERECHO"
      end

    redondear!(f)
    f.merge(
      "estado_pago"    => estado,
      "categoria"      => ESTADOS[estado],
      "valor_regalo"   => valor_regalo(f).round,
      "motivo_gana"    => f["gana_pipro"] == "SI GANABA" ? motivo_gana(f, cond) : "",
      "observacion"    => observacion(estado, f, cond),
    )
  end

  # Valores y días enteros para mostrar, sumar y exportar. Se hace DESPUÉS de
  # clasificar: la ventana de días usa el valor exacto (30,4 días no es "≤ 30").
  def redondear!(f)
    %w[valor_compra valor_plan_regalo].each { |k| f[k] = f[k].to_f.round }
    %w[dias_desde_activacion dias_primer_pipro].each { |k| f[k] = f[k].to_f.round unless f[k].nil? }
    %w[n_compras_pipro n_beneficios expulsiones_vigentes suspensiones_vigentes trials_previos servicios_previos plan_compra_dias].each { |k| f[k] = f[k].to_i }
    f
  end

  # Costo del PiPro regalado: el free trial no trae plan ni precio; se valora
  # con el plan semanal de su moneda (VALOR_REGALO, $14.000 en COP).
  def valor_regalo(f)
    return 0 unless f["se_le_cargo_pipro"] == "REGALADO"
    f["valor_plan_regalo"].to_f
  end

  def motivo_gana(f, cond)
    act = f["dias_desde_activacion"].nil? ? "sin fecha de activación" : "#{f['dias_desde_activacion'].to_f.round} días entre su activación y el regalo"
    "Piloto nuevo (#{act}), sin cobro y regalo de #{umbral_txt(cond)}"
  end

  def observacion(estado, f, cond)
    umbral = umbral_txt(cond)
    motivo = f["motivo_no_gana"].to_s
    case estado
    when "BIEN PAGADO"
      "Cumplía las condiciones y se le regaló el PiPro de #{umbral}."
    when "MAL PAGADO"
      "Se le regaló el PiPro sin cumplir: #{motivo.empty? ? 'sin motivo registrado' : motivo}."
    when "NO PAGADO"
      "Cumplía las condiciones del piloto y no recibió regalo: su primer PiPro fue " \
        "#{f['se_le_cargo_pipro'].to_s.downcase}#{f['dias_primer_pipro'].nil? ? '' : " (#{f['dias_primer_pipro']} días)"}."
    else
      "No le correspondía y no se le regaló#{motivo.empty? ? '' : ": #{motivo}"}."
    end
  end

  # ── Filtros que no van a ClickHouse (ciudad / categoría / estado) ───────
  def filtrar(filas, ciudad: "", categoria: "", estado: "")
    filas.select do |f|
      (ciudad.empty?    || clave_ciudad(f["ciudad"]) == clave_ciudad(ciudad)) &&
        (categoria.empty? || f["categoria"] == categoria) &&
        (estado.empty?    || f["estado_pago"] == estado)
    end
  end

  # La misma ciudad llega escrita de varias formas (Bogota, Bogotá D.C, …):
  # se compara sin tildes, mayúsculas ni puntuación, y toda Bogotá es una.
  # Espejo de _rpCiudadClave (regalos_pipro.js).
  def clave_ciudad(ciudad)
    k = ciudad.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "").downcase.gsub(/[^a-z0-9]/, "")
    k.match?(/\A(santafede)?bogota/) ? "bogota" : k
  end

  # ── Estadísticas (pantalla, Excel y email usan las mismas) ──────────────
  def estadisticas(filas, cond = CONDICIONES_DEF)
    regalados = filas.select { |f| f["se_le_cargo_pipro"] == "REGALADO" }
    ganaron   = filas.select { |f| f["gana_pipro"] == "SI GANABA" }
    {
      kpis: {
        pilotos:        filas.size,
        ganaron:        ganaron.size,
        no_ganaron:     filas.size - ganaron.size,
        regalos:        regalados.size,
        valor_regalos:  regalados.sum { |f| f["valor_regalo"].to_f }.round,
        bien:           filas.count { |f| f["categoria"] == "bien" },
        mal:            filas.count { |f| f["categoria"] == "mal" },
        bien_pagados:   filas.count { |f| f["estado_pago"] == "BIEN PAGADO" },
        mal_pagados:    filas.count { |f| f["estado_pago"] == "MAL PAGADO" },
        no_pagados:     filas.count { |f| f["estado_pago"] == "NO PAGADO" },
        sin_derecho:    filas.count { |f| f["estado_pago"] == "SIN DERECHO" },
        valor_perdida:  filas.select { |f| f["estado_pago"] == "MAL PAGADO" }.sum { |f| f["valor_regalo"].to_f }.round,
      },
      regalos_mes: regalos_por_mes(regalados),
      motivos_no_gana: motivos(filas.reject { |f| f["gana_pipro"] == "SI GANABA" }, cond),
      motivos_gana: ganaron.empty? ? [] : [{ motivo: "Cumplió las condiciones: #{resumen_condiciones(cond)}", pilotos: ganaron.size }],
      ciudades: por_ciudad(filas),
      monedas: filas.map { |f| f["moneda"].to_s }.reject(&:empty?).uniq.sort,
    }
  end

  def regalos_por_mes(regalados)
    regalados.group_by { |f| f["fecha_primer_pipro"].to_s[0, 7] }.map do |mes, fs|
      {
        mes:       mes.empty? ? "Sin fecha" : mes,
        regalos:   fs.size,
        valor:     fs.sum { |f| f["valor_regalo"].to_f }.round,
        validos:   fs.count { |f| f["estado_pago"] == "BIEN PAGADO" },
        perdida:   fs.count { |f| f["estado_pago"] == "MAL PAGADO" },
        valor_perdida: fs.select { |f| f["estado_pago"] == "MAL PAGADO" }.sum { |f| f["valor_regalo"].to_f }.round,
      }
    end.sort_by { |r| r[:mes] }.reverse
  end

  # Un piloto puede tener varios motivos ("estaba suspendido | no era nuevo…");
  # cada uno cuenta. Se quitan los números para agrupar el mismo motivo.
  def motivos(filas, cond = CONDICIONES_DEF)
    filas.flat_map { |f| f["motivo_no_gana"].to_s.split(" | ") }
         .map { |m| normalizar_motivo(m, cond) }
         .reject(&:empty?)
         .tally.map { |m, n| { motivo: m, pilotos: n } }
         .sort_by { |r| -r[:pilotos] }
  end

  def normalizar_motivo(m, cond = CONDICIONES_DEF)
    case m
    when /\Ano era nuevo/          then "no era nuevo (más de #{cond[:dias_max]} días desde activación)"
    when /\Ael regalo fue de/      then "regalo de duración distinta al umbral"
    when /\Ase le cobro/           then "se le cobró PiPro al activarlo (no es regalo)"
    when /\Aya habia recibido/     then "ya había recibido un free trial antes"
    when /\Aya era piloto/         then "ya era piloto (tenía servicios antes del regalo)"
    when /\Ase activo como piloto/ then "se activó como piloto después del regalo"
    else m.strip
    end
  end

  def por_ciudad(filas)
    filas.group_by { |f| f["ciudad"].to_s.empty? ? "Sin ciudad" : f["ciudad"] }.map do |ciudad, fs|
      {
        ciudad:      ciudad,
        pilotos:     fs.size,
        ganaron:     fs.count { |f| f["gana_pipro"] == "SI GANABA" },
        no_ganaron:  fs.count { |f| f["gana_pipro"] != "SI GANABA" },
        regalos:     fs.count { |f| f["se_le_cargo_pipro"] == "REGALADO" },
        bien:        fs.count { |f| f["categoria"] == "bien" },
        mal:         fs.count { |f| f["categoria"] == "mal" },
        mal_pagados: fs.count { |f| f["estado_pago"] == "MAL PAGADO" },
        no_pagados:  fs.count { |f| f["estado_pago"] == "NO PAGADO" },
        valor_regalos: fs.sum { |f| f["valor_regalo"].to_f }.round,
      }
    end.sort_by { |r| -r[:pilotos] }
  end
end
