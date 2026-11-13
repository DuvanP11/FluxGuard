# app/services/queries_service.rb
# Queries SQL — paridad con api.py Python + auxiliares para Rails.
#
# Módulos cubiertos en este archivo:
#   ✅ Evasión:      BASE_CTE + Q_KPIS + Q_TENDENCIA + Q_CIUDADES + Q_TOP_DRIVERS (paridad EXACTA Python)
#   ✅ Auth:         Q_USER_BY_USUARIO, Q_ALL_USERS
#   ✅ Wallet:       Q_WALLET (paridad Python, usa WalletAccountTransactionFraudCommission)
#   ✅ Recuperación: Q_WALLET_BY_DRIVER, Q_RESUMEN_PERIODO
#   ✅ RF:           Q_RF_RESUMEN, Q_RF_DETALLE
#   ⚠️  Stubs (se reescribirán en sus bloques): Q_ESTAFA, Q_BLOQUEOS, Q_RECAUDOS,
#       Q_PAGOS_STATS, TC_BASE_CTE, Q_AUDITORIA_COMISIONES
#
# Helpers públicos:
#   QueriesService.format(sql, **vars)
#   QueriesService.cte_con_pais(iso_pais, moneda = nil)
#   QueriesService.tasa_para(pais = nil)

module QueriesService

  # ════════════════════════════════════════════════════════════════════════
  # Configuración de país y tasas
  # ════════════════════════════════════════════════════════════════════════
  PAIS_A_ISO = {
    "Colombia"  => "CO", "Mexico" => "MX", "México" => "MX",
    "Nicaragua" => "NI", "Guatemala" => "GT", "Peru" => "PE",
    "Perú"      => "PE", "Ecuador" => "EC",
    "CO" => "CO", "MX" => "MX", "NI" => "NI", "GT" => "GT", "PE" => "PE", "EC" => "EC",
  }.freeze

  TASAS_PAIS = {
    "Colombia"  => 0.10, "Mexico" => 0.10, "Nicaragua" => 0.10, "Guatemala" => 0.10,
    "CO" => 0.10, "MX" => 0.10, "NI" => 0.10, "GT" => 0.10,
  }.freeze
  TASA_DEFAULT = 0.10

  # ════════════════════════════════════════════════════════════════════════
  # Helpers
  # ════════════════════════════════════════════════════════════════════════

  # Reemplaza %{key} por valor con gsub manual (evita Kernel#format que
  # se rompe con % en patrones LIKE de SQL).
  # Literal de string SEGURO para meter entre comillas simples en SQL de
  # ClickHouse. Hay que escapar la barra invertida además de la comilla: en CH
  # `\'` también cierra el escape, así que `gsub("'", "''")` solo NO alcanza
  # (`\'` → `\''` reabre la inyección). Incidente 2026-10-01: el registro
  # público metía nombre/email crudos y alguien coló una fila con rol admin.
  def self.lit(v)
    v.to_s.gsub("\\") { "\\\\" }.gsub("'") { "\\'" }
  end

  # Como `format`, pero cada valor entra ESCAPADO con `lit` y sustituido con la
  # forma de bloque. Ojo: `format` usa `gsub!(patrón, valor)` y en Ruby un `\'`
  # dentro del valor de reemplazo es una referencia ("lo que sigue al match"):
  # pasarle un valor ya escapado con `lit` lo corrompe. Para todo dato que
  # venga del usuario (usuario, nombre, email, rol) usar format_lit.
  #
  # v3.3.171 (revisión post-incidente): sustitución en UNA sola pasada. La
  # versión anterior reemplazaba clave por clave sobre el string ya construido,
  # así que un valor del usuario que contuviera `%{otra_clave}` se expandía en
  # la vuelta siguiente DENTRO del literal ya escapado y rompía las comillas.
  # Ahora cada `%{k}` del SQL original se resuelve una vez y lo insertado nunca
  # se vuelve a escanear. Claves desconocidas se dejan intactas.
  PLACEHOLDER_RE = /%\{(\w+)\}/

  def self.format_lit(sql, **vars)
    sql.gsub(PLACEHOLDER_RE) do
      m = Regexp.last_match
      k = m[1].to_sym
      vars.key?(k) ? lit(vars[k]) : m[0]
    end
  end

  # ⚠️ v3.3.170: la sustitución va en forma de BLOQUE, no de 2 argumentos.
  # `gsub!(patrón, string)` interpreta en el reemplazo las backreferences de Ruby
  # (`\'`, `\\`, `\0`, `\&`…). Un valor ya escapado con `lit` contiene `\'` y
  # `\\`, así que la forma de 2 argumentos los COLAPSA y reabre la inyección que
  # `lit` había cerrado (p.ej. `col = 'zzz\\'` terminaba como `col = 'zzz\'`, con
  # la comilla de cierre escapada). La forma de bloque inserta el valor literal,
  # sin tocar las barras. Verificado con el repro del incidente 2026-10-01.
  # v3.3.171: una sola pasada (ver format_lit) — un `%{x}` dentro de un valor ya
  # insertado NO se re-expande.
  def self.format(sql, **vars)
    sql.gsub(PLACEHOLDER_RE) do
      m = Regexp.last_match
      k = m[1].to_sym
      vars.key?(k) ? vars[k].to_s : m[0]
    end
  end

  # ════════════════════════════════════════════════════════════════════════
  # Validadores de entrada (incidente 2026-10-01)
  # ════════════════════════════════════════════════════════════════════════
  # `lit` escapa, pero escapar NO es la primera línea de defensa para un dato
  # que tiene una forma conocida. Una fecha solo puede ser una fecha: si llega
  # otra cosa, es un intento de inyección y se rechaza con 400, no se escapa y
  # se consulta igual. Así el ataque queda en la auditoría en vez de pasar
  # silencioso.
  #
  # Todos lanzan ParametroInvalido, que ApplicationController traduce a 400.
  class ParametroInvalido < StandardError; end

  FECHA_RE      = /\A\d{4}-\d{2}-\d{2}\z/
  FECHA_HORA_RE = /\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2})?\z/
  # Identificador SQL (nombre de tabla/columna). Se usa donde el valor NO puede
  # ir entre comillas y por lo tanto `lit` no sirve de nada.
  IDENTIFICADOR_RE = /\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  # Fecha YYYY-MM-DD. Valida forma Y que exista en el calendario (2026-02-31 no).
  def self.fecha!(valor, campo: "fecha")
    s = valor.to_s.strip
    raise ParametroInvalido, "El parámetro '#{campo}' debe tener formato AAAA-MM-DD" unless s.match?(FECHA_RE)
    begin
      Date.strptime(s, "%Y-%m-%d")
    rescue ArgumentError
      raise ParametroInvalido, "El parámetro '#{campo}' no es una fecha real: #{s}"
    end
    s
  end

  # Fecha con hora opcional. Normaliza el separador a espacio para ClickHouse.
  def self.fecha_hora!(valor, campo: "fecha")
    s = valor.to_s.strip
    return fecha!(s, campo: campo) if s.match?(FECHA_RE)
    raise ParametroInvalido, "El parámetro '#{campo}' debe ser AAAA-MM-DD o AAAA-MM-DDTHH:MM" unless s.match?(FECHA_HORA_RE)
    s.tr("T", " ")
  end

  # Valor que debe pertenecer a un conjunto cerrado. Para todo lo que es una
  # opción de un menú (país, moneda, tipo de servicio, estado, severidad): si no
  # está en la lista no se escapa, se rechaza.
  def self.opcion!(valor, permitidos, campo: "parámetro", permitir_vacio: true)
    s = valor.to_s.strip
    return "" if s.empty? && permitir_vacio
    unless permitidos.include?(s)
      raise ParametroInvalido, "Valor inválido para '#{campo}'. Opciones: #{permitidos.to_a.join(', ')}"
    end
    s
  end

  # Nombre de tabla/columna que se interpola FUERA de comillas.
  def self.identificador!(valor, campo: "identificador")
    s = valor.to_s.strip
    raise ParametroInvalido, "Identificador SQL inválido en '#{campo}'" unless s.match?(IDENTIFICADOR_RE)
    s
  end

  # Entero acotado — para LIMIT/OFFSET y umbrales que vienen del front.
  def self.entero!(valor, campo: "número", min: 0, max: 1_000_000, default: nil)
    s = valor.to_s.strip
    return default if s.empty? && !default.nil?
    raise ParametroInvalido, "El parámetro '#{campo}' debe ser un número entero" unless s.match?(/\A-?\d+\z/)
    n = s.to_i
    raise ParametroInvalido, "El parámetro '#{campo}' debe estar entre #{min} y #{max}" unless n.between?(min, max)
    n
  end

  # Monedas ISO que maneja el portal. Cerrado a propósito: `moneda` entraba
  # cruda en cte_con_pais ('#{moneda}') y era un punto de inyección vivo.
  MONEDAS = %w[COP MXN NIO GTQ PEN USD].freeze
  TIPOS_SERVICIO = ["", "todos", "sin_mensajeria", "solo_mensajeria"].freeze

  # Inyecta filtro de país/moneda/tipo de servicio en BASE_CTE (replica .replace() de Python).
  #
  # v3.3.134 — `tipo_servicio` es nuevo, y con él BASE_CTE dejó de excluir
  # Mensajería en duro. El motivo, medido contra la base del proceso que cobra
  # (julio 2026):
  #
  #   Excel del cobro   475.743 servicios · 2.776 confirmadas · 33.726 probables
  #   Portal            365.844 servicios · 1.711 confirmadas · 19.391 probables
  #   Excel SIN Mensajería        350.847 · 1.724 confirmadas · 18.770 probables
  #
  # O sea: la diferencia ERA Mensajería, entera. El portal escondía 124.896
  # servicios y con ellos 1.052 evasiones confirmadas que igual se le cobraban
  # al piloto. Peor: Q_WALLET nunca aplicó esa exclusión, así que el panel de
  # cobros contaba 1.109 evasores en Colombia mientras el KPI de arriba mostraba
  # 716 en todos los países — dos universos en la misma pantalla.
  #
  # Ahora entra todo por defecto y recortar es una decisión explícita de quien
  # consulta:
  #   nil / "" / "todos" → todos los tipos de servicio
  #   "sin_mensajeria"   → excluye Mensajería (el comportamiento viejo)
  #   "solo_mensajeria"  → únicamente Mensajería
  #   cualquier otro     → ese type_service exacto
  # v3.3.170 (incidente 2026-10-01): `iso_pais` y `moneda` entraban CRUDOS entre
  # comillas simples. `iso_pais` venía de PAIS_A_ISO (lista cerrada) y por eso
  # nunca se explotó, pero `moneda` salía de params[:moneda] sin tocar y era un
  # punto de inyección vivo e idéntico al que se usó en el login. Los dos pasan
  # ahora por listas cerradas: un valor fuera de la lista es 400, no una query.
  def self.cte_con_pais(iso_pais, moneda = nil, tipo_servicio = nil)
    iso    = opcion!(iso_pais, PAIS_A_ISO.values.uniq, campo: "pais")
    divisa = opcion!(moneda,   MONEDAS,                campo: "moneda")

    extra = ""
    extra += " AND b.g_country = '#{iso}'" unless iso.empty?
    extra += " AND JSONExtractString(b.final_cost, 'currency_iso') = '#{divisa}'" unless divisa.empty?

    cte = BASE_CTE
    unless extra.empty?
      cte = cte.gsub(
        "AND b.status_cd IN (100, 102)",
        "AND b.status_cd IN (100, 102)#{extra}"
      )
    end

    filtro = filtro_tipo_servicio(tipo_servicio)
    cte = cte.gsub("WHERE rn = 1", "WHERE rn = 1#{filtro}") unless filtro.empty?
    cte
  end

  # Condición SQL para el filtro de tipo de servicio. Devuelve "" si no hay que
  # filtrar. Se usa tanto en BASE_CTE como en Q_WALLET, para que los KPIs y el
  # panel de cobros miren SIEMPRE el mismo universo.
  def self.filtro_tipo_servicio(tipo)
    t = tipo.to_s.strip
    return "" if t.empty? || t == "todos"

    case t
    when "sin_mensajeria"
      "\n          AND (type_service != 'Mensajería' OR type_service = '' OR type_service IS NULL)"
    when "solo_mensajeria"
      "\n          AND type_service = 'Mensajería'"
    else
      # v3.3.170: usaba gsub("'", "''"), el escape que el incidente 2026-10-01
      # probó insuficiente en ClickHouse (`\\'` reabre la inyección). Además de
      # escapar con `lit`, el nombre de un tipo de servicio solo puede ser texto:
      # cualquier otra cosa es 400.
      nombre = t[0, 60]
      unless nombre.match?(/\A[\p{L}\p{N} ._-]+\z/)
        raise ParametroInvalido, "Valor inválido para 'tipo_servicio'"
      end
      "\n          AND type_service = '#{lit(nombre)}'"
    end
  end

  def self.tasa_para(pais = nil, _moneda = nil)
    return TASAS_PAIS[pais] || TASA_DEFAULT if pais
    TASA_DEFAULT
  end

  # ════════════════════════════════════════════════════════════════════════
  # EVASIÓN — BASE_CTE con paridad EXACTA al api.py Python (líneas 94-165)
  # NO usa columnas inexistentes (b.cancel_lat, b.end_lat, b.driver_lat).
  # Las extrae con extract() regex sobre b.events y JSONExtractString sobre
  # b.end_geojson.
  # ════════════════════════════════════════════════════════════════════════
  BASE_CTE = <<~'SQL'
    WITH base AS (
        SELECT
            toTimeZone(b.created_at, 'America/Bogota') AS creacion_servicio,
            b._id              AS booking_id,
            b.driver_id        AS id_driver,
            pd.name            AS name_driver,
            CASE
                WHEN b.g_adm_area_lv_1 = 'MN' THEN 'Managua'
                WHEN b.g_adm_area_lv_1 = 'Guatemala Department' THEN 'Guatemala'
                WHEN b.g_adm_area_lv_1 = '' OR b.g_adm_area_lv_1 IS NULL THEN 'Sin ciudad'
                -- Normalización de variantes (bookings.g_adm_area_lv_1 tiene
                -- mayúsculas/acentos/abreviaciones distintas para la misma ciudad).
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN (
                    'bogotá d.c', 'bogota d.c', 'bogotá d.c.', 'bogota d.c.',
                    'bogotá dc', 'bogota dc', 'bogotá', 'bogota',
                    'd.c.', 'd. c.', 'dc'
                ) THEN 'Bogotá D.C.'
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN (
                    'cdmx', 'ciudad de méxico', 'ciudad de mexico',
                    'distrito federal', 'df', 'mexico city'
                ) THEN 'Ciudad de México'
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN ('medellín', 'medellin') THEN 'Medellín'
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN ('cali', 'santiago de cali') THEN 'Cali'
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN ('barranquilla') THEN 'Barranquilla'
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN ('monterrey') THEN 'Monterrey'
                WHEN lowerUTF8(trim(b.g_adm_area_lv_1)) IN ('guadalajara') THEN 'Guadalajara'
                ELSE b.g_adm_area_lv_1
            END AS ciudad,
            JSONExtractString(b.final_cost, 'currency_iso') AS moneda,
            CASE
                WHEN b.g_country = 'CO' THEN 'Colombia'
                WHEN b.g_country = 'MX' THEN 'Mexico'
                WHEN b.g_country = 'NI' THEN 'Nicaragua'
                WHEN b.g_country = 'GT' THEN 'Guatemala'
                ELSE 'Otro'
            END AS pais,
            toFloat64OrNull(JSONExtractString(b.estimated_cost, 'cents')) / 100 AS costo_estimado,
            extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[\s*([+-]?\d+\.\d+)')     AS ev_cancel_lon_str,
            extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[.*?,\s*([+-]?\d+\.\d+)') AS ev_cancel_lat_str,
            extract(ifNull(b.events,''), 'event_cd":20.*?created_at":"([^"]+)')                  AS ev_accept,
            extract(ifNull(b.events,''), 'event_cd":26.*?created_at":"([^"]+)')                  AS ev_cancel,
            toFloat64OrNull(ev_cancel_lon_str) AS cancel_lon,
            toFloat64OrNull(ev_cancel_lat_str) AS cancel_lat,
            toFloat64(JSONExtractString(b.end_geojson, 'coordinates', 1)) AS end_lon,
            toFloat64(JSONExtractString(b.end_geojson, 'coordinates', 2)) AS end_lat,
            dateDiff('minute',
                parseDateTimeBestEffortOrNull(ev_accept),
                parseDateTimeBestEffortOrNull(ev_cancel)
            ) AS minutos_entre_eventos,
            JSONExtractString(st.name, 'es') AS type_service,
            b.company_id AS id_company,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        LEFT JOIN picapmongoprod.passengers pd ON b.driver_id = pd._id
        LEFT JOIN picapmongoprod.service_types st ON st._id = b.requested_service_type_id
        WHERE
            NOT empty(b.origin_geojson)
            AND NOT empty(b.end_geojson)
            AND b.status_cd IN (100, 102)
            AND b.created_at >= toDateTime('%{fecha_desde} 00:00:00')
            AND b.created_at <= toDateTime('%{fecha_hasta} 23:59:59')
    ),
    clasificado AS (
        SELECT *,
            round(geoDistance(cancel_lon, cancel_lat, end_lon, end_lat), 2) AS distancia_cancel_destino,
            (cancel_lon IS NULL OR cancel_lat IS NULL) AS sin_gps,
            (minutos_entre_eventos > 5)                AS flag_tiempo,
            multiIf(
                pais = 'Colombia',              geoDistance(cancel_lon, cancel_lat, end_lon, end_lat) <= 450,
                pais IN ('Mexico','Nicaragua'),  geoDistance(cancel_lon, cancel_lat, end_lon, end_lat) <= 280,
                geoDistance(cancel_lon, cancel_lat, end_lon, end_lat) <= 450
            ) AS flag_distancia,
            multiIf(
                (minutos_entre_eventos > 5) AND multiIf(pais='Colombia',geoDistance(cancel_lon,cancel_lat,end_lon,end_lat)<=450,pais IN ('Mexico','Nicaragua'),geoDistance(cancel_lon,cancel_lat,end_lon,end_lat)<=280,geoDistance(cancel_lon,cancel_lat,end_lon,end_lat)<=450), 3,
                (minutos_entre_eventos > 5) AND (cancel_lon IS NULL OR cancel_lat IS NULL), 2,
                (minutos_entre_eventos > 5) OR  multiIf(pais='Colombia',geoDistance(cancel_lon,cancel_lat,end_lon,end_lat)<=450,pais IN ('Mexico','Nicaragua'),geoDistance(cancel_lon,cancel_lat,end_lon,end_lat)<=280,geoDistance(cancel_lon,cancel_lat,end_lon,end_lat)<=450), 2,
                0
            ) AS nivel,
            multiIf(pais='Colombia', costo_estimado*0.10, pais IN ('Mexico','Nicaragua'), costo_estimado*0.10, pais='Guatemala', costo_estimado*0.10, costo_estimado*0.10) AS comision_servicio,
            multiIf(pais='Colombia', costo_estimado*0.10*1.05, pais IN ('Mexico','Nicaragua'), costo_estimado*0.10*1.05, pais='Guatemala', costo_estimado*0.10*1.05, costo_estimado*0.10*1.05) AS comision_mas_penalizacion
        FROM base
        WHERE rn = 1
          -- El filtro por tipo de servicio lo inyecta cte_con_pais() acá.
          -- Antes había una exclusión fija de Mensajería; ver el comentario
          -- largo en cte_con_pais() para por qué se fue.
          AND (id_company IS NULL OR id_company = '')
    )
  SQL

  KPIS_SUFFIX = <<~'SQL'
    SELECT
        count()                                              AS total,
        countIf(nivel = 3)                                   AS confirmadas,
        countIf(nivel = 2)                                   AS probables,
        countIf(nivel = 0)                                   AS ok,
        countIf(sin_gps = 1)                                 AS sin_gps,
        countIf(flag_tiempo = 1)                             AS flag_tiempo,
        countIf(flag_distancia = 1)                          AS flag_distancia,
        round(sumIf(comision_servicio,        nivel >= 2), 0) AS comision_evadida,
        round(sumIf(comision_mas_penalizacion, nivel = 3),  0) AS penalizacion_evadida,
        round(avgIf(minutos_entre_eventos,    nivel >= 2), 1) AS prom_minutos,
        round(avgIf(distancia_cancel_destino, nivel >= 2), 1) AS prom_distancia,
        uniqExact(id_driver)                                 AS pilotos_auditados,
        uniqExactIf(id_driver, nivel = 3)                    AS pilotos_evadieron
    FROM clasificado
  SQL

  TENDENCIA_SUFFIX = <<~'SQL'
    SELECT
        toDate(creacion_servicio) AS fecha,
        countIf(nivel = 3)        AS conf,
        countIf(nivel = 2)        AS prob,
        countIf(nivel = 0)        AS ok
    FROM clasificado
    GROUP BY fecha ORDER BY fecha
  SQL

  CIUDADES_SUFFIX = <<~'SQL'
    SELECT
        if(ciudad = '' OR ciudad IS NULL, 'Sin ciudad', ciudad) AS ciudad,
        countIf(nivel >= 2) AS evasiones
    FROM clasificado
    WHERE nivel >= 2
    GROUP BY ciudad ORDER BY evasiones DESC LIMIT 8
  SQL

  TOP_DRIVERS_SUFFIX = <<~'SQL'
    SELECT
        id_driver,
        any(name_driver)   AS nombre,
        countIf(nivel = 3) AS conf,
        countIf(nivel = 2) AS prob,
        count()            AS total,
        countIf(nivel = 3 AND toDate(creacion_servicio) <  toDate(toDateTime('%{fecha_desde}') + INTERVAL toUInt32(dateDiff('day', toDate('%{fecha_desde}'), toDate('%{fecha_hasta}'))/2) DAY)) AS conf_primera,
        countIf(nivel = 3 AND toDate(creacion_servicio) >= toDate(toDateTime('%{fecha_desde}') + INTERVAL toUInt32(dateDiff('day', toDate('%{fecha_desde}'), toDate('%{fecha_hasta}'))/2) DAY)) AS conf_segunda
    FROM clasificado
    WHERE nivel >= 2
    GROUP BY id_driver ORDER BY conf DESC, total DESC LIMIT 10
  SQL

  Q_KPIS        = BASE_CTE + KPIS_SUFFIX
  Q_TENDENCIA   = BASE_CTE + TENDENCIA_SUFFIX
  Q_CIUDADES    = BASE_CTE + CIUDADES_SUFFIX
  Q_TOP_DRIVERS = BASE_CTE + TOP_DRIVERS_SUFFIX

  # ════════════════════════════════════════════════════════════════════════
  # AUTH — gestión de usuarios del portal (tabla dashboard_users)
  # ════════════════════════════════════════════════════════════════════════
  Q_USER_BY_USUARIO = <<~'SQL'
    SELECT usuario, password_hash, nombre, email, rol, activo
    FROM picapmongoprod.dashboard_users FINAL
    WHERE usuario = '%{usuario}' AND activo = 1
    LIMIT 1
  SQL

  # v3.3.132: rol vigente para el chequeo de CADA request. Es igual a
  # Q_USER_BY_USUARIO pero **SIN el filtro `activo = 1`**, y eso es todo el punto:
  # con el filtro, "el usuario está desactivado" y "la consulta no devolvió nada"
  # son indistinguibles — las dos dan 0 filas. Y como 0 filas mataba la sesión,
  # cualquier lectura que volviera vacía sacaba del portal a una persona con
  # sesión perfectamente válida.
  #
  # Trayendo `activo` como columna, el caller distingue los tres casos:
  #   fila con activo=1 → rol vigente
  #   fila con activo=0 → desactivado de verdad → se corta la sesión
  #   sin filas         → no sabemos → NO se corta nada (ver AuthService.rol_vigente)
  Q_USER_ROL_VIGENTE = <<~'SQL'
    SELECT rol, activo
    FROM picapmongoprod.dashboard_users FINAL
    WHERE usuario = '%{usuario}'
    LIMIT 1
  SQL

  # ── Configuración persistente del portal (tabla dashboard_config) ─────────
  # v3.3.131: de acá sale el secreto con el que se firman los tokens de sesión.
  # Tiene que ser el MISMO en todos los pods y sobrevivir a cada redeploy, y el
  # env del chart no lo garantizaba (ver AuthService.token_secret).
  #
  # La tabla es append-only (MergeTree, sin ReplacingMergeTree a propósito) y se
  # lee la fila MÁS ANTIGUA: "el primero que escribe gana". Así, si dos pods
  # arrancan a la vez y ambos generan un secreto, todos convergen al mismo y un
  # INSERT posterior por accidente NO rota el secreto ni saca a nadie de sesión.
  # El desempate por `valor` cubre el caso de dos INSERT en el mismo segundo.
  Q_CONFIG_GET = <<~'SQL'
    SELECT valor
    FROM picapmongoprod.dashboard_config
    WHERE clave = '%{clave}'
    ORDER BY actualizado ASC, valor ASC
    LIMIT 1
  SQL

  Q_CONFIG_INSERT = <<~'SQL'
    INSERT INTO picapmongoprod.dashboard_config (clave, valor, nota)
    VALUES ('%{clave}', '%{valor}', '%{nota}')
  SQL

  # v3.3.13: lectura aislada de foto_perfil. Está separada de Q_USER_BY_USUARIO
  # para que un fallo (columna inexistente) no rompa el login completo.
  # AuthController#leer_foto_perfil tiene rescue → devuelve '' si falla.
  Q_USER_FOTO = <<~'SQL'
    SELECT foto_perfil
    FROM picapmongoprod.dashboard_users FINAL
    WHERE usuario = '%{usuario}' AND activo = 1
    LIMIT 1
  SQL

  # Lectura aislada del flag de cambio obligatorio, por el mismo motivo que
  # Q_USER_FOTO: si la columna no existe todavía (falta correr el ALTER), el
  # caller hace rescue y devuelve false en vez de tumbar el login.
  Q_USER_DEBE_CAMBIAR = <<~'SQL'
    SELECT debe_cambiar_password
    FROM picapmongoprod.dashboard_users FINAL
    WHERE usuario = '%{usuario}' AND activo = 1
    LIMIT 1
  SQL

  Q_ALL_USERS = <<~'SQL'
    SELECT usuario, nombre, email, rol,
           formatDateTime(creado_en, '%Y-%m-%d %H:%i') AS creado_en
    FROM picapmongoprod.dashboard_users FINAL
    WHERE activo = 1
    ORDER BY creado_en DESC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # WALLET — paridad Python (api.py Q_WALLET, líneas 220-313)
  # Usa WalletAccountTransactionFraudCommission, NO wallet_accounts.balance_cents
  # Acepta filtro de país por %{filtro_pais} (insertado por el controller).
  # ════════════════════════════════════════════════════════════════════════
  Q_WALLET = <<~'SQL'
    WITH evasores_raw AS (
        SELECT
            b._id AS booking_id,
            b.driver_id,
            CASE
                WHEN b.g_country = 'CO' THEN 'Colombia'
                WHEN b.g_country = 'MX' THEN 'Mexico'
                WHEN b.g_country = 'NI' THEN 'Nicaragua'
                WHEN b.g_country = 'GT' THEN 'Guatemala'
                ELSE 'Otro'
            END AS pais,
            JSONExtractString(st.name, 'es') AS type_service,
            b.company_id                     AS id_company,
            toFloat64OrNull(JSONExtractString(b.estimated_cost,'cents')) / 100 AS costo_estimado,
            dateDiff('minute',
                parseDateTimeBestEffortOrNull(extract(ifNull(b.events,''), 'event_cd":20.*?created_at":"([^"]+)')),
                parseDateTimeBestEffortOrNull(extract(ifNull(b.events,''), 'event_cd":26.*?created_at":"([^"]+)'))
            ) AS minutos,
            geoDistance(
                toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[\s*([+-]?\d+\.\d+)')),
                toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[.*?,\s*([+-]?\d+\.\d+)')),
                toFloat64(JSONExtractString(b.end_geojson,'coordinates',1)),
                toFloat64(JSONExtractString(b.end_geojson,'coordinates',2))
            ) AS distancia,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        LEFT JOIN picapmongoprod.service_types st ON st._id = b.requested_service_type_id
        WHERE b.status_cd IN (100, 102)
          AND b.g_country IN ('CO','MX','NI','GT')%{filtro_pais}
          AND b.created_at >= toDateTime('%{fecha_desde} 00:00:00')
          AND b.created_at <= toDateTime('%{fecha_hasta} 23:59:59')
          AND NOT empty(b.origin_geojson)
          AND NOT empty(b.end_geojson)
    ),
    /* v3.3.134: mismo universo que BASE_CTE — dedup por _id, sin servicios de
       empresa y con el MISMO filtro de tipo de servicio que los KPIs. Antes esta
       query no hacía nada de eso, y por eso el panel de cobros contradecía al
       tablero de arriba. */
    evasores AS (
        SELECT * FROM evasores_raw
        WHERE rn = 1
          AND (id_company IS NULL OR id_company = '')%{filtro_tipo}
    ),
    confirmados AS (
        SELECT
            e.booking_id,
            e.driver_id,
            multiIf(
                e.pais = 'Colombia',             e.costo_estimado * 0.10 * 1.05,
                e.pais IN ('Mexico','Nicaragua'), e.costo_estimado * 0.10 * 1.05,
                e.costo_estimado * 0.10 * 1.05
            ) AS comision_esperada
        FROM evasores e
        WHERE e.minutos > 5
          AND multiIf(
                e.pais = 'Colombia',             e.distancia <= 450,
                e.pais IN ('Mexico','Nicaragua'), e.distancia <= 280,
                e.distancia <= 450
              )
    ),
    /* v3.3.134: los cobros ya NO se cortan en %{fecha_hasta}. La penalidad de un
       servicio del 31 se carga días después, y con el corte viejo esos cobros no
       existían para el panel: deuda fantasma. Se buscan desde el inicio del rango
       hasta hoy. Y se deduplican por _id, que la tabla guarda una fila por versión
       del documento. */
    cobros_raw AS (
        SELECT
            w._id,
            w.booking_id,
            /* ⚠️ NO usar abs(): el reembolso de una penalidad comparte `_type` con
               el cargo y se distingue SOLO por el signo — el débito al piloto viene
               negativo y la devolución positiva. Con abs() los dos sumaban como
               cobro. Medido en julio 2026 (Colombia): 2.860 débitos por 4.966.122
               y 341 reembolsos por 549.429, o sea 4.416.693 netos sobre 4.456.930
               esperados. Con abs() el panel reportaba 123,8% recuperado; con signo,
               99,1%. Es el mismo error que ya nos mordió en Cash Out.
               Se invierte el signo para que `cobrado` quede positivo y el reembolso
               reste. */
            (-1) * (toFloat64OrNull(JSONExtractString(w.amount,'cents')) / 100) AS cobrado,
            ROW_NUMBER() OVER (PARTITION BY w._id ORDER BY ifNull(w._sdc_batched_at, w.created_at) DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions w
        WHERE w._type = 'WalletAccountTransactionFraudCommission'
          AND w.created_at >= toDateTime('%{fecha_desde} 00:00:00')
          AND w.booking_id IN (SELECT booking_id FROM confirmados)
    ),
    cobros AS (
        SELECT booking_id, sum(cobrado) AS cobrado
        FROM cobros_raw WHERE rn = 1
        GROUP BY booking_id
    ),
    /* v3.3.134: el estado se decide por PLATA, no por el signo del saldo posterior.
       El criterio viejo comparaba `saldo_post` con ifNull(…,0) para "pagó" y con
       ifNull(…,-1) para "debe": un booking SIN cobro (NULL por el LEFT JOIN)
       activaba los dos contadores a la vez y el conductor caía en DEUDA PARCIAL.
       Resultado: era imposible que alguien saliera DEUDA TOTAL, y todas las tablas
       del módulo mostraban "PARCIAL" en el 100% de las filas. */
    por_driver AS (
        SELECT
            c.driver_id,
            count()                                    AS n_evasiones,
            round(sum(c.comision_esperada), 0)         AS esperada,
            round(sum(ifNull(w.cobrado, 0)), 0)        AS cobrado,
            round(sum(c.comision_esperada) - sum(ifNull(w.cobrado, 0)), 0) AS deuda,
            countIf(ifNull(w.cobrado, 0) >  0)         AS n_pago,
            countIf(ifNull(w.cobrado, 0) =  0)         AS n_sin_cobro,
            multiIf(
                sum(ifNull(w.cobrado, 0)) >= sum(c.comision_esperada), 'AL DÍA',
                sum(ifNull(w.cobrado, 0)) =  0,                        'DEUDA TOTAL',
                'DEUDA PARCIAL'
            ) AS estado
        FROM confirmados c
        LEFT JOIN cobros w ON c.booking_id = w.booking_id
        GROUP BY c.driver_id
    )
    SELECT
        count()                                                      AS total_conductores,
        countIf(estado = 'AL DÍA')                                  AS conductores_pagaron,
        countIf(estado != 'AL DÍA')                                 AS conductores_no_pagaron,
        countIf(estado = 'DEUDA PARCIAL')                           AS deuda_parcial,
        countIf(estado = 'DEUDA TOTAL')                             AS deuda_total,
        round(sum(esperada), 0)                                      AS comision_esperada,
        round(sum(cobrado), 0)                                       AS cobrado_wallet,
        round(sumIf(deuda, deuda > 0), 0)                            AS brecha_no_cobrada,
        -- v3.3.134: monto_pagado es TODO lo que se cargó en wallet. Antes sumaba
        -- solo el de los conductores 'AL DÍA' y, como nadie podía estarlo por el
        -- bug de arriba, el panel reportaba una fracción de lo realmente cobrado.
        round(sum(cobrado), 0)                                       AS monto_pagado,
        round(sumIf(cobrado, estado != 'AL DÍA'), 0)                AS monto_cobrado_en_negativo,
        round(sumIf(deuda,   deuda > 0), 0)                         AS monto_pendiente,
        round(sum(cobrado) / greatest(sum(esperada), 1) * 100, 1)   AS pct_recuperado
    FROM por_driver
  SQL

  # Recuperación: penalidad cobrada por día (para tendencia del panel 3)
  # v3.3.134: monto con signo y dedup por _id, igual que Q_WALLET. Con abs() los
  # reembolsos se graficaban como si fueran cobros y la barra del día mentía.
  Q_RESUMEN_PERIODO = <<~'SQL'
    WITH cobros_raw AS (
        SELECT
            w._id,
            toDate(w.created_at)                                              AS dia,
            (-1) * (toFloat64OrNull(JSONExtractString(w.amount,'cents'))/100) AS cobrado,
            ROW_NUMBER() OVER (PARTITION BY w._id ORDER BY ifNull(w._sdc_batched_at, w.created_at) DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions w
        WHERE w._type = 'WalletAccountTransactionFraudCommission'
          AND w.created_at >= toDateTime('%{desde} 00:00:00')
          AND w.created_at <= toDateTime('%{hasta} 23:59:59')
    )
    SELECT dia, round(sum(cobrado), 0) AS cobrado_dia
    FROM cobros_raw
    WHERE rn = 1
    GROUP BY dia
    ORDER BY dia
  SQL

  # Bloque DINERO del tablero: lo que efectivamente se COBRÓ por los servicios
  # del período (cargos de evasión cuyo servicio se creó entre las fechas
  # elegidas, con el mismo filtro de fecha que el resto del tablero), neto de
  # reembolsos y sin importar cuándo se hizo el cobro.
  # Antes iba por FECHA DEL COBRO y el resto del tablero por fecha del servicio:
  # octubre 2026 mostraba $0 porque sus servicios se cobraron en lote el 3-nov
  # ($1.514.189 en CO), y no cuadraba con la penalidad del mismo período.
  # El cobro nunca es anterior al servicio, así que se acota por %{desde} para
  # no barrer toda la tabla. Mismo signo y dedup por _id que Q_WALLET.
  # %{filtro_pais}: "" o "AND b.g_country = 'CO'" (país del servicio cobrado).
  Q_COBRADO_PERIODO = <<~'SQL'
    WITH cobros_raw AS (
        SELECT
            w._id,
            w.booking_id,
            (-1) * (toFloat64OrNull(JSONExtractString(w.amount,'cents')) / 100) AS cobrado,
            ROW_NUMBER() OVER (PARTITION BY w._id ORDER BY ifNull(w._sdc_batched_at, w.created_at) DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions w
        WHERE w._type = 'WalletAccountTransactionFraudCommission'
          AND w.created_at >= toDateTime('%{desde} 00:00:00')
    ),
    cobros AS (SELECT booking_id, cobrado FROM cobros_raw WHERE rn = 1),
    servicios AS (
        SELECT b._id AS booking_id
        FROM picapmongoprod.bookings b
        WHERE b._id IN (SELECT booking_id FROM cobros)
          AND b.created_at >= toDateTime('%{desde} 00:00:00')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59')
          %{filtro_pais}
        GROUP BY b._id
    )
    SELECT round(sum(cobrado), 0) AS cobrado_periodo
    FROM cobros
    WHERE booking_id IN (SELECT booking_id FROM servicios)
  SQL

  # Recuperación: penalidad por driver (top 10 evasores)
  #
  # ⚠️ v3.3.134 — esta query NO aplicaba NINGUNA regla de evasión. Tomaba TODOS
  # los servicios del conductor en el rango (status 100/102) y les cargaba
  # comisión + 5%. La "Penalidad" que mostraban los dos paneles del módulo era,
  # literalmente, la comisión de toda la operación del mes de esa persona: a un
  # conductor con 54 evasiones confirmadas en Bogotá le mostraba $289K cuando 54
  # evasiones rondan los $77K. Ese número no existía en ninguna parte.
  # Ahora filtra por las MISMAS dos reglas que el resto del módulo.
  Q_WALLET_BY_DRIVER = <<~'SQL'
    WITH bookings_raw AS (
        SELECT
            b._id AS booking_id,
            b.driver_id,
            b.g_country,
            toFloat64OrNull(JSONExtractString(b.estimated_cost,'cents')) / 100 AS costo_est,
            dateDiff('minute',
                parseDateTimeBestEffortOrNull(extract(ifNull(b.events,''), 'event_cd":20.*?created_at":"([^"]+)')),
                parseDateTimeBestEffortOrNull(extract(ifNull(b.events,''), 'event_cd":26.*?created_at":"([^"]+)'))
            ) AS minutos,
            geoDistance(
                toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[\s*([+-]?\d+\.\d+)')),
                toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[.*?,\s*([+-]?\d+\.\d+)')),
                toFloat64(JSONExtractString(b.end_geojson,'coordinates',1)),
                toFloat64(JSONExtractString(b.end_geojson,'coordinates',2))
            ) AS distancia,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE b.status_cd IN (100, 102)
          AND b.driver_id IN (%{ids})
          AND b.created_at >= toDateTime('%{desde} 00:00:00')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59')
          AND NOT empty(b.origin_geojson)
          AND NOT empty(b.end_geojson)
    ),
    confirmados AS (
        SELECT *,
            multiIf(g_country = 'CO',          costo_est * 0.10 * 1.05,
                    g_country IN ('MX','NI'),  costo_est * 0.10 * 1.05,
                    costo_est * 0.10 * 1.05) AS penalidad
        FROM bookings_raw
        WHERE rn = 1
          AND minutos > 5
          AND multiIf(g_country = 'CO',         distancia <= 450,
                      g_country IN ('MX','NI'), distancia <= 280,
                      distancia <= 450)
    ),
    -- Sin corte en %{hasta}: la penalidad se carga días después del servicio.
    -- Monto CON SIGNO (no abs): el reembolso comparte _type con el cargo y solo
    -- se distingue por el signo. Ver el comentario largo en Q_WALLET.
    cobros_raw AS (
        SELECT w._id, w.booking_id,
               (-1) * (toFloat64OrNull(JSONExtractString(w.amount,'cents')) / 100) AS cobrado,
               ROW_NUMBER() OVER (PARTITION BY w._id ORDER BY ifNull(w._sdc_batched_at, w.created_at) DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions w
        WHERE w._type = 'WalletAccountTransactionFraudCommission'
          AND w.booking_id IN (SELECT booking_id FROM confirmados)
    ),
    cobros AS (
        SELECT booking_id, sum(cobrado) AS cobrado
        FROM cobros_raw WHERE rn = 1
        GROUP BY booking_id
    ),
    /* Saldo Picash de HOY, para saber si la penalidad efectivamente lo dejó en
       negativo o si nunca se le llegó a cobrar. Se lee de `wallet_accounts.balance`
       (última versión de cada billetera), igual que balances_picash de Recaudos.
       Antes era el amount_after_transaction de la última transacción por
       created_at: hay movimientos que comparten el segundo (p. ej. un par de
       PocketConciliation +X / −X) y argMax elegía al azar. Oct-2026: el piloto
       6126ab250ee402001e2e4bad salía con +$15.739 cuando su saldo es −$3.898
       (4 de los 10 del top tenían el saldo mal). */
    saldo_wallets AS (
        SELECT _id AS account_id,
               any(passenger_id) AS driver_id,
               argMax(toFloat64OrNull(JSONExtractString(balance, 'cents')) / 100, updated_at) AS balance
        FROM picapmongoprod.wallet_accounts
        WHERE type_cd = 0 AND passenger_id IN (%{ids})
        GROUP BY _id
    ),
    saldo_piloto AS (
        SELECT driver_id, sum(balance) AS saldo
        FROM saldo_wallets
        GROUP BY driver_id
    )
    SELECT
        -- ⚠️ El alias es obligatorio. Sin él ClickHouse devuelve la columna con el
        -- calificador de la tabla ("c.driver_id") en cuanto la query tiene JOINs,
        -- el controller la busca como r["driver_id"], recibe nil, y de ahí salen
        -- DOS síntomas que parecen no tener relación: "Sin nombre" con el id vacío
        -- en Top conductores con mayor deuda, y el panel de Recuperación entero en
        -- $0 / SIN PAGO porque su wallet_map[driver_id] nunca encuentra la fila.
        c.driver_id AS driver_id,
        any(CASE WHEN c.g_country = 'CO' THEN 'Colombia'
                 WHEN c.g_country = 'MX' THEN 'Mexico'
                 WHEN c.g_country = 'NI' THEN 'Nicaragua'
                 WHEN c.g_country = 'GT' THEN 'Guatemala'
                 ELSE 'Otro' END)                              AS pais,
        count()                                                AS evasiones,
        round(sum(c.penalidad), 0)                             AS penalidad_conf,
        round(sum(ifNull(w.cobrado, 0)), 0)                    AS pagado,
        round(sum(c.penalidad) - sum(ifNull(w.cobrado, 0)), 0) AS deuda,
        round(any(ifNull(sp.saldo, 0)), 0)                     AS saldo_actual
    FROM confirmados c
    LEFT JOIN cobros w        ON w.booking_id = c.booking_id
    LEFT JOIN saldo_piloto sp ON sp.driver_id = c.driver_id
    GROUP BY c.driver_id
    SETTINGS join_use_nulls = 1
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # RECONOCIMIENTO FACIAL
  # ════════════════════════════════════════════════════════════════════════
  Q_RF_RESUMEN = <<~'SQL'
    SELECT
        count()                                AS total_alertas,
        countIf(tipo_alerta = 'RF + IMEI')     AS total_rf_imei,
        countIf(tipo_alerta = 'RF')            AS total_rf,
        countIf(tipo_alerta = 'IMEI')          AS total_imei,
        countIf(nivel = 'FOTO_DUPLICADA')      AS total_duplicada,
        countIf(nivel = 'ALERTA')              AS total_alerta,
        countIf(nivel = 'REVISAR')             AS total_revisar,
        countIf(nivel = 'POSIBLE')             AS total_posible,
        round(maxIf(similitud, similitud > 0), 4) AS sim_max,
        round(avgIf(similitud, similitud > 0), 4) AS sim_avg,
        count(DISTINCT user_id_a)              AS pilotos
    FROM picapmongoprod.alertas_reconocimiento
    WHERE procesado_en >= toDateTime('%{desde} 00:00:00')
      AND procesado_en <= toDateTime('%{hasta} 23:59:59')
  SQL

  Q_RF_DETALLE = <<~'SQL'
    SELECT
        ifNull(tipo_alerta, 'RF')   AS tipo_alerta,
        nivel,
        toFloat64(similitud)        AS similitud,
        ifNull(mismo_imei, 'NO')    AS mismo_imei,
        toString(nombre_a)          AS nombre_a,
        toString(user_id_a)         AS user_id_a,
        toString(url_a)             AS url_a,
        toString(created_at_a)      AS created_at_a,
        toString(nombre_b)          AS nombre_b,
        toString(user_id_b)         AS user_id_b,
        toString(url_b)             AS url_b,
        toString(created_at_b)      AS created_at_b,
        procesado_en
    FROM picapmongoprod.alertas_reconocimiento
    WHERE procesado_en >= toDateTime('%{desde} 00:00:00')
      AND procesado_en <= toDateTime('%{hasta} 23:59:59')
    ORDER BY
        multiIf(tipo_alerta='RF + IMEI', 0, tipo_alerta='RF', 1, 2),
        similitud DESC
    LIMIT 300
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # PAGOS — TC + PromoCode (Bloque C, paridad api.py líneas 3066-3302)
  # Clasificación GPS:
  #   OK            → driver recibió pago wallet (pd.pagado > 0)
  #   Mala práctica → pagado=0 AND geoDistance(cancel → dest) ≤ radio país
  #   Fraude        → pagado=0 AND (sin GPS OR geoDistance > radio)
  # Radio: CO 450m | MX/NI 280m | resto 450m
  # ════════════════════════════════════════════════════════════════════════

  # CTE base TC: bookings con payment_method_cd='3', verification_required=false,
  # finalizados (4/107/108), con monto > 0, eventos y destino. Deduplica por _id.
  # Cruza con wallet_account_transactions para saber si el driver cobró.
  TC_BASE_CTE = <<~'SQL'
    WITH b_raw AS (
        SELECT
            b._id AS booking_id,
            b.driver_id,
            b.passenger_id,
            b.status_cd,
            b.g_country,
            b.g_adm_area_lv_1 AS ciudad_raw,
            toDate(toTimeZone(b.created_at,'America/Bogota')) AS fecha,
            toInt64(JSONExtractFloat(b.final_cost,'cents'))/100 AS monto,
            toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[\s*([+-]?\d+\.\d+)')) AS cancel_lon,
            toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[.*?,\s*([+-]?\d+\.\d+)')) AS cancel_lat,
            toFloat64(JSONExtractString(b.end_geojson,'coordinates',1)) AS end_lon,
            toFloat64(JSONExtractString(b.end_geojson,'coordinates',2)) AS end_lat,
            multiIf(b.g_country='CO',450,b.g_country IN ('MX','NI'),280,450) AS radio,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE b.payment_method_cd='3'
          AND b.verification_required='false'
          AND b.status_cd IN (4,107,108)
          AND b.created_at>=toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at<=toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          AND toInt64(JSONExtractFloat(b.final_cost,'cents'))>0
          AND b.events IS NOT NULL
          AND b.end_geojson IS NOT NULL
          %{filtro}
    ),
    b AS (SELECT * FROM b_raw WHERE rn=1),
    pd AS (
        SELECT booking_id,
               sum(toInt64(JSONExtractFloat(amount,'cents'))) AS pagado
        FROM picapmongoprod.wallet_account_transactions
        WHERE _type='WalletAccountTransactionBookingDriverPayment'
          AND toInt64(JSONExtractFloat(amount,'cents'))>0
          AND created_at>=toDateTime('%{desde} 00:00:00', 'America/Bogota')
          -- El pago al piloto puede llegar días después del servicio: con el
          -- corte en el «hasta» un servicio de la última noche salía «sin pago».
          AND created_at<=toDateTime('%{hasta} 23:59:59', 'America/Bogota') + INTERVAL 7 DAY
        GROUP BY booking_id
    )
  SQL

  # CTE base Promo: bookings finalizados que tienen al menos una transacción
  # de promoción (Multiple/Referral/ExpirePromo). Mismo set de campos que TC.
  PROMO_BASE_CTE = <<~'SQL'
    WITH promo AS (
        SELECT DISTINCT booking_id
        FROM picapmongoprod.wallet_account_transactions
        WHERE _type IN (
            'WalletAccountTransactionPromoCodeMultipleUse',
            'WalletAccountTransactionPromoCodeReferral',
            'WalletAccountTransactionExpirePromoBalance'
        )
        AND created_at>=toDateTime('%{desde} 00:00:00', 'America/Bogota')
        AND created_at<=toDateTime('%{hasta} 23:59:59', 'America/Bogota')
    ),
    b_raw AS (
        SELECT
            b._id AS booking_id,
            b.driver_id,
            b.passenger_id,
            b.status_cd,
            b.g_country,
            b.g_adm_area_lv_1 AS ciudad_raw,
            toDate(toTimeZone(b.created_at,'America/Bogota')) AS fecha,
            toInt64(JSONExtractFloat(b.final_cost,'cents'))/100 AS monto,
            toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[\s*([+-]?\d+\.\d+)')) AS cancel_lon,
            toFloat64OrNull(extract(ifNull(b.events,''), 'event_cd":26.*?coordinates":\[.*?,\s*([+-]?\d+\.\d+)')) AS cancel_lat,
            toFloat64(JSONExtractString(b.end_geojson,'coordinates',1)) AS end_lon,
            toFloat64(JSONExtractString(b.end_geojson,'coordinates',2)) AS end_lat,
            multiIf(b.g_country='CO',450,b.g_country IN ('MX','NI'),280,450) AS radio,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        INNER JOIN promo ON b._id=promo.booking_id
        WHERE b.status_cd IN (4,107,108)
          AND b.created_at>=toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at<=toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          AND toInt64(JSONExtractFloat(b.final_cost,'cents'))>0
          AND b.events IS NOT NULL
          AND b.end_geojson IS NOT NULL
          %{filtro}
    ),
    b AS (SELECT * FROM b_raw WHERE rn=1),
    pd AS (
        SELECT booking_id,
               sum(toInt64(JSONExtractFloat(amount,'cents'))) AS pagado
        FROM picapmongoprod.wallet_account_transactions
        WHERE _type='WalletAccountTransactionBookingDriverPayment'
          AND toInt64(JSONExtractFloat(amount,'cents'))>0
          AND created_at>=toDateTime('%{desde} 00:00:00', 'America/Bogota')
          -- El pago al piloto puede llegar días después del servicio: con el
          -- corte en el «hasta» un servicio de la última noche salía «sin pago».
          AND created_at<=toDateTime('%{hasta} 23:59:59', 'America/Bogota') + INTERVAL 7 DAY
        GROUP BY booking_id
    )
  SQL

  # ── Sufijos clasificación + JOIN comunes para TC y Promo ──────────────
  # Cada SELECT usa: count(), ${PAGOS_CLS}, ${PAGOS_MONTO} sobre el JOIN.
  PAGOS_CLS = <<~'SQL'.strip
    countIf(coalesce(pd.pagado,0)>0) AS ok,
    countIf(coalesce(pd.pagado,0)=0
        AND b.cancel_lon IS NOT NULL AND b.cancel_lat IS NOT NULL
        AND geoDistance(b.cancel_lon,b.cancel_lat,b.end_lon,b.end_lat)<=b.radio) AS mala_practica,
    countIf(coalesce(pd.pagado,0)=0
        AND (b.cancel_lon IS NULL OR b.cancel_lat IS NULL
             OR geoDistance(b.cancel_lon,b.cancel_lat,b.end_lon,b.end_lat)>b.radio)) AS fraude
  SQL

  PAGOS_MONTO = <<~'SQL'.strip
    round(sumIf(b.monto, coalesce(pd.pagado,0)=0
        AND b.cancel_lon IS NOT NULL AND b.cancel_lat IS NOT NULL
        AND geoDistance(b.cancel_lon,b.cancel_lat,b.end_lon,b.end_lat)<=b.radio),0) AS monto_mp,
    round(sumIf(b.monto, coalesce(pd.pagado,0)=0
        AND (b.cancel_lon IS NULL OR b.cancel_lat IS NULL
             OR geoDistance(b.cancel_lon,b.cancel_lat,b.end_lon,b.end_lat)>b.radio)),0) AS monto_fraude,
    round(sum(b.monto),0) AS monto_total
  SQL

  PAGOS_JOIN = "FROM b LEFT JOIN pd ON b.booking_id=pd.booking_id".freeze

  PAGOS_PAIS_CASE   = "CASE b.g_country WHEN 'CO' THEN 'Colombia' WHEN 'MX' THEN 'Mexico' WHEN 'NI' THEN 'Nicaragua' WHEN 'GT' THEN 'Guatemala' ELSE b.g_country END".freeze
  PAGOS_CIUDAD_CASE = "multiIf(b.ciudad_raw='' OR b.ciudad_raw IS NULL,'Sin ciudad',b.ciudad_raw='MN','Managua',b.ciudad_raw='Guatemala Department','Guatemala',b.ciudad_raw)".freeze

  # ── Sufijos por tipo (KPIS / TREND / CIUDADES / DUO) ──────────────────
  KPIS_SUFFIX_PAGOS = <<~SQL
    SELECT count() AS total, #{PAGOS_CLS}, #{PAGOS_MONTO}
    #{PAGOS_JOIN}
  SQL

  TREND_SUFFIX_PAGOS = <<~SQL
    SELECT b.fecha AS fecha, #{PAGOS_CLS}
    #{PAGOS_JOIN}
    GROUP BY b.fecha ORDER BY b.fecha
  SQL

  CIUDADES_SUFFIX_PAGOS = <<~SQL
    SELECT #{PAGOS_CIUDAD_CASE} AS ciudad,
           #{PAGOS_PAIS_CASE}   AS pais,
           count() AS total, #{PAGOS_CLS}
    #{PAGOS_JOIN}
    GROUP BY ciudad, pais ORDER BY total DESC LIMIT 10
  SQL

  DUO_SUFFIX_PAGOS = <<~SQL
    SELECT b.driver_id, b.passenger_id,
           count() AS servicios,
           round(sum(b.monto),0) AS monto_total,
           countIf(coalesce(pd.pagado,0)=0
               AND (b.cancel_lon IS NULL OR b.cancel_lat IS NULL
                    OR geoDistance(b.cancel_lon,b.cancel_lat,b.end_lon,b.end_lat)>b.radio)) AS n_fraude,
           countIf(coalesce(pd.pagado,0)=0
               AND b.cancel_lon IS NOT NULL AND b.cancel_lat IS NOT NULL
               AND geoDistance(b.cancel_lon,b.cancel_lat,b.end_lon,b.end_lat)<=b.radio) AS n_mp
    #{PAGOS_JOIN}
    WHERE coalesce(pd.pagado,0)=0
    GROUP BY b.driver_id, b.passenger_id
    HAVING servicios >= 2
    ORDER BY servicios DESC, monto_total DESC LIMIT 20
  SQL

  # ── 8 queries finales (4 TC + 4 Promo) ────────────────────────────────
  Q_TC_KPIS     = TC_BASE_CTE + KPIS_SUFFIX_PAGOS
  Q_TC_TREND    = TC_BASE_CTE + TREND_SUFFIX_PAGOS
  Q_TC_CIUDADES = TC_BASE_CTE + CIUDADES_SUFFIX_PAGOS
  Q_TC_DUO      = TC_BASE_CTE + DUO_SUFFIX_PAGOS

  Q_PROMO_KPIS     = PROMO_BASE_CTE + KPIS_SUFFIX_PAGOS
  Q_PROMO_TREND    = PROMO_BASE_CTE + TREND_SUFFIX_PAGOS
  Q_PROMO_CIUDADES = PROMO_BASE_CTE + CIUDADES_SUFFIX_PAGOS
  Q_PROMO_DUO      = PROMO_BASE_CTE + DUO_SUFFIX_PAGOS

  # ════════════════════════════════════════════════════════════════════════
  # PAGOS — BANDEJA DE REVISIÓN (v3.3.127)
  # Una fila por TIPO DE PAGO con las métricas de bandeja, fraude y mala
  # práctica. El controller arma con esto las tarjetas por tipo y el
  # consolidado. Placeholders: %{desde} %{hasta} (YYYY-MM-DD) y %{filtro}.
  #
  # ── Qué es "la bandeja" ────────────────────────────────────────────────
  # Un servicio entra a revisión manual cuando el motor le escribe una novedad
  # en `reasons_to_verify`. NO es `verification_required`: medido sobre julio
  # 2026, ese flag solo vale 'true' en efectivo (7.660 servicios) y en TC está
  # en 'false' en los 2.969 casos, así que no puede ser la bandeja de TC.
  #
  # `reasons_to_verify` sí lo es, y guarda el motivo en texto. Julio 2026:
  #   []                                                  261.443  (sin novedad)
  #   ["Conductor lejos del lugar de destino"]              6.234
  #   ["El booking tiene duracion inferior a 10 minutos"]     966
  #   ["El servicio tiene el mismo origen y el mismo destino"] 235
  #   ["Este es un servicio de carga de Pibox…"]              168
  #   ["Validación de ruta"] · ["Conductor y pasajero comparten dispositivo"] …
  # ⚠️ Hay variantes en inglés ("Driver far from destination", "The booking has
  # a duration less than 10 minutes"), por eso el match de fraude contempla las
  # dos formas.
  #
  # ── Por qué no se filtra por monto ni por demora ───────────────────────
  # El pedido mencionaba tres reglas de detección (monto > $40.000, novedad, y
  # ~2h de retraso). Medido, las tres NO son equivalentes: la novedad es la
  # causa y las otras dos son consecuencias. Partiendo julio por novedad, la
  # mediana del tiempo de pago es 0 min sin novedad y 769–3.002 min con novedad
  # (13 a 50 horas). El monto tampoco sirve como criterio: hay servicios de
  # $50.000 pagados al instante y de $15.000 que sí van a bandeja. Por eso la
  # detección es la novedad, y monto y demora se exponen como métricas.
  #
  # ── Composición del pago ───────────────────────────────────────────────
  # Se miran las 4 fuentes que pueden concurrir en un servicio. HÍBRIDO = más
  # de una fuente aportó (TC+PROMOCODE, PROMOCODE+EFECTIVO, etc.).
  # `amount_charged_to_payment_method` es lo que se cobró al medio de pago; si
  # es menor que el costo total, el resto salió de otra fuente.
  PAGOS_BANDEJA_CTE = <<~'SQL'
    WITH
    -- Transacciones del servicio. La ventana se extiende 7 días MÁS ALLÁ del
    -- rango: un servicio de bandeja se paga hasta 50h después, y con la ventana
    -- justa esos pagos quedaban fuera y el servicio figuraba como no pagado.
    tx AS (
        SELECT booking_id,
               sumIf(abs(toFloat64OrZero(JSONExtractString(amount,'cents'))/100),
                     _type IN ('WalletAccountTransactionPromoCodeMultipleUse',
                               'WalletAccountTransactionPromoCodeReferral',
                               'WalletAccountTransactionExpirePromoBalance'))   AS monto_promo,
               sumIf(abs(toFloat64OrZero(JSONExtractString(amount,'cents'))/100),
                     _type = 'WalletAccountTransactionBookingPassengerCharge')  AS monto_picash,
               sumIf(abs(toFloat64OrZero(JSONExtractString(amount,'cents'))/100),
                     _type = 'WalletAccountTransactionBookingDriverPayment')    AS pagado_piloto,
               -- Servicio facturado a una EMPRESA (cliente B2B). Paga la
               -- compañía, no el pasajero, y por eso no se cobra nada al medio
               -- de pago. Sin esto caían en 'OTRO': 33.300 de los 36.147 que
               -- quedaban sin clasificar en julio 2026 eran esto.
               sumIf(abs(toFloat64OrZero(JSONExtractString(amount,'cents'))/100),
                     _type = 'WalletAccountTransactionBookingCompanyCharge')    AS monto_empresa,
               -- Momento del PRIMER pago al piloto: el numerador del tiempo de
               -- pago. minIf sobre el tipo, no min() a secas, para no tomar la
               -- fecha de una comisión o de un cargo al pasajero.
               minIf(created_at, _type = 'WalletAccountTransactionBookingDriverPayment'
                                 AND toFloat64OrZero(JSONExtractString(amount,'cents')) > 0) AS pago_en
        FROM picapmongoprod.wallet_account_transactions
        WHERE booking_id != ''
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59') + INTERVAL 7 DAY
        GROUP BY booking_id
    ),
    b_raw AS (
        SELECT
            b._id                                                   AS booking_id,
            b.g_country                                             AS pais,
            ifNull(b.g_adm_area_lv_1,'')                             AS ciudad,
            formatDateTime(toTimeZone(b.created_at,'America/Bogota'),'%Y-%m-%d %H:%i') AS fecha,
            formatDateTime(toTimeZone(b.created_at,'America/Bogota'),'%Y-%m')           AS mes,
            CASE b.g_country
              WHEN 'CO' THEN 'Colombia' WHEN 'MX' THEN 'Mexico'
              WHEN 'NI' THEN 'Nicaragua' WHEN 'GT' THEN 'Guatemala'
              WHEN 'VE' THEN 'Venezuela' ELSE ifNull(b.g_country,'Otro')
            END                                                      AS pais_nombre,
            toInt64(JSONExtractFloat(b.final_cost,'cents'))/100      AS monto,
            toFloat64OrNull(JSONExtractString(ifNull(b.amount_charged_to_payment_method,'{}'),'cents'))/100 AS cobrado,
            ifNull(b.payment_method_cd,'')                           AS metodo,
            ifNull(b.reasons_to_verify,'')                           AS novedades,
            ifNull(toString(b.fraud_status_cd),'')                   AS fraud_cd,
            -- Marcación REAL del equipo. Los tres marcadores coinciden 1:1 en
            -- los 17 casos de julio 2026 (fraud_booking / status 302 / evento
            -- 350); se usan dos por redundancia.
            -- ⚠️ fraud_status_cd NO es esto: vale 0 incluso en los fraudes reales.
            toUInt8(lower(ifNull(toString(b.fraud_booking),'')) = 'true'
                    OR b.status_cd = 302)                            AS es_fraude,
            ifNull(b.fraud_reason,'')                                AS fraud_reason,
            b.status_cd                                              AS status_cd,
            -- Tarifa ORIGINAL. Al marcar fraude el valor final se pone en 0, así
            -- que el monto que se dejó de pagar solo está acá.
            toInt64(JSONExtractFloat(b.raw_final_cost,'cents'))/100  AS monto_original,
            -- Finalización del servicio: numerador del tiempo de pago de la
            -- entrega 2. `rend_at` viene como String ISO y está poblada en
            -- prácticamente el 100% de los servicios finalizados.
            parseDateTimeBestEffortOrNull(ifNull(b.rend_at,''))      AS fin_en,
            -- v3.3.129 — Punto donde el servicio se cerró, para poder separar
            -- FRAUDE de MALA PRÁCTICA. Se toma el ÚLTIMO evento QUE TENGA
            -- coordenadas, no el último a secas: el último suele ser un pago o
            -- una calificación, que no llevan GPS, y por eso el 70% de los
            -- servicios quedaba sin poder clasificarse. Filtrando por los que sí
            -- traen coordenadas, la cobertura pasó a ser total (0 sin GPS sobre
            -- los 6.465 casos de julio 2026).
            -- ⚠️ NO sirve el event_cd 26 que usaba el módulo viejo: es la
            -- cancelación, y en servicios finalizados casi no existe (31
            -- apariciones en toda la muestra). Por eso su métrica de mala
            -- práctica daba 0 siempre.
            arrayFilter(x -> position(x, 'coordinates') > 0,
                        JSONExtractArrayRaw(ifNull(b.events,'[]')))              AS ev_geo,
            arrayMap(x -> parseDateTimeBestEffortOrNull(JSONExtractString(x,'created_at')),
                     ev_geo)                                                     AS ev_ts,
            if(length(ev_geo) = 0, '', ev_geo[indexOf(ev_ts, arrayMax(ev_ts))])  AS ev_cierre,
            toFloat64OrNull(extract(ev_cierre, 'coordinates":\[\s*([+-]?\d+\.\d+)'))     AS cierre_lon,
            toFloat64OrNull(extract(ev_cierre, 'coordinates":\[.*?,\s*([+-]?\d+\.\d+)')) AS cierre_lat,
            toFloat64(JSONExtractString(b.end_geojson,'coordinates',1)) AS end_lon,
            toFloat64(JSONExtractString(b.end_geojson,'coordinates',2)) AS end_lat,
            multiIf(b.g_country='CO',450,b.g_country IN ('MX','NI'),280,450) AS radio,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE b.created_at >= toDateTime('%{desde} 00:00:00')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59')
          -- v3.3.131: el universo incluye los MARCADOS COMO FRAUDE (status 302).
          -- Antes quedaban fuera por partida doble: el estado deja de ser 4 y el
          -- valor final se pone en 0. O sea que el módulo reportaba "fraude"
          -- sin haber visto jamás un servicio marcado como tal.
          -- El costo 0 se acepta SOLO para el 302: abrirlo en general metería los
          -- 341.000 servicios cancelados de julio.
          AND ( (b.status_cd IN (4,107,108)
                 AND toInt64(JSONExtractFloat(b.final_cost,'cents')) > 0)
                OR b.status_cd = 302 )
          %{filtro}
    ),
    b AS (
        SELECT r.*,
               coalesce(t.monto_promo,0)   AS monto_promo,
               coalesce(t.monto_picash,0)  AS monto_picash,
               coalesce(t.monto_empresa,0) AS monto_empresa,
               coalesce(t.pagado_piloto,0) AS pagado_piloto,
               t.pago_en                   AS pago_en
        FROM b_raw r LEFT JOIN tx t ON t.booking_id = r.booking_id
        WHERE r.rn = 1
    ),
    -- ⚠️ Todos los flags se tipan con toUInt8 y se comparan con `= 1`.
    -- countIf/sumIf exigen UInt8 en la condición, y varias de estas expresiones
    -- promocionan sin avisar: positionCaseInsensitive devuelve UInt64, y sumar
    -- booleanos (para contar fuentes) también. Sin el cast explícito ClickHouse
    -- corta con "Illegal type UInt64 of last argument for aggregate function
    -- with If suffix".
    clasificado AS (
        SELECT
            booking_id, fecha, mes, ciudad, pais, pais_nombre, novedades,
            monto, monto_original, pagado_piloto, fin_en, pago_en, es_fraude, fraud_reason, status_cd,
            monto_picash, monto_promo,
            if(cierre_lon IS NULL OR cierre_lat IS NULL, NULL,
               geoDistance(cierre_lon,cierre_lat,end_lon,end_lat))   AS distancia_m,
            -- Bandeja: hay novedad escrita. '[]' y '' significan "sin novedad".
            toUInt8(novedades != '' AND novedades != '[]' AND novedades != 'null') AS flag_bandeja,
            -- ⭐ FRAUDE = la marcación real del equipo de revisión.
            -- Antes se usaba la novedad "Conductor lejos del lugar de destino"
            -- como si fuera el veredicto, y NO lo es: es el motivo por el que el
            -- servicio entra a revisión. Monitoreo lo demostró con dos servicios
            -- que tienen LA MISMA novedad — uno quedó "Sin fraude / Finalizado
            -- por conductor" y el otro "Marcado como fraude". La novedad es el
            -- camino a la revisión; la marcación es el destino.
            toUInt8(es_fraude)                                       AS flag_fraude,
            -- La razón que Monitoreo definió como marcación válida:
            -- "Lejos de ubicación de destino" = dropoff_distance.
            toUInt8(es_fraude AND fraud_reason = 'dropoff_distance') AS flag_fraude_dropoff,
            -- La novedad que el pedido llama "Lejos de ubicación de destino".
            -- Se contemplan las dos redacciones: el motor escribe unas en
            -- español y otras en inglés sobre el mismo caso.
            toUInt8(positionCaseInsensitive(novedades, 'lejos del lugar de destino') > 0
                 OR positionCaseInsensitive(novedades, 'far from destination') > 0) AS flag_lejos,
            -- v3.3.129 — FRAUDE vs MALA PRÁCTICA, separados por la DISTANCIA REAL
            -- entre el cierre y el destino.
            --
            -- La novedad "Conductor lejos del lugar de destino" es la señal cruda:
            -- dice que el cierre ocurrió lejos, pero NO distingue "nunca llegó" de
            -- "llegó y cerró antes". Contarla toda como fraude etiquetaba mal a un
            -- tercio de los casos. Medido sobre julio 2026 (6.465 servicios con esa
            -- novedad): 2.128 cerraron DENTRO del radio —mediana 43 m, mínimo 2 m—
            -- o sea que el piloto estaba prácticamente encima del destino.
            --
            -- Eso es exactamente la definición de mala práctica que dio Monitoreo:
            -- "el GPS muestra que sí llegó, pero la finalización se marcó antes".
            -- No hay contradicción con la novedad: el motor la escribe en el
            -- MOMENTO DEL CIERRE (lejos) y el último evento con GPS muestra que
            -- DESPUÉS sí llegó. Las dos cosas son ciertas a la vez.
            --
            -- El criterio anterior exigía `pagado_piloto = 0`, y como en estos
            -- tipos de pago se le paga al piloto en el 99,9% de los casos, la
            -- métrica daba 0 siempre: la tarjeta quedaba decorativa.
            toUInt8(cierre_lon IS NOT NULL AND cierre_lat IS NOT NULL
             AND geoDistance(cierre_lon,cierre_lat,end_lon,end_lat) <= radio)     AS flag_mala_practica,
            -- Zona gris: fuera del radio pero a menos de 1 km. Se reporta APARTE
            -- en vez de forzarla a un lado. Monitoreo advirtió que esta validación
            -- "es relativa y puede requerir revisión manual"; repartir la duda a
            -- dedo sería inventar precisión que no tenemos.
            toUInt8(cierre_lon IS NOT NULL AND cierre_lat IS NOT NULL
             AND geoDistance(cierre_lon,cierre_lat,end_lon,end_lat) > radio
             AND geoDistance(cierre_lon,cierre_lat,end_lon,end_lat) <= 1000)      AS flag_zona_gris,
            toUInt8(cierre_lon IS NOT NULL AND cierre_lat IS NOT NULL
             AND geoDistance(cierre_lon,cierre_lat,end_lon,end_lat) > 1000)       AS flag_lejos_real,
            toUInt8(cierre_lon IS NULL OR cierre_lat IS NULL)                     AS flag_sin_gps,
            -- Fuentes de pago concurrentes. Más de una ⇒ HÍBRIDO.
            -- En un servicio marcado como fraude el cobro se revierte, así que
            -- `cobrado` queda en 0 y el método declarado es lo único que queda
            -- para saber por dónde se pagaba. Sin esto, los 17 marcados caerían
            -- todos en 'OTRO'.
            toUInt8(metodo = '3' AND (ifNull(cobrado,0) > 0 OR es_fraude = 1)) AS src_tc,
            toUInt8(metodo = '1' AND (ifNull(cobrado,0) > 0 OR es_fraude = 1)) AS src_efectivo,
            toUInt8(monto_promo  > 0)                                AS src_promo,
            toUInt8(monto_picash > 0)                                AS src_picash,
            toUInt8(monto_empresa > 0)                               AS src_empresa
        FROM b
    ),
    tipificado AS (
        -- El B2B se evalúa ANTES que las demás fuentes: un servicio facturado a
        -- una empresa suele traer también movimientos de billetera del piloto, y
        -- si se mirara primero el resto caería en HÍBRIDO sin serlo. Paga la
        -- compañía, punto — y por eso queda fuera del módulo, igual que el
        -- efectivo puro.
        SELECT *,
               (toUInt8(src_tc) + toUInt8(src_efectivo)
                + toUInt8(src_promo) + toUInt8(src_picash)) AS n_fuentes,
               multiIf(
                 src_empresa = 1, 'EMPRESA',
                 (toUInt8(src_tc) + toUInt8(src_efectivo)
                  + toUInt8(src_promo) + toUInt8(src_picash)) >= 2, 'HÍBRIDO',
                 src_tc       = 1, 'TC',
                 -- v3.3.133: el promocode PURO se cuenta dentro de PICASH. Los
                 -- dos son saldo de billetera del pasajero y Monitoreo los lee
                 -- como lo mismo; además, como un promocode nunca alcanza a
                 -- cubrir la tarifa completa, en la práctica casi siempre se
                 -- combina y termina en HÍBRIDO. La tarjeta separada quedaba en
                 -- cero y sólo agregaba ruido. La composición del HÍBRIDO sigue
                 -- distinguiendo el promocode (ver `composicion`).
                 (src_picash = 1 OR src_promo = 1), 'PICASH',
                 src_efectivo = 1, 'EFECTIVO',
                                   'OTRO'
               ) AS tipo_pago,
               -- Desglose del VALOR por medio de pago. Un pago mixto (TC +
               -- Pica$h, Pica$h + Efectivo…) se reparte entre sus medios:
               --   · Pica$h y Promocode = lo que se cobró de la billetera
               --     (tope: el valor del servicio);
               --   · el resto lo cubrió el medio declarado (TC o Efectivo);
               --     si no hay ninguno declarado queda "sin identificar".
               -- Se expresa como PARTICIPACIÓN (s_*, suma 1) para poder aplicarla
               -- tanto al valor final (bandeja) como a la tarifa original
               -- (fraude, donde el valor final queda en 0 al anularse).
               if(flag_fraude = 1 AND monto = 0, monto_original, monto)     AS base_valor,
               least(monto_picash, base_valor)                               AS v_picash_abs,
               least(monto_promo, greatest(base_valor - v_picash_abs, 0))    AS v_promo_abs,
               greatest(base_valor - v_picash_abs - v_promo_abs, 0)          AS v_resto_abs,
               if(base_valor > 0, v_picash_abs / base_valor, 0)              AS s_picash,
               if(base_valor > 0, v_promo_abs  / base_valor, 0)              AS s_promo,
               if(base_valor > 0 AND src_tc = 1, v_resto_abs / base_valor, 0) AS s_tc,
               if(base_valor > 0 AND src_tc = 0 AND src_efectivo = 1, v_resto_abs / base_valor, 0) AS s_efectivo,
               if(base_valor > 0 AND src_tc = 0 AND src_efectivo = 0, v_resto_abs / base_valor, 0) AS s_sin_id
        FROM clasificado
    )
  SQL

  # Sufijo KPIS: una fila por tipo de pago con las métricas de la Tarea 1.
  # Lista de métricas de la Bandeja, COMPARTIDA por las dos vistas (por tipo de
  # pago y por mes × país). Si se duplicara, las dos se desincronizarían en el
  # primer cambio — ya pasó antes en este módulo.
  METRICAS_BANDEJA = <<~'SQL'.freeze
        count()                                                          AS total,
        round(sum(monto))                                                AS monto_total,
        countIf(flag_bandeja = 1)                                          AS bandeja,
        round(sumIf(monto, flag_bandeja = 1))                              AS monto_bandeja,
        -- ⭐ FRAUDE = marcación real del equipo (fraud_booking / status 302).
        countIf(flag_fraude = 1)                                              AS fraude,
        -- El monto que se dejó de pagar: la tarifa ORIGINAL de los marcados a
        -- los que se les anuló el valor final. Es el "valor evitado por fraude".
        round(sumIf(monto_original, flag_fraude = 1 AND monto = 0))            AS valor_evitado,
        countIf(flag_fraude = 1 AND monto = 0)                                 AS n_valor_evitado,
        -- Subconjunto con la razón que Monitoreo definió como marcación válida.
        countIf(flag_fraude_dropoff = 1)                                       AS fraude_dropoff,
        round(sumIf(monto_original, flag_fraude_dropoff = 1 AND monto = 0))    AS valor_evitado_dropoff,
        -- Contexto de la bandeja: entre los que entraron por la novedad "lejos
        -- del destino" y NO fueron marcados, cuántos cerraron lejos de verdad.
        -- ⚠️ NO es fraude: son casos que el equipo revisó y dejó pasar. Se
        -- muestran como "cerró lejos · sin marcar" para poder auditarlos.
        countIf(flag_bandeja = 1 AND flag_lejos = 1 AND flag_lejos_real = 1
                AND flag_fraude = 0)                                                AS lejos_sin_marcar,
        round(sumIf(monto, flag_bandeja = 1 AND flag_lejos = 1 AND flag_lejos_real = 1
                AND flag_fraude = 0))                                               AS monto_lejos_sin_marcar,
        -- Casos con la novedad que NO son fraude, desglosados.
        countIf(flag_bandeja = 1 AND flag_lejos = 1 AND flag_zona_gris = 1)          AS zona_gris,
        round(sumIf(monto, flag_bandeja = 1 AND flag_lejos = 1 AND flag_zona_gris = 1)) AS monto_zona_gris,
        countIf(flag_bandeja = 1 AND flag_lejos = 1 AND flag_sin_gps = 1)            AS sin_gps,
        -- Total con la novedad, sin importar la distancia. Es el número que el
        -- módulo reportaba como "fraude" antes de separar por distancia.
        countIf(flag_bandeja = 1 AND flag_lejos = 1)                                 AS novedad_lejos_destino,
        -- MALA PRÁCTICA = novedad "lejos del destino" pero el cierre quedó
        -- DENTRO del radio: el piloto sí llegó, solo cerró antes de tiempo.
        countIf(flag_bandeja = 1 AND flag_lejos = 1 AND flag_mala_practica = 1
                AND flag_fraude = 0)                                                AS mala_practica,
        round(sumIf(monto, flag_bandeja = 1 AND flag_lejos = 1 AND flag_mala_practica = 1
                AND flag_fraude = 0))                                               AS monto_mala_practica,
        countIf(pagado_piloto > 0)                                        AS pagados,
        countIf(monto > 40000)                                            AS mayores_40k,
        round(sumIf(monto, monto > 40000))                                AS monto_mayores_40k
  SQL

  # v3.3.133: además del tipo, se agrupa por la COMPOSICIÓN del pago — qué
  # fuentes concurrieron, en orden fijo. Para TC y PICASH es una sola fuente y
  # la fila es la misma de antes; para HÍBRIDO abre una fila por combinación
  # ("TC + Pica$h", "TC + Efectivo", …), que es el desglose que pidió Monitoreo.
  # El controller vuelve a sumar por tipo para armar la tarjeta, así que el
  # total de cada tarjeta no cambia por este GROUP BY extra.
  COMPOSICION_PAGO = <<~'SQL'.freeze
        arrayStringConcat(
          arrayFilter(x -> x != '', [
            if(src_tc       = 1, 'TC',        ''),
            if(src_picash   = 1, 'Pica$h',    ''),
            if(src_promo    = 1, 'Promocode', ''),
            if(src_efectivo = 1, 'Efectivo',  '')
          ]), ' + ')                                                     AS composicion
  SQL

  # Desglose de lo caído en BANDEJA y del FRAUDE por medio de pago. Prefijos:
  #   vb_ = valor en bandeja aportado por el medio     nb_ = servicios en bandeja donde participa
  #   vf_ = tarifa de los fraudes aportada por el medio nf_ = fraudes donde participa
  #   ve_ = valor evitado (tarifa anulada) por medio    nmp_/vmp_ = mala práctica
  # Los vb_ suman monto_bandeja y los ve_ suman valor_evitado: cuadran con el
  # consolidado. Los n* se superponen (un TC + Pica$h cuenta en los dos).
  MEDIOS_BANDEJA = <<~'SQL'.freeze
        round(sumIf(monto * s_tc,       flag_bandeja = 1))                     AS vb_tc,
        round(sumIf(monto * s_picash,   flag_bandeja = 1))                     AS vb_picash,
        round(sumIf(monto * s_promo,    flag_bandeja = 1))                     AS vb_promo,
        round(sumIf(monto * s_efectivo, flag_bandeja = 1))                     AS vb_efectivo,
        round(sumIf(monto * s_sin_id,   flag_bandeja = 1))                     AS vb_sin_id,
        countIf(flag_bandeja = 1 AND s_tc > 0)                                 AS nb_tc,
        countIf(flag_bandeja = 1 AND (s_picash > 0 OR s_promo > 0))            AS nb_picash,
        countIf(flag_bandeja = 1 AND s_efectivo > 0)                           AS nb_efectivo,
        round(sumIf(base_valor * s_tc,                flag_fraude = 1))        AS vf_tc,
        round(sumIf(base_valor * (s_picash + s_promo), flag_fraude = 1))       AS vf_picash,
        round(sumIf(base_valor * s_efectivo,          flag_fraude = 1))        AS vf_efectivo,
        round(sumIf(base_valor * s_sin_id,            flag_fraude = 1))        AS vf_sin_id,
        countIf(flag_fraude = 1 AND s_tc > 0)                                  AS nf_tc,
        countIf(flag_fraude = 1 AND (s_picash > 0 OR s_promo > 0))             AS nf_picash,
        countIf(flag_fraude = 1 AND s_efectivo > 0)                            AS nf_efectivo,
        round(sumIf(monto_original * s_tc,                flag_fraude = 1 AND monto = 0)) AS ve_tc,
        round(sumIf(monto_original * (s_picash + s_promo), flag_fraude = 1 AND monto = 0)) AS ve_picash,
        round(sumIf(monto_original * s_efectivo,          flag_fraude = 1 AND monto = 0)) AS ve_efectivo,
        countIf(flag_bandeja = 1 AND flag_lejos = 1 AND flag_mala_practica = 1 AND flag_fraude = 0
                AND s_tc > 0)                                                  AS nmp_tc,
        countIf(flag_bandeja = 1 AND flag_lejos = 1 AND flag_mala_practica = 1 AND flag_fraude = 0
                AND (s_picash > 0 OR s_promo > 0))                             AS nmp_picash,
        round(sumIf(monto * s_tc, flag_bandeja = 1 AND flag_lejos = 1 AND flag_mala_practica = 1
                AND flag_fraude = 0))                                          AS vmp_tc,
        round(sumIf(monto * (s_picash + s_promo), flag_bandeja = 1 AND flag_lejos = 1
                AND flag_mala_practica = 1 AND flag_fraude = 0))               AS vmp_picash
  SQL

  KPIS_SUFFIX_BANDEJA = <<~SQL
    SELECT
        tipo_pago,
    #{COMPOSICION_PAGO.chomp},
    #{METRICAS_BANDEJA.chomp},
    #{MEDIOS_BANDEJA}
    FROM tipificado
    -- El EFECTIVO PURO queda fuera del módulo. En efectivo el piloto cobra en
    -- mano: no hay transacción de pago en la billetera contra la cual medir, así
    -- que `pagado_piloto` es 0 para todos y las métricas que dependen de eso
    -- pierden sentido. Medido sobre julio 2026 con el efectivo dentro, el
    -- criterio GPS marcaba como fraude 223.867 de 224.232 servicios (99,8%) y
    -- $3,15 mil millones, y el "valor evitado" daba $188M de plata que nunca se
    -- iba a pagar por billetera. Cifras falsas.
    -- Los pagos MIXTOS con efectivo (efectivo + promo, efectivo + TC) SÍ entran:
    -- caen en HÍBRIDO porque tienen otra fuente además del efectivo.
    --
    -- El B2B (EMPRESA) también queda fuera: lo factura la compañía, no es un pago
    -- del pasajero y no pertenece a ninguno de los tres tipos del módulo.
    WHERE tipo_pago NOT IN ('EFECTIVO', 'EMPRESA')
    GROUP BY tipo_pago, composicion
    ORDER BY total DESC
  SQL

  # ── Desglose MES × PAÍS × tipo de pago (v3.3.132) ──────────────────────
  # Mismas métricas, otro corte. Permite ver la evolución mes a mes sin perder
  # de vista en qué país pasa.
  MENSUAL_SUFFIX_BANDEJA = <<~SQL
    SELECT
        mes,
        pais_nombre,
        tipo_pago,
    #{METRICAS_BANDEJA}
    FROM tipificado
    WHERE tipo_pago NOT IN ('EFECTIVO', 'EMPRESA')
    GROUP BY mes, pais_nombre, tipo_pago
    ORDER BY mes DESC, pais_nombre ASC, total DESC
  SQL

  # ── Entrega 2 ──────────────────────────────────────────────────────────
  # TIEMPOS DE PAGO + INDICADOR DE GESTIÓN, solo sobre servicios de bandeja.
  #
  # tiempo de pago = primer pago al piloto − finalización del servicio.
  #
  # La finalización sale de `rend_at`, que está poblada en prácticamente el 100%
  # de los servicios finalizados (18.988/18.988 en la muestra de julio). Se
  # descartó parsear `events`: es mucho más caro y el event_cd de cierre no es
  # único (24 en unos casos, 1 o 302 en otros).
  #
  # INDICADOR DE GESTIÓN — "gestionado" = pagado en ≤ 24 h desde la finalización.
  #   · Se excluyen del denominador los servicios que entraron a bandeja en
  #     SÁBADO o DOMINGO (hora Bogotá), como se pidió: no deben castigar al
  #     equipo. Se reportan aparte en `excluidos_finde`.
  #   · Un servicio SIN pago solo entra al denominador si ya pasaron más de 24 h
  #     desde que terminó. Si terminó hace 3 horas todavía está en plazo y
  #     contarlo como mal gestionado sería castigar al equipo por un servicio
  #     que aún no vence. Los que sí vencieron cuentan como no gestionados.
  Q_PAGOS_TIEMPOS = PAGOS_BANDEJA_CTE + <<~'SQL'
    SELECT
        tipo_pago,
        count()                                                      AS bandeja,
        countIf(mins IS NOT NULL)                                    AS con_pago,
        countIf(mins IS NULL)                                        AS sin_pago,
        round(avg(mins))                                             AS prom_min,
        min(mins)                                                    AS min_min,
        max(mins)                                                    AS max_min,
        round(median(mins))                                          AS mediana_min,
        -- Distribución por rangos (los que pidió Monitoreo).
        countIf(mins IS NOT NULL AND mins <= 120)                     AS r_0_2h,
        countIf(mins > 120  AND mins <= 360)                          AS r_2_6h,
        countIf(mins > 360  AND mins <= 720)                          AS r_6_12h,
        countIf(mins > 720  AND mins <= 1440)                         AS r_12_24h,
        countIf(mins > 1440)                                          AS r_mas_24h,
        -- Indicador de gestión.
        countIf(finde = 1)                                            AS excluidos_finde,
        countIf(finde = 0 AND (mins IS NOT NULL OR vencido = 1))       AS base_gestion,
        countIf(finde = 0 AND mins IS NOT NULL AND mins <= 1440)       AS gestionados
    FROM (
        SELECT tipo_pago,
               if(pago_en IS NULL, NULL, dateDiff('minute', fin_en, pago_en)) AS mins,
               toUInt8(toDayOfWeek(toTimeZone(fin_en, 'America/Bogota')) IN (6, 7)) AS finde,
               toUInt8(pago_en IS NULL AND dateDiff('hour', fin_en, now()) > 24)    AS vencido
        FROM tipificado
        WHERE tipo_pago NOT IN ('EFECTIVO', 'EMPRESA')
          AND flag_bandeja = 1
          AND fin_en IS NOT NULL
          -- Un pago anterior a la finalización es dato sucio, no un tiempo de 0.
          AND (pago_en IS NULL OR pago_en >= fin_en)
    )
    GROUP BY tipo_pago
    ORDER BY bandeja DESC
  SQL

  Q_PAGOS_BANDEJA         = PAGOS_BANDEJA_CTE + KPIS_SUFFIX_BANDEJA
  Q_PAGOS_BANDEJA_MENSUAL = PAGOS_BANDEJA_CTE + MENSUAL_SUFFIX_BANDEJA

  # ── Detalle servicio por servicio (v3.3.130) ───────────────────────────
  # Lo que hay detrás de cada tarjeta. Comparte el CTE con las métricas, así que
  # un servicio NO puede aparecer contado en una tarjeta y clasificado distinto
  # en el detalle: la clasificación se calcula una sola vez.
  # Se expone la DISTANCIA en metros porque es el dato que permite discutir el
  # veredicto — sin ella, "fraude" o "mala práctica" son etiquetas a ciegas.
  # Placeholders extra: %{tipo} (ya validado contra lista blanca en el
  # controller), %{filtro_clasificacion} y %{limite}.
  Q_PAGOS_BANDEJA_DETALLE = PAGOS_BANDEJA_CTE + <<~'SQL'
    SELECT
        booking_id,
        fecha,
        ciudad,
        pais,
        round(monto)                                      AS monto,
        tipo_pago,
        toUInt8(flag_bandeja)                             AS en_bandeja,
        substring(novedades, 1, 200)                      AS novedades,
        -- El fraude MARCADO manda sobre cualquier heurística: si el equipo lo
        -- marcó, es fraude, sin importar dónde haya cerrado.
        multiIf(
          flag_fraude        = 1, 'FRAUDE MARCADO',
          flag_bandeja       = 0, 'NO BANDEJA',
          flag_lejos         = 0, 'OTRA NOVEDAD',
          flag_mala_practica = 1, 'MALA PRÁCTICA',
          flag_zona_gris     = 1, 'ZONA GRIS',
          flag_lejos_real    = 1, 'CERRÓ LEJOS · sin marcar',
                                  'SIN GPS'
        )                                                 AS clasificacion,
        fraud_reason                                      AS razon_fraude,
        status_cd,
        round(monto_original)                             AS monto_original,
        if(distancia_m IS NULL, NULL, round(distancia_m)) AS distancia_m,
        toUInt8(pagado_piloto > 0)                        AS pagado,
        if(pago_en IS NULL OR fin_en IS NULL, NULL,
           dateDiff('minute', fin_en, pago_en))           AS minutos_pago
    FROM tipificado
    WHERE tipo_pago = '%{tipo}'
      %{filtro_clasificacion}
    ORDER BY en_bandeja DESC, distancia_m DESC NULLS LAST, monto DESC
    LIMIT %{limite}
  SQL

  # Helper: filtro adicional por país/ciudad (replica _pagos_filtro Python)
  def self.pagos_filtro(pais_iso, ciudad = nil)
    parts = []
    parts << "AND b.g_country='#{pais_iso}'" if pais_iso && !pais_iso.to_s.strip.empty?
    parts << "AND b.g_adm_area_lv_1='#{QueriesService.lit(ciudad)}'" if ciudad && !ciudad.to_s.strip.empty?
    parts.join(" ")
  end

  # ════════════════════════════════════════════════════════════════════════
  # ESTAFA (Bloque D, paridad api.py 3406-3863)
  # Detecta servicios con patrón financiero de estafa:
  #   Vía A: bookings cancelados por denuncia (cancelation_reason_cd=21) o
  #          seguridad (cd=13) Y con evento 26 confirmado.
  #   Vía B: servicios de mensajería (requested_service_type_id =
  #          '5c71b03a58b9ba10fa6393cf'), cualquier estado, cuyas pd.indications
  #          contengan al menos una palabra de KW_ESTAFA (51 keywords del
  #          EstafaController).
  # Para no traer millones de mensajerías limpias, se pre-filtra en SQL con
  # multiSearchAnyCaseInsensitive(indications, %{kws_estafa}).
  # ════════════════════════════════════════════════════════════════════════

  # Detalle: hasta %{limit_filas} filas enriquecidas con país, ciudad, IMEI,
  # nombre, estado de suspensión, etc. Una fila por booking (LIMIT 1 BY _id).
  Q_ESTAFA_BASE = <<~'SQL'
    WITH
    mensajeria_type AS (SELECT '5c71b03a58b9ba10fa6393cf' AS id),
    bk_raw AS (
        SELECT
            b._id,
            b.driver_id,
            b.passenger_id,
            b.company_id,
            toString(b.requested_service_type_id) AS service_type_id,
            toTimeZone(coalesce(b.scheduled_at, b.created_at), 'America/Bogota') AS fecha_servicio,
            CASE toInt64OrZero(b.cancelation_reason_cd)
                WHEN 21 THEN 'user_denounce'
                WHEN 13 THEN 'Security_issues'
                WHEN 0  THEN 'completed/active'
                ELSE concat('other_cancel_', toString(toInt64OrZero(b.cancelation_reason_cd)))
            END AS cancelation_reason,
            JSONExtractInt(
                arrayFirst(
                    x -> JSONExtractInt(x, 'event_cd') = 26,
                    JSONExtract(ifNull(b.events, '[]'), 'Array(String)')
                ),
                'event_cd'
            ) AS estado_cancelacion,
            toInt64OrZero(b.cancelation_reason_cd) AS cancel_reason_cd,
            -- Coordenadas de creación del servicio (origen), formato 'lat,lng'
            -- listo para Google Maps. Mismo criterio que el módulo de Alertas
            -- por Creación de Servicios (origin_geojson: coord[1]=lon, coord[2]=lat).
            CASE
                WHEN JSONExtractFloat(coalesce(b.origin_geojson, ''), 'coordinates', 2) != 0
                THEN concat(
                    toString(JSONExtractFloat(coalesce(b.origin_geojson, ''), 'coordinates', 2)), ',',
                    toString(JSONExtractFloat(coalesce(b.origin_geojson, ''), 'coordinates', 1)))
                ELSE ''
            END AS coordenadas,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE (
            toInt64OrZero(b.cancelation_reason_cd) IN (21, 13)
            OR toString(b.requested_service_type_id) = (SELECT id FROM mensajeria_type)
        )
          AND b.created_at >= toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          %{filtro_pais}
    ),
    bk AS (
        SELECT * FROM bk_raw
        WHERE rn = 1
          AND (
              (cancel_reason_cd IN (21, 13) AND estado_cancelacion = 26)
              OR service_type_id = (SELECT id FROM mensajeria_type)
          )
    ),
    -- Cuentas cuyo NOMBRE suplanta al soporte de Picap (NOMBRES_ALERTA del
    -- controller). Cuenta como una palabra FUERTE: un servicio de estas cuentas
    -- tiene señal aunque sus indicaciones no traigan ninguna palabra clave.
    -- Se compara sin tildes, sin mayúsculas y con espacios simples.
    cuentas_alerta AS (
        SELECT _id
        FROM (
            SELECT _id, trimBoth(replaceRegexpAll(
                       replaceRegexpAll(normalizeUTF8NFD(lowerUTF8(ifNull(name, ''))), '\p{Mn}', ''),
                       '\s+', ' ')) AS nombre_norm
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT passenger_id FROM bk)
        )
        WHERE multiSearchAny(nombre_norm, %{nombres_alerta}) > 0
           -- Variantes del mismo patrón: "soport…" junto a picap/pibox
           -- ("Soport Picap Tecn Pibox", "Soport Tecn Picab Pibox"…).
           OR (position(nombre_norm, 'soport') > 0
               AND multiSearchAny(nombre_norm, %{nombres_marcas}) > 0)
    ),
    pax AS (
        SELECT
            p._id AS id_user,
            p.name AS name_user,
            toString(p.is_driver_suspended) AS status_driver_suspend,
            toString(p.suspended)           AS status_user_suspend,
            toString(p.expelled)            AS status_expelled,
            p.g_country AS pais,
            p.g_adm_area_lv_1 AS departamento,
            p.g_adm_area_lv_2 AS city
        FROM picapmongoprod.passengers p
        WHERE p._id IN (SELECT passenger_id FROM bk)
    ),
    sess AS (
        SELECT
            passenger_id AS id_user,
            imei,
            active AS status_imei,
            ROW_NUMBER() OVER (PARTITION BY passenger_id ORDER BY created_at DESC) AS rn
        FROM picapmongoprod.sessions
        WHERE passenger_id IN (SELECT passenger_id FROM bk)
        QUALIFY rn = 1
    )
    SELECT
        bk.fecha_servicio,
        bk._id          AS booking_id,
        bk.driver_id,
        bk.passenger_id AS user_id,
        bk.service_type_id,
        bk.cancel_reason_cd,
        c.name          AS name_company,
        pax.name_user,
        pax.status_driver_suspend,
        pax.status_user_suspend,
        pax.status_expelled,
        sess.status_imei,
        sess.imei       AS imei_sesion,
        pax.pais,
        pax.departamento,
        pax.city,
        bk.cancelation_reason,
        bk.coordenadas,
        pd.indications,
        -- v3.3.136: el veredicto de cada fila lo arma el controller y necesita
        -- estas dos banderas, no solo las palabras. Una denuncia con señal es
        -- ESTAFA; una mensajería con señal que nadie denunció es SOSPECHA; un
        -- corporativo sin denuncia no se marca nunca.
        (bk.cancel_reason_cd IN (21, 13) AND bk.estado_cancelacion = 26) AS es_denuncia,
        notEmpty(ifNull(bk.company_id, ''))                              AS es_b2b,
        (bk.passenger_id IN (SELECT _id FROM cuentas_alerta))            AS nombre_alerta
    FROM bk
    LEFT JOIN pax  ON bk.passenger_id = pax.id_user
    LEFT JOIN sess ON bk.passenger_id = sess.id_user
    LEFT JOIN picapmongoprod.companies c ON bk.company_id = c._id
    INNER JOIN picapmongoprod.packages pd ON pd.booking_id = bk._id
    WHERE (bk.cancel_reason_cd IN (21, 13) AND bk.estado_cancelacion = 26)
       OR (
            NOT notEmpty(ifNull(bk.company_id, ''))
            AND (
                multiSearchAnyCaseInsensitive(coalesce(pd.indications, ''), %{kws_fuertes}) > 0
                OR arrayCount(x -> x > 0,
                     multiSearchAllPositionsCaseInsensitive(coalesce(pd.indications, ''), %{kws_debiles})) >= 2
                OR bk.passenger_id IN (SELECT _id FROM cuentas_alerta)
            )
          )
    ORDER BY bk.fecha_servicio DESC
    LIMIT 1 BY bk._id
    LIMIT %{limit_filas}
  SQL

  # ── Submódulo "Alertas Cárceles" (dentro de Servicios Estafa) ──────────────
  # Detecta creación de cuentas/servicios originados DENTRO DEL PREDIO de una
  # cárcel de Colombia (o en su perímetro inmediato). El match coordenada→cárcel
  # se hace en ClickHouse: las cárceles se inyectan como tabla inline
  # (%{carceles_values}, generada por CarcelesCo.values_sql — UNA FILA POR
  # ANILLO del predio) y se cruzan contra el ORIGEN de cada booking
  # (origin_geojson).
  #
  # v3.3.120 — la detección dejó de ser "círculo alrededor de un punto
  # aproximado" y pasó a ser pointInPolygon() sobre el polígono real del predio
  # (OSM). Con los puntos aproximados anteriores el 100% de las alertas eran
  # falsos positivos (p.ej. el punto de "El Buen Pastor" estaba a 3 km de la
  # cárcel, sobre una avenida). Dos pasos:
  #   1. Prefiltro barato: geoDistance(origen, centroide) <= radio_bbox
  #      (radio que cubre todo el predio + margen). Descarta el 99,99%.
  #   2. Exacto: pointInPolygon(origen, predio) => en_predio = 1.
  #      Si no cae dentro, se acepta el perímetro: dist <= radio equivalente
  #      del predio + margen (tolerancia GPS).
  # NOTA: pointInPolygon exige tupla NO nullable => assumeNotNull en olon/olat.
  #
  # Se conserva la cárcel MÁS cercana por servicio (priorizando las que
  # contienen el punto) y se trae la fecha de creación de la cuenta
  # (passengers.created_at) para distinguir "Creación de Cuenta" (cuenta nueva)
  # de "Creación de Servicio".
  # Placeholders: %{desde} %{hasta} (YYYY-MM-DD), %{carceles_values},
  #   %{filtro_estado} (opcional), %{limit_filas}.
  Q_CARCELES = <<~'SQL'
    WITH
    carceles AS (
        %{carceles_values}
    ),
    origins AS (
        SELECT
            b._id                                                               AS booking_id,
            b.passenger_id                                                      AS passenger_id,
            b.driver_id                                                         AS driver_id,
            -- FECHA DEL SERVICIO = created_at, que es lo mismo que filtra el
            -- WHERE. Antes era coalesce(scheduled_at, created_at): un servicio
            -- programado mostraba la fecha de la programación (otro día, otro
            -- mes) aunque se hubiera filtrado por la de creación, y donde
            -- scheduled_at viene en cero la fecha salía directamente en 1970.
            -- El módulo alerta sobre la CREACIÓN en zona de cárcel, así que la
            -- fecha que corresponde mostrar es la de creación.
            toTimeZone(b.created_at, 'America/Bogota')                          AS fecha_servicio,
            -- La programación no se pierde: viaja aparte y el front la muestra
            -- solo cuando existe de verdad (> 1970) y cae en otro día.
            toTimeZone(coalesce(b.scheduled_at, toDateTime(0)), 'America/Bogota') AS fecha_programada,
            assumeNotNull(JSONExtractFloat(b.origin_geojson, 'coordinates', 1)) AS olon,
            assumeNotNull(JSONExtractFloat(b.origin_geojson, 'coordinates', 2)) AS olat
        FROM picapmongoprod.bookings b
        WHERE b.g_country = 'CO'
          -- Los límites se interpretan en hora de Bogotá (created_at está en UTC):
          -- filtrando "julio" entraban servicios de las últimas 5 horas del 30 de
          -- junio y se perdían las últimas 5 horas del 31 de julio. Se compara
          -- contra la columna cruda para no perder el índice primario.
          AND b.created_at >= toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          AND notEmpty(b.origin_geojson)
          AND JSONExtractFloat(b.origin_geojson, 'coordinates', 2) != 0
          AND JSONExtractFloat(b.origin_geojson, 'coordinates', 1) != 0
          %{filtro_estado}
    ),
    -- CROSS JOIN origen × predios. Paso 1 (WHERE): prefiltro por el círculo que
    -- cubre el predio — barato y descarta casi todo. Paso 2 (HAVING implícito en
    -- el segundo AND): dentro del polígono, o dentro del perímetro (predio +
    -- margen GPS).
    matches AS (
        SELECT
            o.booking_id, o.passenger_id, o.driver_id, o.fecha_servicio,
            o.fecha_programada, o.olon, o.olat,
            c.nombre        AS carcel,
            c.ciudad        AS carcel_ciudad,
            c.departamento  AS carcel_departamento,
            c.aprox         AS carcel_aprox,
            pointInPolygon((o.olon, o.olat), c.poligono)   AS dentro,
            -- Distancia AL PREDIO (no al centroide): mínimo a los vértices del
            -- anillo. Los anillos vienen densificados a un vértice cada 40 m,
            -- así que el error contra la distancia real al muro es <= 20 m.
            if(pointInPolygon((o.olon, o.olat), c.poligono), 0.0,
               arrayMin(arrayMap(p -> geoDistance(o.olon, o.olat, p.1, p.2), c.poligono))) AS dist_m
        FROM origins o
        CROSS JOIN carceles c
        WHERE geoDistance(o.olon, o.olat, c.lon, c.lat) <= c.radio_bbox
          AND (pointInPolygon((o.olon, o.olat), c.poligono)
               OR arrayMin(arrayMap(p -> geoDistance(o.olon, o.olat, p.1, p.2), c.poligono)) <= c.margen)
    ),
    -- Cárcel más relevante por servicio: primero la que CONTIENE el punto,
    -- luego la más cercana. GROUP BY booking_id (solo) deduplica los posibles
    -- duplicados de bookings (ReplacingMergeTree sin FINAL) y los varios
    -- anillos de un mismo predio; el origen de creación es inmutable, así que
    -- any() es estable.
    nearest AS (
        SELECT
            booking_id,
            any(passenger_id)   AS passenger_id,
            any(driver_id)      AS driver_id,
            any(fecha_servicio) AS fecha_servicio,
            any(fecha_programada) AS fecha_programada,
            any(olon)           AS olon,
            any(olat)           AS olat,
            max(dentro)                                          AS en_predio,
            argMin(carcel,              (1 - dentro, dist_m))    AS carcel,
            argMin(carcel_ciudad,       (1 - dentro, dist_m))    AS carcel_ciudad,
            argMin(carcel_departamento, (1 - dentro, dist_m))    AS carcel_departamento,
            argMin(carcel_aprox,        (1 - dentro, dist_m))    AS carcel_aprox,
            round(min(dist_m), 1)                                AS distancia_m
        FROM matches
        GROUP BY booking_id
    ),
    -- Nombre + fecha de creación de la cuenta (lookup por _id: índice, no scan).
    pax AS (
        SELECT
            _id AS passenger_id,
            name AS name_user,
            toTimeZone(created_at, 'America/Bogota') AS cuenta_creada
        FROM picapmongoprod.passengers FINAL
        WHERE _id IN (SELECT DISTINCT passenger_id FROM nearest)
    )
    SELECT
        n.booking_id,
        n.passenger_id,
        n.driver_id,
        n.fecha_servicio,
        n.fecha_programada,
        concat(toString(round(n.olat, 6)), ',', toString(round(n.olon, 6))) AS coordenadas,
        n.carcel,
        n.carcel_ciudad,
        n.carcel_departamento,
        n.carcel_aprox,
        n.en_predio,
        n.distancia_m,
        p.name_user,
        p.cuenta_creada,
        row_number() OVER (PARTITION BY n.passenger_id ORDER BY n.fecha_servicio ASC) AS rn_pax
    FROM nearest n
    LEFT JOIN pax p ON p.passenger_id = n.passenger_id
    ORDER BY n.fecha_servicio DESC
    LIMIT %{limit_filas}
  SQL

  # Agregado por día — total real sin LIMIT
  Q_ESTAFA_AGREGADO = <<~'SQL'
    WITH
    mensajeria_type AS (SELECT '5c71b03a58b9ba10fa6393cf' AS id),
    bk_raw AS (
        SELECT
            b._id,
            b.passenger_id,
            b.company_id,
            toTimeZone(coalesce(b.scheduled_at, b.created_at), 'America/Bogota') AS fecha_servicio,
            toTimeZone(b.created_at, 'America/Bogota') AS fecha_creacion,
            toString(b.requested_service_type_id) AS service_type_id,
            toInt64OrZero(b.cancelation_reason_cd) AS cancel_reason_cd,
            JSONExtractInt(
                arrayFirst(
                    x -> JSONExtractInt(x, 'event_cd') = 26,
                    JSONExtract(ifNull(b.events, '[]'), 'Array(String)')
                ),
                'event_cd'
            ) AS estado_cancelacion,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE (
            toInt64OrZero(b.cancelation_reason_cd) IN (21, 13)
            OR toString(b.requested_service_type_id) = (SELECT id FROM mensajeria_type)
        )
          AND b.created_at >= toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          %{filtro_pais}
    ),
    bk AS (
        SELECT * FROM bk_raw
        WHERE rn = 1
          AND (
              (cancel_reason_cd IN (21, 13) AND estado_cancelacion = 26)
              OR service_type_id = (SELECT id FROM mensajeria_type)
          )
    ),
    -- Cuentas cuyo NOMBRE suplanta al soporte de Picap (NOMBRES_ALERTA del
    -- controller). Cuenta como una palabra FUERTE: un servicio de estas cuentas
    -- tiene señal aunque sus indicaciones no traigan ninguna palabra clave.
    -- Se compara sin tildes, sin mayúsculas y con espacios simples.
    cuentas_alerta AS (
        SELECT _id
        FROM (
            SELECT _id, trimBoth(replaceRegexpAll(
                       replaceRegexpAll(normalizeUTF8NFD(lowerUTF8(ifNull(name, ''))), '\p{Mn}', ''),
                       '\s+', ' ')) AS nombre_norm
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT passenger_id FROM bk)
        )
        WHERE multiSearchAny(nombre_norm, %{nombres_alerta}) > 0
           -- Variantes del mismo patrón: "soport…" junto a picap/pibox
           -- ("Soport Picap Tecn Pibox", "Soport Tecn Picab Pibox"…).
           OR (position(nombre_norm, 'soport') > 0
               AND multiSearchAny(nombre_norm, %{nombres_marcas}) > 0)
    )
    /* v3.3.136 — la TASA se calcula solo sobre DENUNCIAS.
       Antes el universo mezclaba dos cosas incomparables: denuncias de usuarios y
       mensajerías que entraban únicamente por tener una palabra clave. Esas
       segundas entraban ya marcadas como estafa, porque la condición de entrada
       era la misma que la de culpabilidad — 100% de culpables por construcción.
       Julio 2026: de 18.616 servicios, 5.210 eran de ese tipo e inflaban la tasa
       al 45%. Mirando solo denuncias particulares da 34,4%, contra el 34,9% de la
       revisión manual del mismo mes.
       Ahora salen tres números por día:
         total_dia    = denuncias (el universo de la tasa)
         estafa_dia   = denuncias con señal
         sospecha_dia = mensajerías SIN denuncia con señal, que se muestran en su
                        propio bloque y NO suman a la tasa. */
    SELECT
        dia,
        countIf(es_denuncia)                    AS total_dia,
        countIf(es_denuncia AND has_kw)         AS estafa_dia,
        countIf(NOT es_denuncia AND has_kw)     AS sospecha_dia
    FROM (
        SELECT
            bk._id AS booking_id,
            -- Día de CREACIÓN en hora Bogotá: lo mismo que filtra el WHERE. Con
            -- la fecha programada la gráfica mostraba días fuera del rango.
            toDate(bk.fecha_creacion) AS dia,
            (bk.cancel_reason_cd IN (21, 13) AND bk.estado_cancelacion = 26) AS es_denuncia,
            notEmpty(ifNull(bk.company_id, '')) AS es_b2b,
            -- Regla D: una palabra FUERTE, o DOS débiles juntas. Medido contra la
            -- revisión manual de julio (11.549 servicios): 99,2% de precisión y
            -- 98,4% de cobertura, contra 96,8%/98,4% de la regla vieja. Las
            -- débiles (compra, fotocopia, tirilla…) aparecen en pedidos legítimos;
            -- «compra» sola marcaba 99 servicios y ninguno era estafa.
            (
                multiSearchAnyCaseInsensitive(coalesce(pd.indications, ''), %{kws_fuertes}) > 0
                OR arrayCount(x -> x > 0,
                     multiSearchAllPositionsCaseInsensitive(coalesce(pd.indications, ''), %{kws_debiles})) >= 2
                OR bk.passenger_id IN (SELECT _id FROM cuentas_alerta)
            ) AS has_kw
        FROM bk
        INNER JOIN picapmongoprod.packages pd ON pd.booking_id = bk._id
        WHERE (bk.cancel_reason_cd IN (21, 13) AND bk.estado_cancelacion = 26)
           OR (
                -- Sin denuncia solo entra si hay señal y NO es corporativo:
                -- un B2B sin denuncia jamás se marca (pedido de Duvan). Las
                -- instrucciones corporativas —farmacia, despacho, orden médica—
                -- son justo las que disparaban falsos positivos: 1.104 en julio.
                NOT notEmpty(ifNull(bk.company_id, ''))
                AND (
                    multiSearchAnyCaseInsensitive(coalesce(pd.indications, ''), %{kws_fuertes}) > 0
                    OR arrayCount(x -> x > 0,
                         multiSearchAllPositionsCaseInsensitive(coalesce(pd.indications, ''), %{kws_debiles})) >= 2
                    OR bk.passenger_id IN (SELECT _id FROM cuentas_alerta)
                )
              )
        LIMIT 1 BY bk._id
    )
    GROUP BY dia
    ORDER BY dia
  SQL

  # Cuentas (passenger_id) únicas con / sin servicio clasificado como estafa
  Q_ESTAFA_CUENTAS = <<~'SQL'
    WITH
    mensajeria_type AS (SELECT '5c71b03a58b9ba10fa6393cf' AS id),
    bk_raw AS (
        SELECT
            b._id,
            b.passenger_id,
            toString(b.requested_service_type_id) AS service_type_id,
            toInt64OrZero(b.cancelation_reason_cd) AS cancel_reason_cd,
            JSONExtractInt(
                arrayFirst(
                    x -> JSONExtractInt(x, 'event_cd') = 26,
                    JSONExtract(ifNull(b.events, '[]'), 'Array(String)')
                ),
                'event_cd'
            ) AS estado_cancelacion,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE (
            toInt64OrZero(b.cancelation_reason_cd) IN (21, 13)
            OR toString(b.requested_service_type_id) = (SELECT id FROM mensajeria_type)
        )
          AND b.created_at >= toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          %{filtro_pais}
    ),
    bk AS (
        SELECT * FROM bk_raw
        WHERE rn = 1
          AND (
              (cancel_reason_cd IN (21, 13) AND estado_cancelacion = 26)
              OR service_type_id = (SELECT id FROM mensajeria_type)
          )
    ),
    -- Cuentas cuyo NOMBRE suplanta al soporte de Picap (NOMBRES_ALERTA del
    -- controller). Cuenta como una palabra FUERTE: un servicio de estas cuentas
    -- tiene señal aunque sus indicaciones no traigan ninguna palabra clave.
    -- Se compara sin tildes, sin mayúsculas y con espacios simples.
    cuentas_alerta AS (
        SELECT _id
        FROM (
            SELECT _id, trimBoth(replaceRegexpAll(
                       replaceRegexpAll(normalizeUTF8NFD(lowerUTF8(ifNull(name, ''))), '\p{Mn}', ''),
                       '\s+', ' ')) AS nombre_norm
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT passenger_id FROM bk)
        )
        WHERE multiSearchAny(nombre_norm, %{nombres_alerta}) > 0
           -- Variantes del mismo patrón: "soport…" junto a picap/pibox
           -- ("Soport Picap Tecn Pibox", "Soport Tecn Picab Pibox"…).
           OR (position(nombre_norm, 'soport') > 0
               AND multiSearchAny(nombre_norm, %{nombres_marcas}) > 0)
    ),
    -- v3.3.136: las cuentas se cuentan sobre el MISMO universo que la tasa —solo
    -- denuncias— para que "cuentas con estafa" no incluya a alguien cuya única
    -- señal fue un pedido de mensajería que nadie denunció.
    booking_user AS (
        SELECT
            bk._id AS booking_id,
            bk.passenger_id AS user_id,
            (
                multiSearchAnyCaseInsensitive(coalesce(pd.indications, ''), %{kws_fuertes}) > 0
                OR arrayCount(x -> x > 0,
                     multiSearchAllPositionsCaseInsensitive(coalesce(pd.indications, ''), %{kws_debiles})) >= 2
                OR bk.passenger_id IN (SELECT _id FROM cuentas_alerta)
            ) AS has_kw
        FROM bk
        INNER JOIN picapmongoprod.packages pd ON pd.booking_id = bk._id
        WHERE (
            bk.cancel_reason_cd IN (21, 13) AND bk.estado_cancelacion = 26
        )
        LIMIT 1 BY bk._id
    ),
    por_user AS (
        SELECT
            user_id,
            max(has_kw) AS user_has_estafa
        FROM booking_user
        WHERE user_id != ''
        GROUP BY user_id
    )
    SELECT
        count()                            AS total_cuentas,
        countIf(user_has_estafa)           AS cuentas_estafa,
        count() - countIf(user_has_estafa) AS cuentas_ok
    FROM por_user
  SQL

  # ── Palabras y pasajeros de las ESTAFAS del período ─────────────────────
  # Antes el «Top palabras» se contaba sobre la muestra de la tabla (las
  # 5.000 filas más recientes) y mezclaba servicios OK y sospechas: con un mes
  # de rango no reflejaba el período ni cuadraba con «Servicios — Estafa».
  # Estas dos consultas usan el MISMO universo que el KPI (denuncia confirmada
  # + señal, regla D) y SIN límite de filas, así que la suma de servicios por
  # pasajero da exactamente el KPI. Placeholders: los de Q_ESTAFA_AGREGADO más
  # %{etiqueta_nombre} (y %{limit_filas} en pasajeros).
  Q_ESTAFA_EST_CTE = <<~'SQL'
    WITH
    mensajeria_type AS (SELECT '5c71b03a58b9ba10fa6393cf' AS id),
    bk_raw AS (
        SELECT
            b._id,
            b.passenger_id,
            toTimeZone(coalesce(b.scheduled_at, b.created_at), 'America/Bogota') AS fecha_servicio,
            toInt64OrZero(b.cancelation_reason_cd) AS cancel_reason_cd,
            JSONExtractInt(
                arrayFirst(
                    x -> JSONExtractInt(x, 'event_cd') = 26,
                    JSONExtract(ifNull(b.events, '[]'), 'Array(String)')
                ),
                'event_cd'
            ) AS estado_cancelacion,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
        FROM picapmongoprod.bookings b
        WHERE (
            toInt64OrZero(b.cancelation_reason_cd) IN (21, 13)
            OR toString(b.requested_service_type_id) = (SELECT id FROM mensajeria_type)
        )
          AND b.created_at >= toDateTime('%{desde} 00:00:00', 'America/Bogota')
          AND b.created_at <= toDateTime('%{hasta} 23:59:59', 'America/Bogota')
          %{filtro_pais}
    ),
    -- Solo denuncias confirmadas: el mismo universo de la tasa.
    bk AS (
        SELECT * FROM bk_raw
        WHERE rn = 1
          AND cancel_reason_cd IN (21, 13) AND estado_cancelacion = 26
    ),
    cuentas_alerta AS (
        SELECT _id
        FROM (
            SELECT _id, trimBoth(replaceRegexpAll(
                       replaceRegexpAll(normalizeUTF8NFD(lowerUTF8(ifNull(name, ''))), '\p{Mn}', ''),
                       '\s+', ' ')) AS nombre_norm
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT passenger_id FROM bk)
        )
        WHERE multiSearchAny(nombre_norm, %{nombres_alerta}) > 0
           OR (position(nombre_norm, 'soport') > 0
               AND multiSearchAny(nombre_norm, %{nombres_marcas}) > 0)
    ),
    -- Una fila por servicio clasificado ESTAFA (denuncia + señal), con las
    -- palabras que lo dispararon. El nombre sospechoso va como una palabra más.
    est AS (
        SELECT
            bk._id          AS booking_id,
            bk.passenger_id AS user_id,
            bk.fecha_servicio,
            arrayConcat(
                if(bk.passenger_id IN (SELECT _id FROM cuentas_alerta), ['%{etiqueta_nombre}'], []),
                arrayFilter(k -> positionCaseInsensitive(coalesce(pd.indications, ''), k) > 0, %{kws_fuertes}),
                arrayFilter(k -> positionCaseInsensitive(coalesce(pd.indications, ''), k) > 0, %{kws_debiles})
            ) AS palabras,
            -- Palabra PRINCIPAL: una sola por servicio, para que el desglose por
            -- palabra sume exactamente el total de estafas. Es el nombre
            -- sospechoso si la cuenta lo tiene; si no, la palabra fuerte que
            -- aparece primero en el texto (empate: la más larga, así
            -- «gratificación» gana a «gratifica»); si no hay fuertes, la
            -- primera débil.
            multiIf(
                bk.passenger_id IN (SELECT _id FROM cuentas_alerta), '%{etiqueta_nombre}',
                notEmpty(arrayFilter(k -> positionCaseInsensitive(coalesce(pd.indications, ''), k) > 0, %{kws_fuertes})),
                tupleElement(arrayMin(arrayMap(k -> (positionCaseInsensitive(coalesce(pd.indications, ''), k), -length(k), k),
                    arrayFilter(k -> positionCaseInsensitive(coalesce(pd.indications, ''), k) > 0, %{kws_fuertes}))), 3),
                tupleElement(arrayMin(arrayMap(k -> (positionCaseInsensitive(coalesce(pd.indications, ''), k), -length(k), k),
                    arrayFilter(k -> positionCaseInsensitive(coalesce(pd.indications, ''), k) > 0, %{kws_debiles}))), 3)
            ) AS palabra_principal
        FROM bk
        INNER JOIN picapmongoprod.packages pd ON pd.booking_id = bk._id
        WHERE multiSearchAnyCaseInsensitive(coalesce(pd.indications, ''), %{kws_fuertes}) > 0
           OR arrayCount(x -> x > 0,
                multiSearchAllPositionsCaseInsensitive(coalesce(pd.indications, ''), %{kws_debiles})) >= 2
           OR bk.passenger_id IN (SELECT _id FROM cuentas_alerta)
        LIMIT 1 BY bk._id
    )
  SQL

  # Una fila por palabra PRINCIPAL: cada servicio de estafa cuenta en una sola
  # palabra, así la suma de la columna «servicios» es el KPI «Servicios —
  # Estafa». «pasajeros» = pasajeros distintos con esa palabra principal (un
  # pasajero puede aparecer en varias palabras).
  Q_ESTAFA_PALABRAS = Q_ESTAFA_EST_CTE + <<~'SQL'
    SELECT
        palabra_principal  AS palabra,
        count()            AS servicios,
        uniqExact(user_id) AS pasajeros
    FROM est
    GROUP BY palabra
    ORDER BY servicios DESC, palabra
  SQL

  # Una fila por pasajero con estafa: servicios, primera/última fecha y las
  # palabras que dispararon sus estafas (de la más usada a la menos).
  Q_ESTAFA_PASAJEROS = Q_ESTAFA_EST_CTE + <<~'SQL'
    , por_pax AS (
        SELECT
            user_id,
            count()                         AS servicios,
            min(fecha_servicio)             AS primera,
            max(fecha_servicio)             AS ultima,
            -- Palabras de la cuenta, de la más usada a la menos usada.
            arrayMap(t -> t.1, arraySort(t -> -t.2,
                arrayMap(w -> (w, countEqual(groupArrayArray(palabras), w)),
                         arrayDistinct(groupArrayArray(palabras))))) AS palabras
        FROM est
        GROUP BY user_id
    )
    SELECT
        x.user_id,
        p.name             AS name_user,
        p.g_country        AS pais,
        p.g_adm_area_lv_2  AS city,
        x.servicios,
        toString(x.primera) AS primera,
        toString(x.ultima)  AS ultima,
        x.palabras
    FROM por_pax x
    LEFT JOIN (
        SELECT _id, name, g_country, g_adm_area_lv_2
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT user_id FROM por_pax)
        LIMIT 1 BY _id
    ) p ON p._id = x.user_id
    ORDER BY x.servicios DESC, x.ultima DESC
    LIMIT %{limit_filas}
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # RECAUDOS (Bloque E, paridad api.py 3866-3942)
  # Audita WalletAccountCounterDeliveryTransaction — el piloto recauda al
  # cliente y abona a Picap. Si la suma negativa (recaudo) + positiva (abono)
  # cuadran a 0, está OK. Diferencia → deuda en alguna dirección.
  # Clasificación:
  #   Correcto      → balance_neto = 0
  #   Pagado_demas  → balance_neto > 0 (Picap le debe al piloto)
  #   Debe_dinero   → balance_neto < 0 (piloto debe a Picap)
  #   Revisar       → balance_neto IS NULL OR (pos>0 AND neg>0 AND neto ≈ 0
  #                   AND cnt_total > 2 → mucha actividad neta cero, atípico)
  # ════════════════════════════════════════════════════════════════════════
  Q_RECAUDOS = <<~'SQL'
    WITH deduplicated AS (
        SELECT
            toTimeZone(wat.created_at, 'America/Bogota') AS fecha_tx,
            wat.booking_id AS id_booking,
            wat._id,
            wat._type AS tipo_tx,
            JSONExtractString(wat.amount, 'currency_iso') AS moneda,
            toFloat64OrNull(JSONExtractString(wat.amount, 'cents')) / 100 AS valor,
            ROW_NUMBER() OVER (PARTITION BY wat._id ORDER BY wat.created_at DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions wat
        WHERE wat._type = 'WalletAccountCounterDeliveryTransaction'
          AND wat.created_at >= toDateTime('%{desde} 00:00:00')
          AND wat.created_at <= toDateTime('%{hasta} 23:59:59')
          %{filtro_moneda}
    ),
    base AS (
        SELECT fecha_tx, id_booking, _id, tipo_tx, moneda, valor
        FROM deduplicated
        WHERE rn = 1
    ),
    bookings_en_rango AS (
        SELECT DISTINCT id_booking
        FROM base
        WHERE fecha_tx >= toDateTime('%{desde} 00:00:00')
          AND fecha_tx <= toDateTime('%{hasta} 23:59:59')
    ),
    agregado AS (
        SELECT
            b.id_booking,
            any(b.fecha_tx)                                              AS fecha_tx,
            b.tipo_tx,
            b.moneda,
            sumIf(b.valor, b.valor < 0)                                  AS suma_negativos,
            sumIf(b.valor, b.valor > 0)                                  AS suma_positivos,
            sumIf(b.valor, b.valor > 0) + sumIf(b.valor, b.valor < 0)    AS balance_neto,
            countIf(b.valor < 0)                                         AS cnt_negativos,
            countIf(b.valor > 0)                                         AS cnt_positivos,
            count()                                                      AS cnt_total
        FROM base b
        INNER JOIN bookings_en_rango br ON b.id_booking = br.id_booking
        GROUP BY b.id_booking, b.tipo_tx, b.moneda
    )
    SELECT
        id_booking,
        toString(fecha_tx) AS fecha_tx,
        tipo_tx,
        moneda,
        round(suma_negativos, 2)  AS suma_negativos,
        round(suma_positivos, 2)  AS suma_positivos,
        round(balance_neto, 2)    AS balance_neto,
        cnt_negativos,
        cnt_positivos,
        cnt_total,
        CASE
            WHEN balance_neto IS NULL OR (cnt_positivos > 0 AND cnt_negativos > 0
                 AND abs(suma_positivos + suma_negativos) < 0.01
                 AND cnt_total > 2)                          THEN 'Revisar'
            WHEN balance_neto = 0                            THEN 'Correcto'
            WHEN balance_neto > 0                            THEN 'Pagado_demas'
            WHEN balance_neto < 0                            THEN 'Debe_dinero'
            ELSE 'Revisar'
        END AS clasificacion
    FROM agregado
    ORDER BY abs(balance_neto) DESC
    LIMIT 3000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # RECAUDOS V2 — Detalle por booking (reemplaza Q_RECAUDOS para v2 del módulo)
  # Una fila por booking con: piloto, comercio, valor svc, recaudos +/-, neto,
  # clasificación (DEBE/AL DIA/PAGADO DE MAS/SIN RECAUDO) y tipo_deuda
  # (PICASH | IDA Y VUELTA según return_to_origin).
  # ════════════════════════════════════════════════════════════════════════
  Q_RECAUDOS_DETALLE = <<~'SQL'
    WITH
        bookings_periodo AS (
            SELECT *
            FROM (
                SELECT
                    b._id, b.driver_id, b.company_id,
                    b.return_to_origin, b.created_at, b.final_cost,
                    b.g_country, b.g_adm_area_lv_1,
                    ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b._sdc_batched_at DESC) AS rn
                FROM picapmongoprod.bookings b
                WHERE b.created_at >= toDateTime('%{desde} 00:00:00')
                  AND b.created_at <= toDateTime('%{hasta} 23:59:59')
                  %{filtro_pais}
            )
            WHERE rn = 1
        ),
        wat_servicio AS (
            SELECT *
            FROM (
                SELECT
                    wat._id, wat.booking_id, wat.created_at,
                    toFloat64OrNull(JSONExtractString(wat.amount, 'cents')) / 100 AS monto,
                    JSONExtractString(wat.amount, 'currency_iso') AS moneda,
                    ROW_NUMBER() OVER (PARTITION BY wat._id ORDER BY wat._sdc_batched_at DESC) AS rn
                FROM picapmongoprod.wallet_account_transactions wat
                WHERE wat._type = 'WalletAccountCounterDeliveryTransaction'
                  AND wat.booking_id IN (SELECT _id FROM bookings_periodo)
            )
            WHERE rn = 1
        ),
        recaudo_booking AS (
            SELECT
                booking_id,
                any(moneda)                       AS moneda,
                round(sum(monto), 2)              AS recaudo_neto,
                round(sumIf(monto, monto > 0), 2) AS total_positivo,
                round(sumIf(monto, monto < 0), 2) AS total_negativo,
                count()                           AS n_recaudos,
                countIf(monto > 0)                AS n_recaudos_positivos,
                countIf(monto < 0)                AS n_recaudos_negativos,
                /* Cuándo se le cobró el recaudo a la billetera. Con esto se
                   sabe desde qué momento hay que mirar el saldo del piloto
                   para decidir si lo saldó. Ver RecaudosDeudaService. */
                max(created_at)                   AS cobrado_en
            FROM wat_servicio
            GROUP BY booking_id
        ),
        passengers_dedup AS (
            SELECT _id,
                   argMax(name, _sdc_batched_at)      AS name,
                   argMax(last_name, _sdc_batched_at) AS last_name
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT driver_id FROM bookings_periodo WHERE driver_id != '')
            GROUP BY _id
        ),
        companies_dedup AS (
            SELECT _id, argMax(name, _sdc_batched_at) AS name
            FROM picapmongoprod.companies
            WHERE _id IN (SELECT company_id FROM bookings_periodo WHERE company_id != '')
            GROUP BY _id
        )
    SELECT
        bk.driver_id                                                                AS driver_id,
        bk._id                                                                       AS booking_id,
        bk.company_id                                                                AS company_id,
        trim(concat(coalesce(pd.name, ''), ' ', coalesce(pd.last_name, '')))         AS nombre_piloto,
        coalesce(co.name, '')                                                        AS comercio,
        toString(toTimeZone(bk.created_at, 'America/Bogota'))                        AS fecha_servicio,
        bk.g_country                                                                 AS pais,
        coalesce(nullIf(bk.g_adm_area_lv_1, ''), 'Sin ciudad')                       AS ciudad,
        rb.moneda                                                                    AS moneda,
        round(toFloat64OrNull(JSONExtractString(bk.final_cost, 'cents')) / 100, 2)   AS valor_servicio,
        rb.total_positivo                                                            AS total_positivo,
        rb.total_negativo                                                            AS total_negativo,
        rb.recaudo_neto                                                              AS recaudo_neto,
        rb.n_recaudos                                                                AS n_recaudos,
        rb.n_recaudos_positivos                                                      AS n_recaudos_positivos,
        rb.n_recaudos_negativos                                                      AS n_recaudos_negativos,
        toString(toTimeZone(rb.cobrado_en, 'America/Bogota'))                        AS cobrado_en,
        CASE WHEN lower(coalesce(toString(bk.return_to_origin), '')) IN ('true','1','t') THEN 'SI' ELSE 'NO' END AS ida_y_vuelta,
        multiIf(
            rb.n_recaudos = 0 OR rb.n_recaudos IS NULL, 'SIN RECAUDO',
            rb.recaudo_neto < -0.01,                    'DEBE',
            rb.recaudo_neto >  0.01,                    'PAGADO DE MAS',
                                                        'AL DIA'
        )                                                                            AS debe,
        CASE
            WHEN lower(coalesce(toString(bk.return_to_origin), '')) IN ('true','1','t') THEN 'IDA Y VUELTA'
            ELSE 'PICASH'
        END                                                                          AS tipo_deuda
    FROM recaudo_booking rb
    INNER JOIN bookings_periodo bk ON bk._id = rb.booking_id
    LEFT  JOIN passengers_dedup pd ON pd._id = bk.driver_id
    LEFT  JOIN companies_dedup  co ON co._id = bk.company_id
    ORDER BY bk.created_at DESC
    LIMIT %{limit_filas}
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # AUDITORÍA COMERCIAL (Bloque F, paridad api.py 4047-4395)
  # Auditoría de tarifas/comisiones/créditos de empresas (companies + fare_configs).
  # Solo Colombia, solo bookings status_cd=4 (finalizados). Filtra opcional por
  # company_id, tarifa_id, moneda, último servicio en rango, anti-test.
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_BASE = <<~'SQL'
    WITH bookings_filtered AS (
        SELECT
            company_id,
            created_at,
            _id AS booking_id,
            toFloat64OrNull(JSONExtractString(final_cost,'cents')) / 100 AS final_cost
        FROM picapmongoprod.bookings
        WHERE status_cd = 4
          AND g_country = 'CO'
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
    ),
    last_booking AS (
        SELECT company_id, max(created_at) AS last_created_at
        FROM bookings_filtered
        GROUP BY company_id
    ),
    fare_configs_ext AS (
        SELECT DISTINCT
            _id,
            company_parent_id  AS company_parent_id_extracted,
            service_type_id    AS service_type_id_extracted,
            geo_fence_id       AS geo_fence_id_extracted,
            toFloat64OrNull(JSONExtractString(base_fare,'cents'))         / 100 AS base_fare,
            toFloat64OrNull(JSONExtractString(minimum_fare,'cents'))       / 100 AS minimum_fare,
            toFloat64OrNull(JSONExtractString(distance_fare,'cents'))      / 100 AS distance_fare,
            toFloat64OrNull(JSONExtractString(hour_fare,'cents'))          / 100 AS hour_fare,
            toFloat64OrNull(JSONExtractString(extra_stop_fare,'cents'))    / 100 AS extra_stop_fare,
            toFloat64OrNull(JSONExtractString(package_fare,'cents'))       / 100 AS package_fare,
            toFloat64OrNull(JSONExtractString(hour_base_fare,'cents'))     / 100 AS hour_base_fare,
            toFloat64OrNull(JSONExtractString(hour_standby_fare,'cents'))  / 100 AS hour_standby_fare,
            company_commission_percentage AS utilidad_corporativa
        FROM picapmongoprod.fare_configs FINAL
        /* company_commission_percentage llegó con el modelo de utilidad por
           tarifa: en las tarifas que no se migraron viene NULL, que significa
           "campo ausente", NO "cobra 0%". Auditarlas como 0 producía ~968
           falsos "Sin utilidad por tarifa", y era además por donde se colaban
           las tarifas ya borradas en Mongo — la réplica no trae los deletes
           (no hay _sdc_deleted_at ni equivalente), así que la fila se queda
           ahí para siempre. Las que tienen la utilidad en 0 explícito siguen
           auditándose. */
        WHERE company_commission_percentage IS NOT NULL
        %{filtro_tarifa}
    ),
    company_auth_ext AS (
        SELECT company_id AS company_id_extracted,
               active     AS active_extracted
        FROM picapmongoprod.company_authorization_logs
    ),
    base AS (
        SELECT
            CASE
                WHEN a.active_extracted = 'false' THEN 'inactivo'
                ELSE 'activo'
            END AS estado,
            com._id                                                       AS id_company,
            lb.last_created_at                                            AS last_service,
            com.name                                                      AS linea_de_negocio,
            com.commercial_manager_id                                     AS commercial_manager,
            d.name                                                        AS name_manager,
            fc._id                                                        AS tarifa_id,
            JSONExtractString(tst.name,'es')                              AS type_service,
            if(JSONExtractString(ci.name,'es') IS NULL,'Colombia',
               JSONExtractString(ci.name,'es'))                           AS ciudad,
            JSONExtractString(com.max_wallet_negative,'currency_iso')     AS moneda,
            fc.base_fare, fc.minimum_fare, fc.distance_fare,
            fc.hour_fare, fc.extra_stop_fare, fc.package_fare,
            fc.hour_base_fare, fc.hour_standby_fare,
            toFloat64OrNull(com.commission_percentage)                    AS comission,
            fc.utilidad_corporativa,
            toFloat64OrNull(JSONExtractString(com.max_wallet_negative,'cents')) / 100 AS credit,
            toFloat64OrNull(JSONExtractString(com.max_declared_value,'cents'))  / 100 AS valor_declarado,
            ROW_NUMBER() OVER (PARTITION BY fc._id ORDER BY lb.last_created_at DESC) AS rn
        FROM picapmongoprod.companies com
        INNER JOIN picapmongoprod.countries co ON co._id = com.geo_fence_id
        LEFT JOIN fare_configs_ext fc ON fc.company_parent_id_extracted = com._id
        LEFT JOIN picapmongoprod.service_types tst ON tst._id = fc.service_type_id_extracted
        LEFT JOIN last_booking lb ON com._id = lb.company_id
        LEFT JOIN company_auth_ext a ON com._id = a.company_id_extracted
        LEFT JOIN picapmongoprod.cities ci ON ci._id = fc.geo_fence_id_extracted
        LEFT JOIN picapmongoprod.passengers d ON com.commercial_manager_id = d._id
        WHERE com._type = 'Company'
          /* En ClickHouse un LEFT JOIN sin match devuelve la cadena vacía, no
             NULL: `fc._id IS NOT NULL` dejaba pasar a las companies que no
             tienen ninguna tarifa. Todas caían en la misma partición del
             ROW_NUMBER (fc._id = ''), así que sobrevivía una sola fila
             fantasma, sin tarifa ni tipo de servicio, que igual alertaba. */
          AND fc._id != ''
          %{filtro_company}
          %{filtro_moneda}
          %{anti_test}
    )
    SELECT
        estado, id_company, last_service, linea_de_negocio,
        commercial_manager, name_manager, tarifa_id, type_service,
        ciudad, moneda, base_fare, minimum_fare, distance_fare,
        hour_fare, extra_stop_fare, package_fare, hour_base_fare,
        hour_standby_fare, comission, utilidad_corporativa, credit,
        valor_declarado
    FROM base
    WHERE rn = 1
      %{filtro_last_service}
    ORDER BY last_service DESC, name_manager
    LIMIT 20000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.149 — AUDITORÍA COMERCIAL · Clientes Sin Tarifas.
  #
  # El complemento exacto de Q_AUDITORIA_BASE. Esa query descarta en DOS puntos
  # a los clientes que este submódulo tiene que encontrar:
  #
  #   · `WHERE company_commission_percentage IS NOT NULL` en fare_configs_ext
  #     → deja fuera las tarifas con el porcentaje en NULL.
  #   · `AND fc._id != ''` en `base`
  #     → deja fuera las companies que no tienen NINGUNA tarifa (su comentario
  #       cuenta que antes se colaban como una "fila fantasma que igual
  #       alertaba").
  #
  # O sea que los tres estados que pidió Comercial —sin tarifa / en NULL / ok—
  # caen justo sobre esa frontera. No hay criterio nuevo que inventar: es el
  # mismo que ya está escrito y probado, mirado del otro lado.
  #
  # MEDIDO el 2026-08-27 sobre el total de companies (_type='Company', todavía
  # sin anti-test): 4.736 sin tarifa · 131 en NULL · 3.350 ok.
  #
  # ⚠️ UNA FILA POR COMPANY, no por tarifa. Es la diferencia de forma con
  # Q_AUDITORIA_BASE (que va por línea de tarifa) y es a propósito: acá la
  # unidad de trabajo del comercial es el cliente, y un cliente sin tarifas no
  # tiene ninguna línea con la cual aparecer.
  #
  # ⚠️ `last_service` es el máximo created_at DENTRO de la ventana consultada,
  # igual que en Q_AUDITORIA_BASE: vacío significa "sin servicios en la
  # ventana", NO "sin servicios nunca". La ventana por defecto (18 meses) cubre
  # de sobra el uso real, pero conviene tenerlo presente al leer la columna.
  #
  # A diferencia de Q_AUDITORIA_BASE, acá `bookings` NO va clavado a
  # g_country='CO': el país entra por filtro. Con el hardcode, un cliente
  # mexicano sin tarifas figuraba además como "sin servicios", que es un
  # segundo error encima del primero. Q_AUDITORIA_BASE se deja como está —
  # Comisiones y Créditos siguen siendo sólo Colombia.
  #
  # También va LEFT JOIN contra `countries` y no INNER: un INNER descarta en
  # silencio a las companies con `geo_fence_id` que no resuelve, y descartar
  # clientes por un dato faltante es justo lo que este módulo viene a denunciar.
  #
  # Placeholders: %{desde} %{hasta} y los que arma auditoria_sin_tarifas_filtros.
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_SIN_TARIFAS = <<~'SQL'
    WITH
    /* 1. Companies deduplicadas. Q_AUDITORIA_BASE puede leer `companies` en
          crudo porque su ROW_NUMBER por tarifa colapsa las versiones; acá la
          fila ES la company, así que el dedup tiene que ser explícito. */
    companies_dedup AS (
        SELECT
            _id                                            AS id_company,
            argMax(name,                  _sdc_batched_at) AS name,
            /* ⚠️ companies.created_at es un STRING en la réplica (viene así de
               Mongo), no un DateTime. Pasárselo a toTimeZone revienta con
               "Illegal type String of argument of function toTimezone"
               (comprobado el 2026-08-27). Se parsea UNA vez acá para que tanto
               la columna que se muestra como el filtro de rango trabajen sobre
               el mismo DateTime. Mismo patrón que Q_CASH_OUT con
               passengers.finished_enrollment_at. */
            parseDateTimeBestEffortOrNull(argMax(created_at, _sdc_batched_at)) AS created_at,
            argMax(geo_fence_id,          _sdc_batched_at) AS geo_fence_id,
            argMax(commercial_manager_id, _sdc_batched_at) AS commercial_manager_id,
            argMax(max_wallet_negative,   _sdc_batched_at) AS max_wallet_negative,
            argMax(max_declared_value,    _sdc_batched_at) AS max_declared_value,
            argMax(commission_percentage, _sdc_batched_at) AS commission_percentage,
            argMax(_type,                 _sdc_batched_at) AS _type
        FROM picapmongoprod.companies
        GROUP BY _id
    ),
    /* 2. Conteo de tarifas por company. Las tres cifras salen del MISMO
          GROUP BY para que no puedan contradecirse:
            n_tarifas      → cuántas tiene en total
            n_tarifas_ok   → cuántas con company_commission_percentage cargado
            n_tarifas_null → cuántas con el porcentaje en NULL
          Un company sin filas acá no aparece, y el LEFT JOIN de abajo le deja
          los tres conteos en 0 — que es exactamente "sin tarifa". */
    tarifas AS (
        SELECT
            company_parent_id                                  AS company_id,
            count()                                            AS n_tarifas,
            countIf(company_commission_percentage IS NOT NULL)  AS n_tarifas_ok,
            countIf(company_commission_percentage IS NULL)      AS n_tarifas_null
        FROM picapmongoprod.fare_configs FINAL
        WHERE company_parent_id != ''
        GROUP BY company_parent_id
    ),
    /* 2b. Los dos catálogos que se enganchan por _id, deduplicados.
           Q_AUDITORIA_BASE puede unirlos en crudo porque su ROW_NUMBER por
           tarifa colapsa cualquier fila de más; acá la fila ES la company, así
           que una versión vieja del documento del KAM o del país duplicaría el
           cliente en el listado y lo contaría dos veces en la estadística.
           `kams` se acota a los comerciales que realmente aparecen, para no
           agrupar la tabla de passengers entera. */
    kams AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT commercial_manager_id FROM companies_dedup WHERE commercial_manager_id != '')
        GROUP BY _id
    ),
    paises AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.countries
        GROUP BY _id
    ),
    /* 3. Actividad de la company en la ventana auditada. */
    servicios AS (
        SELECT
            company_id,
            max(created_at) AS last_service,
            count()         AS n_servicios
        FROM picapmongoprod.bookings
        WHERE status_cd = 4
          AND company_id != ''
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
          %{filtro_pais_bookings}
        GROUP BY company_id
    ),
    company_auth AS (
        SELECT company_id AS company_id, argMax(active, _sdc_batched_at) AS active
        FROM picapmongoprod.company_authorization_logs
        GROUP BY company_id
    ),
    base AS (
        SELECT
            if(a.active = 'false', 'inactivo', 'activo')                      AS estado,
            com.id_company                                                     AS id_company,
            com.name                                                           AS linea_de_negocio,
            toString(toTimeZone(com.created_at, 'America/Bogota'))             AS creado_en,
            toString(toTimeZone(sv.last_service, 'America/Bogota'))            AS last_service,
            ifNull(sv.n_servicios, 0)                                          AS n_servicios,
            com.commercial_manager_id                                          AS commercial_manager,
            ifNull(d.name, '')                                                 AS name_manager,
            ifNull(nullIf(JSONExtractString(pa.name, 'es'), ''), '')           AS pais,
            JSONExtractString(com.max_wallet_negative, 'currency_iso')         AS moneda,
            toFloat64OrNull(com.commission_percentage)                         AS comission,
            toFloat64OrNull(JSONExtractString(com.max_wallet_negative,'cents')) / 100 AS credit,
            toFloat64OrNull(JSONExtractString(com.max_declared_value, 'cents')) / 100 AS valor_declarado,
            ifNull(t.n_tarifas, 0)                                             AS n_tarifas,
            ifNull(t.n_tarifas_ok, 0)                                          AS n_tarifas_ok,
            ifNull(t.n_tarifas_null, 0)                                        AS n_tarifas_null,
            /* El estado del cliente. El orden importa: "sin tarifa" gana sobre
               "en null" porque no tener ninguna fila es un caso distinto —y
               peor— que tenerla a medio cargar. */
            multiIf(
                ifNull(t.n_tarifas, 0)    = 0, 'sin_tarifa',
                ifNull(t.n_tarifas_ok, 0) = 0, 'null',
                                               'ok'
            )                                                                  AS clase
        FROM companies_dedup com
        LEFT JOIN tarifas             t  ON t.company_id  = com.id_company
        LEFT JOIN servicios           sv ON sv.company_id = com.id_company
        LEFT JOIN company_auth        a  ON a.company_id  = com.id_company
        LEFT JOIN paises pa ON pa._id = com.geo_fence_id
        LEFT JOIN kams   d  ON d._id  = com.commercial_manager_id
        WHERE com._type = 'Company'
          %{filtro_company}
          %{filtro_busqueda}
          %{filtro_moneda}
          %{filtro_pais}
          %{filtro_creacion}
          %{anti_test}
    )
    SELECT
        estado, id_company, linea_de_negocio, creado_en, last_service,
        n_servicios, commercial_manager, name_manager, pais, moneda,
        comission, credit, valor_declarado,
        n_tarifas, n_tarifas_ok, n_tarifas_null, clase
    FROM base
    WHERE 1 = 1
      %{filtro_last_service}
      %{filtro_clase}
    ORDER BY clase, last_service DESC, linea_de_negocio
    LIMIT 20000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.150 — AUDITORÍA COMERCIAL · Comerciales (KAM) y sus clientes.
  #
  # UNA FILA POR CLIENTE, con su comercial al lado. El submódulo agrupa por KAM
  # para la estadística y filtra por KAM para el listado, así que las dos vistas
  # salen de la MISMA consulta y no pueden contradecirse: si la tarjeta dice que
  # un comercial tiene 40 clientes, al abrirlo salen esos 40.
  #
  # ── Cómo se cuentan los servicios ──────────────────────────────────────
  # No por número de status_cd sino por EVIDENCIA, y hay razón. MEDIDO sobre
  # Cruz Verde (624dd6cdac8991004cafc881), últimos 6 meses:
  #
  #   status 4   51.545 svc · piloto 100% · cancelador  1% · costo>0 99%
  #   status 100 34.530 svc · piloto 100% · cancelador  4% · costo>0  0%
  #   status 101    435 svc · piloto   0% · cancelador  2% · costo>0  0%
  #   status 102 13.011 svc · piloto  43% · cancelador  1% · costo>0  0%
  #   status 104    739 svc · piloto  83% · cancelador 100% · costo>0  0%
  #
  # O sea que conviven DOS familias de códigos (0-7 y 100+) y sólo dos son
  # inequívocas: el 4 es finalizado (es el criterio que ya usa el resto del
  # portal) y el 104 es cancelado. Del 100 y el 102 no se puede afirmar nada
  # mirando el número.
  #
  # Por eso:
  #   · Finalizado → status_cd IN (4, 107, 108). Es el criterio ya escrito en
  #     Q_SERVICIOS_POR_ROL ("el mismo con el que el Reporte OPS CV rotula
  #     Finalizado"), y no se reinventa acá.
  #   · Cancelado  → tiene cancelador o motivo de cancelación. Un servicio que
  #     alguien canceló deja rastro de QUIÉN lo canceló; eso no depende de qué
  #     códigos agregue el backend mañana.
  #   · Expirado   → ni finalizado, ni cancelado, ni piloto asignado. Nadie lo
  #     tomó y nadie lo canceló: se venció solo.
  # El resto (con piloto pero sin cerrar) queda en `svc_en_curso`, que se muestra
  # aparte en vez de repartirlo a dedo entre las otras tres.
  #
  # ⚠️ `companies.created_at` es un String en la réplica — ver
  # Q_AUDITORIA_SIN_TARIFAS. Se parsea una sola vez en el dedup.
  #
  # Placeholders: %{desde} %{hasta} + los de auditoria_comerciales_filtros.
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_COMERCIALES = <<~'SQL'
    WITH
    companies_dedup AS (
        SELECT
            _id                                            AS id_company,
            argMax(name,                  _sdc_batched_at) AS name,
            argMax(business_name,         _sdc_batched_at) AS business_name,
            argMax(tax_id,                _sdc_batched_at) AS tax_id,
            argMax(fiscal_number,         _sdc_batched_at) AS fiscal_number,
            parseDateTimeBestEffortOrNull(argMax(created_at, _sdc_batched_at)) AS created_at,
            argMax(geo_fence_id,          _sdc_batched_at) AS geo_fence_id,
            argMax(commercial_manager_id, _sdc_batched_at) AS commercial_manager_id,
            argMax(max_wallet_negative,   _sdc_batched_at) AS max_wallet_negative,
            argMax(max_declared_value,    _sdc_batched_at) AS max_declared_value,
            argMax(allows_cash_payment,   _sdc_batched_at) AS allows_cash_payment,
            argMax(just_cash_allowed,     _sdc_batched_at) AS just_cash_allowed,
            argMax(is_destroyed,          _sdc_batched_at) AS is_destroyed,
            argMax(maintenance_mode,      _sdc_batched_at) AS maintenance_mode,
            argMax(_type,                 _sdc_batched_at) AS _type
        FROM picapmongoprod.companies
        GROUP BY _id
    ),
    kams AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT commercial_manager_id FROM companies_dedup WHERE commercial_manager_id != '')
        GROUP BY _id
    ),
    paises AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.countries GROUP BY _id
    ),
    tarifas AS (
        SELECT company_parent_id                                  AS company_id,
               count()                                            AS n_tarifas,
               countIf(company_commission_percentage IS NOT NULL)  AS n_tarifas_ok,
               -- ⚠️ `company_commission_percentage` YA es numérica (Nullable
               -- Float64), no un String como los montos que vienen en JSON.
               -- Envolverla en toFloat64OrNull revienta con "Conversion
               -- functions with postfix 'OrZero' or 'OrNull' should take String
               -- argument". Q_AUDITORIA_BASE también la usa cruda.
               round(avgIf(company_commission_percentage,
                           company_commission_percentage IS NOT NULL), 2) AS utilidad_media
        FROM picapmongoprod.fare_configs FINAL
        WHERE company_parent_id != ''
        GROUP BY company_parent_id
    ),
    servicios AS (
        SELECT
            company_id,
            max(created_at)                                  AS last_service,
            count()                                          AS svc_total,
            countIf(status_cd IN (4, 107, 108))              AS svc_finalizados,
            countIf(status_cd NOT IN (4, 107, 108)
                    AND (ifNull(toString(canceled_by_id), '') != ''
                      OR ifNull(toString(cancelation_reason_cd), '') NOT IN ('', '0')))
                                                             AS svc_cancelados,
            countIf(status_cd NOT IN (4, 107, 108)
                    AND ifNull(toString(canceled_by_id), '') = ''
                    AND ifNull(toString(cancelation_reason_cd), '') IN ('', '0')
                    AND ifNull(driver_id, '') = '')          AS svc_expirados
        FROM picapmongoprod.bookings
        WHERE company_id != ''
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
          %{filtro_pais_bookings}
        GROUP BY company_id
    ),
    company_auth AS (
        SELECT company_id, argMax(active, _sdc_batched_at) AS active
        FROM picapmongoprod.company_authorization_logs GROUP BY company_id
    )
    SELECT
        com.id_company                                                    AS id_company,
        com.name                                                          AS cliente,
        ifNull(com.business_name, '')                                     AS razon_social,
        -- El NIT vive en `tax_id`. MEDIDO sobre Cruz Verde: tax_id
        -- '800149695-1' y fiscal_number VACÍO. Se deja el coalesce por si en
        -- otros países la carga fue al revés.
        ifNull(nullIf(com.tax_id, ''), ifNull(com.fiscal_number, ''))     AS nit,
        ifNull(com.commercial_manager_id, '')                             AS kam_id,
        -- ⚠️ El alias del KAM DEBE ser `d`: AUDITORIA_ANTI_TEST_EXPR mira
        -- `d.name` y se inyecta tal cual en el WHERE de abajo. Con cualquier
        -- otra letra la query muere con UNKNOWN_IDENTIFIER.
        if(ifNull(d.name, '') = '', 'Sin comercial', d.name)              AS kam,
        ifNull(nullIf(JSONExtractString(pa.name, 'es'), ''), 'Sin país')  AS pais,
        JSONExtractString(com.max_wallet_negative, 'currency_iso')        AS moneda,
        toString(toTimeZone(com.created_at, 'America/Bogota'))            AS creado_en,
        toString(toTimeZone(sv.last_service, 'America/Bogota'))           AS last_service,
        toFloat64OrNull(JSONExtractString(com.max_wallet_negative,'cents')) / 100 AS credito,
        toFloat64OrNull(JSONExtractString(com.max_declared_value,'cents')) / 100  AS valor_declarado,
        -- "Maneja efectivo/recargas" cuando NO tiene cupo de crédito. Las dos
        -- banderas de efectivo vienen vacías en la réplica (medido), así que la
        -- señal utilizable es el crédito: sin cupo, el cliente sólo puede operar
        -- pagando de contado o recargando la billetera.
        if(toFloat64OrZero(JSONExtractString(com.max_wallet_negative,'cents')) > 0,
           'Crédito', 'Efectivo / Recargas')                              AS forma_pago,
        multiIf(lower(ifNull(toString(com.is_destroyed),''))    IN ('true','1'), 'eliminada',
                lower(ifNull(toString(com.maintenance_mode),'')) IN ('true','1'), 'mantenimiento',
                a.active = 'false',                                        'suspendida',
                                                                           'activa')      AS estado,
        ifNull(t.n_tarifas, 0)                                            AS n_tarifas,
        ifNull(t.n_tarifas_ok, 0)                                         AS n_tarifas_ok,
        ifNull(t.utilidad_media, 0)                                       AS utilidad_media,
        ifNull(sv.svc_total, 0)                                           AS svc_total,
        ifNull(sv.svc_finalizados, 0)                                     AS svc_finalizados,
        ifNull(sv.svc_cancelados, 0)                                      AS svc_cancelados,
        ifNull(sv.svc_expirados, 0)                                       AS svc_expirados
    FROM companies_dedup com
    LEFT JOIN kams        d  ON d._id        = com.commercial_manager_id
    LEFT JOIN paises      pa ON pa._id       = com.geo_fence_id
    LEFT JOIN tarifas     t  ON t.company_id = com.id_company
    LEFT JOIN servicios   sv ON sv.company_id = com.id_company
    LEFT JOIN company_auth a ON a.company_id  = com.id_company
    WHERE com._type = 'Company'
      %{filtro_kam}
      %{filtro_pais}
      %{filtro_cliente}
      %{filtro_busqueda}
      %{anti_test}
    ORDER BY kam, svc_finalizados DESC, cliente
    LIMIT 20000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.150 — Tarifas de UN cliente, con el desglose que muestra la app.
  #
  # Las seis casillas de la tarjeta de "Gestión de Tarifas" (Base · Por Km · Por
  # Minuto · Mínimo · Por Paquete · Por Parada) salen de seis columnas distintas
  # de fare_configs, todas en centavos dentro de un JSON.
  #
  # ⚠️ Dos cosas de esa tarjeta NO se pueden replicar, y no es un olvido:
  #   · El chip "Activa": `fare_configs.is_enabled` viene COMPLETAMENTE VACÍA en
  #     la réplica (medido el 2026-08-27 sobre las 25 tarifas de Cruz Verde:
  #     groupUniqArray devolvió el arreglo vacío).
  #   · La vigencia ("13 Ene 2035 · Vigente 3061 días"): no hay ninguna columna
  #     de vencimiento en la tabla. Lo más cercano es `updated_at`.
  # Se devuelven igual `created_at` y `updated_at` para que la ficha muestre al
  # menos desde cuándo existe y cuándo se tocó por última vez.
  #
  # Placeholder: %{company_id} (ya validado como hex de 24 en el controller).
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_CLIENTE_TARIFAS = <<~'SQL'
    SELECT
        fc._id                                                            AS tarifa_id,
        ifNull(nullIf(JSONExtractString(st.name,'es'), ''), 'Sin tipo')    AS tipo_servicio,
        ifNull(nullIf(JSONExtractString(ci.name,'es'), ''), 'Sin ciudad')  AS ciudad,
        ifNull(fc.geo_fence_type, '')                                      AS geo_tipo,
        toFloat64OrZero(JSONExtractString(fc.base_fare,'cents'))        / 100 AS base,
        toFloat64OrZero(JSONExtractString(fc.distance_fare,'cents'))    / 100 AS por_km,
        toFloat64OrZero(JSONExtractString(fc.minute_fare,'cents'))      / 100 AS por_minuto,
        toFloat64OrZero(JSONExtractString(fc.minimum_fare,'cents'))     / 100 AS minimo,
        toFloat64OrZero(JSONExtractString(fc.package_fare,'cents'))     / 100 AS por_paquete,
        toFloat64OrZero(JSONExtractString(fc.extra_stop_fare,'cents'))  / 100 AS por_parada,
        toFloat64OrZero(JSONExtractString(fc.hour_fare,'cents'))        / 100 AS por_hora,
        toFloat64OrZero(JSONExtractString(fc.hour_base_fare,'cents'))   / 100 AS hora_base,
        toFloat64OrZero(JSONExtractString(fc.hour_standby_fare,'cents'))/ 100 AS hora_espera,
        toFloat64OrZero(JSONExtractString(fc.rain_fare,'cents'))        / 100 AS lluvia,
        fc.company_commission_percentage                                   AS utilidad,
        ifNull(JSONExtractString(fc.base_fare,'currency_iso'), '')          AS moneda,
        toString(fc.created_at)                                            AS creada_en,
        toString(fc.updated_at)                                            AS actualizada_en
    FROM picapmongoprod.fare_configs fc FINAL
    LEFT JOIN picapmongoprod.service_types st FINAL ON st._id = fc.service_type_id
    LEFT JOIN picapmongoprod.cities        ci FINAL ON ci._id = fc.geo_fence_id
    WHERE fc.company_parent_id = '%{company_id}'
    ORDER BY ciudad, tipo_servicio
    LIMIT 500
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.150 — El entorno de UN cliente: sus SEDES y sus ADMINISTRADORES.
  #
  # Van en una sola consulta con una columna `tipo` que las separa, para que la
  # ficha se arme con un viaje y no con dos.
  #
  # · SEDES = `company_areas` colgadas del company_id. NO son companies hijas:
  #   medido sobre Cruz Verde, 0 por parent_company_id y 0 por super_company_id,
  #   pero 868 en company_areas.
  #   ⚠️ `company_areas.active` y `.nit` vienen VACÍAS en la réplica, así que la
  #   sede se muestra con nombre, dirección y ciudad, sin estado ni NIT.
  #
  # · ADMINISTRADORES = los `passengers` con ese company_id. MEDIDO: 269 para
  #   Cruz Verde, que es exactamente lo que muestra la pantalla del cliente.
  #   ⚠️ `is_admin` y `is_dedicated_driver` vienen en 0 para los 269, así que las
  #   casillas "Administrador" y "Dedicados?" de esa pantalla NO se pueden
  #   reproducir: ese dato no llegó a la réplica. Sí llegan nombre y email (los
  #   269 tienen email), que es con lo que se identifica a la persona.
  #
  # Placeholder: %{company_id}
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_CLIENTE_ENTORNO = <<~'SQL'
    SELECT 'sede' AS tipo,
           _id                                   AS id,
           ifNull(nullIf(name, ''), '(sin nombre)') AS nombre,
           ifNull(address, '')                   AS detalle,
           ifNull(g_adm_area_lv_1, '')           AS ciudad,
           ifNull(g_country, '')                 AS pais,
           ''                                    AS extra
    FROM (
        SELECT _id,
               argMax(name,            _sdc_batched_at) AS name,
               argMax(address,         _sdc_batched_at) AS address,
               argMax(g_adm_area_lv_1, _sdc_batched_at) AS g_adm_area_lv_1,
               argMax(g_country,       _sdc_batched_at) AS g_country,
               argMax(company_id,      _sdc_batched_at) AS company_id
        FROM picapmongoprod.company_areas
        GROUP BY _id
    ) WHERE company_id = '%{company_id}'

    UNION ALL

    -- ⚠️ El email del administrador tampoco sale de `passengers`: ahí viene
    -- anonimizado como 'Passenger@picap.co'. Se toma de `passengers_w_data`,
    -- igual que en el listado de pilotos y que en Consulta de Datos.
    -- `passengers` sigue mandando sobre QUIÉNES son los administradores (es lo
    -- que da los 269 de Cruz Verde, verificado contra la pantalla de la app) y
    -- pwd sólo aporta el dato de contacto.
    SELECT 'admin' AS tipo,
           a._id                                  AS id,
           ifNull(nullIf(trim(concat(ifNull(a.name,''), ' ', ifNull(a.last_name,''))), ''), '(sin nombre)') AS nombre,
           ifNull(nullIf(w.txt_email, ''), '')    AS detalle,
           ifNull(a.city_name, '')                AS ciudad,
           ifNull(a.g_country, '')                AS pais,
           -- Activo dentro de la company. Es la única de las tres banderas de
           -- esa pantalla que sí llegó con datos.
           if(lower(ifNull(toString(a.activo), '')) IN ('true','1'), 'activo', '') AS extra
    FROM (
        SELECT _id,
               argMax(name,      _sdc_batched_at) AS name,
               argMax(last_name, _sdc_batched_at) AS last_name,
               argMax(city_name, _sdc_batched_at) AS city_name,
               argMax(g_country, _sdc_batched_at) AS g_country,
               argMax(active_passenger_in_company, _sdc_batched_at) AS activo,
               argMax(company_id, _sdc_batched_at) AS company_id
        FROM picapmongoprod.passengers
        GROUP BY _id
    ) a
    LEFT JOIN (
        -- Deduplicada por _id: passengers_w_data trae 12.523.237 filas para
        -- 12.510.083 _id únicos, y sin esto un administrador con dos versiones
        -- saldría dos veces en la lista.
        SELECT _id, argMax(txt_email, _sdc_batched_at) AS txt_email
        FROM picapmongoprod.passengers_w_data
        WHERE company_id = '%{company_id}'
        GROUP BY _id
    ) w ON w._id = a._id
    WHERE a.company_id = '%{company_id}'
    LIMIT 2000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.151 — Pilotos que le prestaron servicio a UN cliente, en la ventana.
  #
  # ⚠️ "Los pilotos que tiene el cliente" NO se puede leer de
  # `companies.specific_driver_ids`. MEDIDO el 2026-08-27: el de Cruz Verde
  # viene en `[]`, y sólo 1.375 de las 8.217 companies lo tienen cargado. Para
  # el 83% restante ese campo no dice nada.
  #
  # La definición utilizable —y la que además respeta el filtro de fechas del
  # submódulo— es "los pilotos que le prestaron servicio en la ventana".
  # Cruz Verde: 53.083 en 18 meses, 5.948 en 3 meses, 2.492 en 1 mes. Por eso el
  # listado se ordena por cantidad de servicios y se recorta: quien abre esto
  # quiere ver a los que de verdad mueven la operación del cliente, no scrollear
  # cincuenta mil filas. `total_pilotos` viaja en cada fila para que la interfaz
  # pueda decir "mostrando 300 de 53.083" en vez de mentir con el largo del
  # listado.
  #
  # Placeholders: %{company_id} %{desde} %{hasta} %{limite}
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_CLIENTE_PILOTOS = <<~'SQL'
    WITH svc AS (
        SELECT driver_id,
               uniqExact(_id)  AS servicios,
               max(created_at) AS ultimo
        FROM picapmongoprod.bookings
        WHERE company_id = '%{company_id}'
          AND ifNull(driver_id, '') != ''
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
        GROUP BY driver_id
    ),
    pil AS (
        SELECT _id,
               argMax(name,      _sdc_batched_at) AS name,
               argMax(last_name, _sdc_batched_at) AS last_name,
               argMax(expelled,  _sdc_batched_at) AS expelled,
               argMax(suspended, _sdc_batched_at) AS suspended
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT driver_id FROM svc)
        GROUP BY _id
    ),
    /* ⚠️ El correo y el celular NO salen de `passengers`: ahí vienen
       ANONIMIZADOS. Medido el 2026-08-27 sobre los pilotos de FUXION, todos
       traían phone '9999999999' y email 'Passenger@picap.co' — no vacíos, que
       es peor, porque se leen como un dato real.
       Los verdaderos viven en `passengers_w_data`, que es de donde los saca el
       módulo Consulta de Datos (pwd.txt_email / pwd.txt_phone). Comprobado
       contra el piloto <id_de_un_piloto>: <correo> /
       <celular>.
       ⚠️ Y hay que DEDUPLICARLA: 12.523.237 filas para 12.510.083 _id únicos.
       Sin el GROUP BY, un piloto con dos versiones aparecería dos veces en el
       listado y contaría doble. Se acota con el IN para no agrupar 12,5M de
       filas. */
    pwd AS (
        SELECT _id,
               argMax(txt_phone, _sdc_batched_at) AS txt_phone,
               argMax(txt_email, _sdc_batched_at) AS txt_email
        FROM picapmongoprod.passengers_w_data
        WHERE _id IN (SELECT driver_id FROM svc)
        GROUP BY _id
    )
    SELECT
        s.driver_id                                                            AS piloto_id,
        ifNull(nullIf(trim(concat(ifNull(p.name,''), ' ', ifNull(p.last_name,''))), ''), '(sin nombre)') AS nombre,
        ifNull(w.txt_phone, '')                                                AS celular,
        ifNull(w.txt_email, '')                                                AS correo,
        if(lower(ifNull(toString(p.expelled),''))  IN ('true','1'), 1, 0)      AS expulsado,
        if(lower(ifNull(toString(p.suspended),'')) IN ('true','1'), 1, 0)      AS suspendido,
        s.servicios                                                            AS servicios,
        toString(toTimeZone(s.ultimo, 'America/Bogota'))                       AS ultimo_servicio,
        (SELECT count() FROM svc)                                              AS total_pilotos
    FROM svc s
    LEFT JOIN pil p ON p._id = s.driver_id
    LEFT JOIN pwd w ON w._id = s.driver_id
    ORDER BY s.servicios DESC, nombre
    LIMIT %{limite}
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.152 — AUDITORÍA COMERCIAL · Tarifas (auditoría de la tarifa mínima).
  #
  # UNA FILA POR (TARIFA × MODALIDAD). Una misma `fare_config` puede tener
  # cargadas las tres modalidades a la vez —en Trump son tres tarjetas del
  # mismo formulario: "Tarifa por distancia", "Tarifa por hora" y "Tarifa por
  # paquete"— y cada una tiene su propio piso. Con una fila por tarifa habría
  # que elegir cuál de los tres hallazgos mostrar; con una fila por modalidad
  # cada hallazgo es su propia línea de trabajo. El `arrayJoin` de abajo es lo
  # que hace ese desdoblamiento, y el `> 0` descarta las modalidades que esa
  # tarifa no usa (una tarifa de Mensajería normalmente sólo trae distancia).
  #
  # ── Qué columna es cada casilla de Trump ────────────────────────────────
  #   Tarifa por distancia · "Cobro mínimo" ...... minimum_fare     → distancia
  #   Tarifa por distancia · "Cobro base" ........ base_fare        (respaldo)
  #   Tarifa por hora      · "Cobro hora adic."... hour_fare        → horas
  #   Tarifa por hora      · "Cobro por 4 horas".. hour_base_fare   (respaldo)
  #   Tarifa por paquete   · "Cobro por paquete".. package_fare     → paquete
  #
  # ⚠️ LA MODALIDAD `distancia` SE AUDITA SOBRE EL "COBRO MÍNIMO", no sobre el
  # "Cobro base". Son dos casillas distintas del mismo formulario y la que hace
  # de piso es la primera: el "Cobro base" es apenas el componente fijo al que
  # después se le suman los kilómetros, mientras que el "Cobro mínimo" es lo
  # que el cliente paga sí o sí. Auditar la base marcaba como "tarifa baja" a
  # clientes que en realidad tienen un piso alto — el caso que lo destapó fue
  # Anyeluz en Cali (Carga Carry): base 14.750 pero mínimo 42.200, y salía
  # denunciado por los 14.750.
  #
  # Cuando `minimum_fare` viene en 0 el mínimo NO está configurado, y entonces
  # el único piso que existe es la base: por eso el respaldo. Sin él se caerían
  # del universo las tarifas que sólo tienen base cargada (MEDIDO: 6.557
  # tarifas con mínimo > 0 y 6.370 con base > 0, y no son el mismo conjunto).
  # Las dos casillas viajan crudas en `v_minimo` y `v_base` para que la
  # pantalla pueda mostrar de cuál salió el número.
  #
  # ⚠️ La modalidad `horas` se audita sobre la tarifa POR HORA, no sobre el
  # bloque. Cuando `hour_fare` viene en 0 pero el bloque sí está cargado, la
  # hora se deduce dividiendo el bloque entre las horas negociadas
  # (`hour_quantity_threshold`, 4 si no viene). MEDIDO el 2026-08-31 sobre las
  # 1.309 tarifas que tienen las dos casillas: el cociente bloque/hora da
  # 3.98-4.00 en 1.205 de ellas, o sea que el bloque ES cuatro horas y la
  # división deja las dos vías en la misma unidad. Es lo que pidió Comercial:
  # "si ya son 8, se divide en la mitad para seguir auditando las mismas 4
  # horas mínimas".
  #
  # ⚠️ `company_commission_percentage IS NOT NULL`, igual que
  # Q_AUDITORIA_BASE y por el mismo motivo: la réplica NO trae los deletes de
  # Mongo (no hay `_sdc_deleted_at` ni equivalente), así que una tarifa borrada
  # se queda en la tabla para siempre. Ese campo es por donde se las reconoce.
  # Las tarifas con la utilidad en NULL no se pierden: son justo las que ya
  # denuncia el submódulo "Clientes Sin Tarifas" con la clase `null`, y
  # auditarlas también acá sería contar el mismo hallazgo dos veces.
  #
  # ⚠️ `is_enabled` viene COMPLETAMENTE VACÍA en la réplica (ya está medido en
  # el comentario de Q_AUDITORIA_CLIENTE_TARIFAS), así que NO se puede excluir
  # una tarifa apagada. Una tarifa vieja y desactivada va a figurar igual.
  #
  # ── Lo que esta query NO decide ─────────────────────────────────────────
  # La query devuelve el valor CONFIGURADO y los datos con los que se elige la
  # referencia (ciudad, tipo de servicio, tipo de geocerca); el valor ESPERADO
  # y la clasificación se resuelven en Ruby
  # (AuditoriaController::TARIFAS_REFERENCIA). La tabla de referencia es un
  # acuerdo comercial que cambia con cada revisión de precios: vive donde se
  # pueda leer y editar sin tocar SQL.
  #
  # ── Lo que muestran los datos ──────────────────────────────────────────
  # MEDIDO contra producción el 2026-08-31 (COP, anti-test activo), YA sobre el
  # Cobro mínimo: 6.785 líneas, cero duplicados por (tarifa, modalidad).
  # 2.180 con hallazgo, 4.560 ok, 45 sin referencia, brecha acumulada
  # $12.411.599. Los motivos suman exacto: 1.250 ciudad+VH · 930 VH · 0 ciudad.
  #
  # Los dos rangos de fecha, MEDIDOS con la ventana por defecto
  # (2025-03-01 → 2026-08-31): el LEFT JOIN contra `bookings` NO duplica filas
  # —6.785 antes y después, y 6.785 únicas por (tarifa, modalidad)— que era el
  # riesgo de sumarle un join a una query que ya se desdobla por modalidad.
  #   3.406 líneas de clientes con servicios en la ventana · 3.379 sin
  #   0 filas con last_service cargado y n_servicios en 0 (y 0 al revés)
  #   0 filas con el último servicio fuera de la ventana pedida
  #   el botón "30 d" deja 2.144 líneas y el "3 m", 2.388
  #
  # Efecto de haber pasado de la base al mínimo:
  #   5.525 líneas de distancia salen del Cobro mínimo y 38 de la base
  #     (el respaldo es chico pero real: sin él esas 38 desaparecerían)
  #     910 tarifas tienen el mínimo distinto de la base
  #     175 falsos positivos que la base marcaba y el mínimo no
  #      33 hallazgos nuevos que la base tapaba
  #
  # Dos medianas validan que el mapeo de columnas es el correcto, y sobreviven
  # al cambio de campo:
  #   · distancia · moto · Bogotá-Nacional (3.776 tarifas): la MEDIANA es
  #     6.350, que es exactamente 6.650 − 300, o sea el umbral. La masa del
  #     padrón está clavada en el piso del tarifario. Sólo 12,1% por debajo.
  #   · horas · moto (663 tarifas): la mediana es 16.400, el valor exacto de
  #     la referencia.
  # Si se estuviera leyendo otra casilla, esas dos medianas no caerían sobre
  # los números del tarifario.
  #
  # Y uno que NO es un error del módulo sino el hallazgo que viene a mostrar:
  # en las nueve ciudades con tarifa propia el recargo no se aplicó.
  #   distancia · moto · ciudades   mediana 6.200 vs 7.300 → 77,1% baja
  #   horas · carry · ciudades      mediana 33.150 (¡el valor de Bogotá!)
  #                                 vs 38.000     → 92,3% baja
  #
  # ⚠️ El Carry en distancia tiene mediana 278.000 y p10 40.500, MUY por encima
  # de los 70.000 de referencia: la tabla no lo está midiendo mal. Sus alertas
  # (295 de 742) son casos reales que quedaron abajo, y aparecen primeras en
  # cualquier orden por brecha absoluta simplemente porque la de un Carry es
  # cien veces la de una moto.
  #
  # Placeholders: los que arma auditoria_tarifas_filtros.
  # ════════════════════════════════════════════════════════════════════════
  Q_AUDITORIA_TARIFAS = <<~'SQL'
    WITH
    /* Catálogos deduplicados. Igual que en Q_AUDITORIA_SIN_TARIFAS: acá la
       fila ES la tarifa, así que una versión vieja del documento del tipo de
       servicio o de la ciudad la duplicaría en el listado. */
    tipos AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.service_types
        GROUP BY _id
    ),
    ciudades AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.cities
        GROUP BY _id
    ),
    companias AS (
        SELECT _id                                            AS id_company,
               argMax(name,                  _sdc_batched_at) AS name,
               argMax(commercial_manager_id, _sdc_batched_at) AS commercial_manager_id,
               argMax(_type,                 _sdc_batched_at) AS _type
        FROM picapmongoprod.companies
        GROUP BY _id
    ),
    kams AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT commercial_manager_id FROM companias WHERE commercial_manager_id != '')
        GROUP BY _id
    ),
    /* Actividad del cliente en la ventana auditada. Igual que en Comisiones,
       la actividad es del CLIENTE y no de la línea de tarifa: `bookings` no
       guarda con qué fare_config se cobró el servicio, así que el último
       servicio de una company vale para todas sus tarifas.

       A diferencia de Q_AUDITORIA_BASE, `bookings` NO va clavado a
       g_country='CO' — este submódulo puede auditar otra moneda, y con el
       hardcode un cliente mexicano figuraría además como "sin servicios".
       Mismo criterio que Q_AUDITORIA_SIN_TARIFAS. */
    servicios AS (
        SELECT
            company_id,
            max(created_at) AS last_service,
            count()         AS n_servicios
        FROM picapmongoprod.bookings
        WHERE status_cd = 4
          AND company_id != ''
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
        GROUP BY company_id
    ),
    fc AS (
        SELECT
            _id                                                                 AS tarifa_id,
            ifNull(company_parent_id, '')                                       AS id_company,
            ifNull(service_type_id, '')                                         AS service_type_id,
            ifNull(geo_fence_id, '')                                            AS geo_fence_id,
            ifNull(geo_fence_type, '')                                          AS geo_tipo,
            company_commission_percentage                                       AS utilidad,
            toFloat64OrZero(JSONExtractString(base_fare,'cents'))        / 100   AS v_base,
            toFloat64OrZero(JSONExtractString(minimum_fare,'cents'))     / 100   AS v_minimo,
            toFloat64OrZero(JSONExtractString(distance_fare,'cents'))    / 100   AS v_km,
            toFloat64OrZero(JSONExtractString(extra_stop_fare,'cents'))  / 100   AS v_parada,
            toFloat64OrZero(JSONExtractString(hour_fare,'cents'))        / 100   AS v_hora_cargada,
            toFloat64OrZero(JSONExtractString(hour_base_fare,'cents'))   / 100   AS v_hora_bloque,
            toFloat64OrZero(JSONExtractString(package_fare,'cents'))     / 100   AS v_paquete,
            /* Horas que cubre el bloque. 4 es el default del formulario de
               Trump ("Cobro por 4 horas") y el que confirma la medición. */
            if(ifNull(hour_quantity_threshold, 0) > 0, toFloat64(hour_quantity_threshold), 4.0) AS horas_bloque,
            /* La moneda no está en una columna suya: viaja dentro de cada JSON
               de cobro. Se toma la primera que aparezca — una tarifa de sólo
               paquetería no tiene base_fare del cual leerla. */
            coalesce(
                nullIf(JSONExtractString(base_fare,    'currency_iso'), ''),
                nullIf(JSONExtractString(hour_fare,    'currency_iso'), ''),
                nullIf(JSONExtractString(package_fare, 'currency_iso'), ''),
                nullIf(JSONExtractString(minimum_fare, 'currency_iso'), ''),
                ''
            )                                                                   AS moneda,
            toString(created_at)                                                AS creada_en,
            toString(updated_at)                                                AS actualizada_en
        FROM picapmongoprod.fare_configs FINAL
        WHERE company_commission_percentage IS NOT NULL
    ),
    base AS (
        SELECT
            fc.tarifa_id                                                        AS tarifa_id,
            fc.id_company                                                       AS id_company,
            ifNull(com.name, '')                                                AS cliente,
            ifNull(com.commercial_manager_id, '')                               AS commercial_manager,
            ifNull(d.name, '')                                                  AS name_manager,
            ifNull(nullIf(JSONExtractString(ti.name, 'es'), ''), '')            AS tipo_servicio,
            ifNull(nullIf(JSONExtractString(ci.name, 'es'), ''), '')            AS ciudad,
            fc.geo_tipo                                                         AS geo_tipo,
            fc.moneda                                                           AS moneda,
            fc.utilidad                                                         AS utilidad,
            fc.v_base, fc.v_minimo, fc.v_km, fc.v_parada,
            fc.v_hora_cargada, fc.v_hora_bloque, fc.horas_bloque, fc.v_paquete,
            /* El piso REAL de la tarifa por distancia es el "Cobro mínimo", no
               el "Cobro base" — ver el ⚠️ de arriba. Cuando el mínimo viene en
               0 no está configurado, y entonces el único piso que hay es la
               base. */
            if(fc.v_minimo > 0, fc.v_minimo, fc.v_base)                         AS v_distancia,
            /* Tarifa por hora efectiva: la cargada manda; si no está, se deduce
               del bloque. Ver el ⚠️ de arriba. */
            if(fc.v_hora_cargada > 0,
               fc.v_hora_cargada,
               if(fc.v_hora_bloque > 0 AND fc.horas_bloque > 0, fc.v_hora_bloque / fc.horas_bloque, 0)) AS v_hora,
            ifNull(sv.n_servicios, 0)                                           AS n_servicios,
            /* Vacío = el cliente no pidió servicios DENTRO de la ventana, que
               no es lo mismo que "nunca". Se compara contra n_servicios y no
               contra el DateTime porque un LEFT JOIN sin match no devuelve
               NULL en ClickHouse sino el default del tipo — o sea 1970. */
            if(ifNull(sv.n_servicios, 0) > 0,
               toString(toTimeZone(sv.last_service, 'America/Bogota')), '')      AS last_service,
            fc.creada_en, fc.actualizada_en
        FROM fc
        LEFT JOIN companias com ON com.id_company = fc.id_company
        LEFT JOIN servicios sv  ON sv.company_id  = fc.id_company
        LEFT JOIN kams      d   ON d._id  = com.commercial_manager_id
        LEFT JOIN tipos     ti  ON ti._id = fc.service_type_id
        LEFT JOIN ciudades  ci  ON ci._id = fc.geo_fence_id
        WHERE fc.id_company != ''
          %{filtro_moneda}
          %{filtro_company}
          %{filtro_busqueda}
          %{filtro_ciudad}
          %{filtro_tipo_servicio}
          %{anti_test}
    ),
    /* El desdoblamiento por modalidad. Se hace acá, sobre `base` ya filtrada,
       para no triplicar filas antes de tiempo. */
    expandida AS (
        SELECT *,
               arrayJoin([('distancia', v_distancia),
                          ('horas',     v_hora),
                          ('paquete',   v_paquete)]) AS m
        FROM base
    )
    SELECT
        tarifa_id, id_company, cliente, commercial_manager, name_manager,
        tipo_servicio, ciudad, geo_tipo, moneda, utilidad,
        tupleElement(m, 1)                                  AS modalidad,
        tupleElement(m, 2)                                  AS valor,
        v_distancia, v_base, v_minimo, v_km, v_parada,
        v_hora, v_hora_cargada, v_hora_bloque, horas_bloque, v_paquete,
        n_servicios,
        substring(last_service, 1, 16)                      AS last_service,
        substring(creada_en, 1, 16)                         AS creada_en,
        substring(actualizada_en, 1, 16)                    AS actualizada_en
    FROM expandida
    WHERE tupleElement(m, 2) > 0
      %{filtro_last_service}
    ORDER BY cliente, tarifa_id, modalidad
    LIMIT 40000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # PIBOX B2B — Alertas de fraude (Bloque F, paridad api.py 6770-7351)
  # Detecta servicios B2B con:
  #   - Tiempo < 5 min (no recogió/no entregó)
  #   - Mismo punto GPS sin retorno a origen ni reserva (fraude claro)
  #   - Montos excesivos por tipo servicio (Mensajería >400k, Carga Carry >800k,
  #     Carga Moto >600k, Cruz Verde Mostrador >80k)
  # Excluye clientes test/qa/onboarding/demo y TADA (con excepción Cruz Verde Integ.)
  # ════════════════════════════════════════════════════════════════════════
  Q_PIBOX_BASE = <<~'SQL'
    WITH
    /* 1) Companies: filtro anti-test + dedup.
       v3.3.84: el filtro se aplica DENTRO de un sub-SELECT (sobre la columna
       física `name`), y luego el GROUP BY + argMax actúa sobre las filas ya
       filtradas. Esto evita el error intermitente del analyzer de CH 25.9
       "Aggregate function argMax(name, ...) AS name is found in WHERE in query"
       que aparecía cuando el optimizador confundía el alias agregado con la
       columna física. */
    companies_clean AS (
        SELECT
            _id,
            argMax(name, _sdc_batched_at) AS name
        FROM (
            SELECT _id, name, _sdc_batched_at
            FROM picapmongoprod.companies
            WHERE LOWER(name) NOT LIKE '%tada%'
              AND LOWER(name) NOT LIKE '%test%'
              AND LOWER(name) NOT LIKE '%prueba%'
              AND LOWER(name) NOT LIKE '%qa%'
              AND LOWER(name) NOT LIKE '%onboarding%'
              AND LOWER(name) NOT LIKE '%demo%'
        )
        GROUP BY _id
    ),

    /* 2) Bookings: ROW_NUMBER en vez de FINAL.
          company_id IN (companies_clean) empujado → recorta bookings antes del merge.
          Alias b preservado para %{filtros_adicionales}. */
    bookings_dedup AS (
        SELECT
            _id, driver_id, passenger_id, company_id,
            created_at, status_cd, requested_service_type_id,
            g_country, g_adm_area_lv_1,
            company_final_cost, origin_geojson, end_geojson, events,
            return_to_origin, original_booking_reservation_id, updated_at
        FROM (
            SELECT
                b._id, b.driver_id, b.passenger_id, b.company_id,
                b.created_at, b.status_cd, b.requested_service_type_id,
                b.g_country, b.g_adm_area_lv_1,
                b.company_final_cost, b.origin_geojson, b.end_geojson, b.events,
                b.return_to_origin, b.original_booking_reservation_id, b.updated_at,
                ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
            FROM picapmongoprod.bookings AS b
            WHERE b.status_cd IN (4, 107, 108)
              AND b.company_id IS NOT NULL
              AND b.company_id != ''
              AND toDate(b.created_at) BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
              AND b.company_id IN (SELECT _id FROM companies_clean)
              AND NOT (b.events LIKE '%"event_cd":103%')
              %{filtros_adicionales}
        )
        WHERE rn = 1
    ),

    /* 2b) Pago al piloto + cobro al comercio por booking (wallet).
           v3.3.118: usado para (a) filtrar "solo lo que ya tuvo pago al piloto"
           y (b) mostrar montos reales en Verificación B2B sin batches en Ruby.
           IN (SELECT _id FROM bookings_dedup) recorta la tabla de wallet. */
    pagos_wallet AS (
        SELECT
            toString(booking_id) AS bid,
            sumIf(intDiv(toInt64OrZero(JSONExtractString(amount,'cents')),100), _type = 'WalletAccountTransactionBookingDriverPayment')  AS pagado_piloto,
            sumIf(intDiv(toInt64OrZero(JSONExtractString(amount,'cents')),100), _type = 'WalletAccountTransactionBookingCompanyCharge') AS cobrado_comercio
        FROM picapmongoprod.wallet_account_transactions
        WHERE toString(booking_id) IN (SELECT _id FROM bookings_dedup)
        GROUP BY bid
    ),

    /* 3) Passengers: solo drivers de bookings_dedup; argMax por _sdc_batched_at. */
    passengers_dedup AS (
        SELECT
            _id,
            argMax(name,      _sdc_batched_at) AS name,
            argMax(last_name, _sdc_batched_at) AS last_name,
            argMax(email,     _sdc_batched_at) AS email,
            argMax(phone,     _sdc_batched_at) AS phone
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT DISTINCT driver_id FROM bookings_dedup WHERE driver_id != '')
        GROUP BY _id
    ),

    /* 4) DVE activos para esos drivers. ROW_NUMBER por _id para dedup
          (preserva semántica original: N vehículos activos → N filas). */
    dve_dedup AS (
        SELECT _id, driver_id, vehicle_id
        FROM (
            SELECT _id, driver_id, vehicle_id,
                   ROW_NUMBER() OVER (PARTITION BY _id ORDER BY _id) AS rn
            FROM picapmongoprod.driver_vehicle_enrollments
            WHERE enrollment_status_cd = 3
              AND driver_id IN (SELECT DISTINCT driver_id FROM bookings_dedup WHERE driver_id != '')
        )
        WHERE rn = 1
    ),

    /* 5) Vehicles solo de DVE activos */
    vehicles_dedup AS (
        SELECT _id, argMax(vehicle_type_id, _sdc_batched_at) AS vehicle_type_id
        FROM picapmongoprod.vehicles
        WHERE _id IN (SELECT vehicle_id FROM dve_dedup WHERE vehicle_id != '')
        GROUP BY _id
    ),

    /* 6) Vehicle types solo de los vehículos referenciados */
    vehicle_types_dedup AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.vehicle_types
        WHERE _id IN (SELECT vehicle_type_id FROM vehicles_dedup WHERE vehicle_type_id != '')
        GROUP BY _id
    ),

    /* 7) Proyección de salida (idéntica al original) */
    servicios_pibox AS (
        SELECT
            b._id AS booking_id,
            b.driver_id,
            b.passenger_id,
            b.company_id,
            toTimeZone(b.created_at, 'America/Bogota') AS fecha_servicio,
            b.status_cd,
            b.requested_service_type_id,
            CONCAT(p.name, ' ', COALESCE(p.last_name, '')) AS piloto_nombre,
            p.email AS piloto_email,
            p.phone AS piloto_telefono,
            c.name AS cliente_nombre,
            JSONExtractString(vt.name, 'es') AS tipo_vehiculo,
            CASE b.g_country
                WHEN 'CO' THEN 'Colombia'
                WHEN 'MX' THEN 'México'
                WHEN 'NI' THEN 'Nicaragua'
                WHEN 'GT' THEN 'Guatemala'
                ELSE b.g_country
            END AS pais,
            CASE
                WHEN b.g_adm_area_lv_1 = 'MN' THEN 'Managua'
                WHEN b.g_adm_area_lv_1 = 'Guatemala Department' THEN 'Guatemala'
                WHEN b.g_adm_area_lv_1 = '' THEN 'Sin ciudad'
                ELSE b.g_adm_area_lv_1
            END AS ciudad,
            toFloat64OrZero(JSONExtractString(b.company_final_cost, 'cents')) / 100 AS monto_pagado,
            JSONExtractString(b.company_final_cost, 'currency_iso') AS moneda,
            JSONExtractFloat(b.origin_geojson, 'coordinates', 1) AS origin_longitude,
            JSONExtractFloat(b.origin_geojson, 'coordinates', 2) AS origin_latitude,
            JSONExtractFloat(b.end_geojson, 'coordinates', 1) AS destination_longitude,
            JSONExtractFloat(b.end_geojson, 'coordinates', 2) AS destination_latitude,
            extract(COALESCE(b.events,''), 'event_cd":22.*?created_at":"([^"]+)') AS ev_recogido,
            extract(COALESCE(b.events,''), 'event_cd":24.*?created_at":"([^"]+)') AS ev_finalizado,
            IF(
                lower(COALESCE(toString(b.return_to_origin), '')) IN ('true', '1', 't'),
                1, 0
            ) AS return_to_origin,
            COALESCE(toString(b.original_booking_reservation_id), '') AS original_booking_reservation_id,
            IF(COALESCE(toString(b.original_booking_reservation_id), '') = '', 0, 1) AS tiene_reserva,
            b.updated_at,
            b.created_at                          AS created_at_raw,
            ifNull(pw.pagado_piloto,    0)        AS pagado_piloto,
            ifNull(pw.cobrado_comercio, 0)        AS cobrado_comercio,
            1 AS rn
        FROM bookings_dedup        AS b
        INNER JOIN companies_clean       AS c   ON c._id = b.company_id
        LEFT  JOIN pagos_wallet          AS pw  ON pw.bid = b._id
        LEFT  JOIN passengers_dedup      AS p   ON p._id = b.driver_id
        LEFT  JOIN dve_dedup             AS dve ON dve.driver_id = b.driver_id
        LEFT  JOIN vehicles_dedup        AS v   ON v._id = dve.vehicle_id
        LEFT  JOIN vehicle_types_dedup   AS vt  ON vt._id = v.vehicle_type_id
    ),

    con_tiempos AS (
        SELECT
            sp.*,
            dateDiff('minute',
                parseDateTimeBestEffortOrNull(ev_recogido),
                parseDateTimeBestEffortOrNull(ev_finalizado)
            ) AS minutos_servicio,
            IF(
                abs(origin_latitude - destination_latitude) < %{tolerancia_gps}
                AND abs(origin_longitude - destination_longitude) < %{tolerancia_gps},
                1, 0
            ) AS flag_mismo_punto,
            IF(
                abs(origin_latitude - destination_latitude) < %{tolerancia_gps}
                AND abs(origin_longitude - destination_longitude) < %{tolerancia_gps}
                AND return_to_origin = 0
                AND tiene_reserva = 0,
                1, 0
            ) AS flag_alerta_mismo_punto,
            round(geoDistance(origin_longitude, origin_latitude,
                             destination_longitude, destination_latitude), 2) AS distancia_recorrido,
            /* v3.3.118: tiempos para alerta de INACTIVIDAD (configurable en el módulo) */
            dateDiff('minute', sp.created_at_raw, parseDateTimeBestEffortOrNull(sp.ev_recogido))               AS minutos_a_recoger,
            dateDiff('minute', parseDateTimeBestEffortOrNull(sp.ev_recogido), parseDateTimeBestEffortOrNull(toString(sp.updated_at))) AS minutos_sin_finalizar
        FROM servicios_pibox sp
    )
    SELECT * FROM con_tiempos
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # ALERTAS POR CREACIÓN DE SERVICIOS (Pibox B2B) — 1 fila por servicio creado.
  # Base liviana para el motor de reglas de creación (madrugada + horario sede).
  #   - Reutiliza el filtro anti-test de companies_clean (deja pasar Cruz Verde).
  #   - Resuelve la SEDE vía passenger_id → passengers.name (cada mostrador CV es
  #     una cuenta, ej. "1067 Cruz Verde Floridablanca"). NO hay FK booking→sede;
  #     el cost_center_id es la categoría (Venta Domicilio…), no la sucursal.
  #   - fecha_servicio en TZ Bogotá = momento de creación (base de las reglas).
  # Tokens: %{fecha_desde} %{fecha_hasta} %{filtros_adicionales}
  # ════════════════════════════════════════════════════════════════════════
  # Todas las tiendas/sedes de Cruz Verde (cuentas passenger que crearon
  # servicios con alguna de las dos compañías CV en el último año), para el
  # autocompletado del filtro Tienda/Sede de "Alertas por Creación".
  Q_PIBOX_CREACION_SEDES_CV = <<~'SQL'
    WITH cuentas AS (
        -- Alias `cia` y NO `company_id`: ClickHouse resolvería el
        -- `company_id` del WHERE contra el alias (un agregado) → ILLEGAL_AGGREGATION.
        SELECT passenger_id, argMax(company_id, created_at) AS cia
        FROM picapmongoprod.bookings
        WHERE company_id IN (%{companias_cv})
          AND created_at >= now() - INTERVAL 365 DAY
          AND ifNull(passenger_id, '') != ''
        GROUP BY passenger_id
    )
    SELECT s.name AS sede_nombre, c.name AS cliente_nombre
    FROM cuentas AS k
    INNER JOIN (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT passenger_id FROM cuentas)
        GROUP BY _id
    ) AS s ON s._id = k.passenger_id
    LEFT JOIN (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.companies
        WHERE _id IN (%{companias_cv})
        GROUP BY _id
    ) AS c ON c._id = k.cia
    WHERE s.name != ''
    ORDER BY s.name
  SQL

  Q_PIBOX_CREACION = <<~'SQL'
    WITH
    companies_clean AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM (
            SELECT _id, name, _sdc_batched_at
            FROM picapmongoprod.companies
            WHERE LOWER(name) NOT LIKE '%tada%'   AND LOWER(name) NOT LIKE '%test%'
              AND LOWER(name) NOT LIKE '%prueba%' AND LOWER(name) NOT LIKE '%qa%'
              AND LOWER(name) NOT LIKE '%onboarding%' AND LOWER(name) NOT LIKE '%demo%'
        )
        GROUP BY _id
    ),
    bookings_dedup AS (
        SELECT _id, passenger_id, company_id, driver_id, created_at, status_cd,
               requested_service_type_id, g_country, g_adm_area_lv_1, g_locality, city_id,
               origin_geojson, total_company_final_cost, company_final_cost
        FROM (
            SELECT b._id, b.passenger_id, b.company_id, b.driver_id, b.created_at,
                   b.status_cd, b.requested_service_type_id, b.g_country, b.g_adm_area_lv_1,
                   b.g_locality, b.city_id, b.origin_geojson,
                   b.total_company_final_cost, b.company_final_cost,
                   ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
            FROM picapmongoprod.bookings AS b
            WHERE b.company_id IS NOT NULL AND b.company_id != ''
              %{filtro_estado}
              AND toDate(b.created_at) BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
              AND b.company_id IN (SELECT _id FROM companies_clean)
              AND NOT (b.events LIKE '%"event_cd":103%')
              %{filtros_adicionales}
        )
        WHERE rn = 1
    ),
    sedes_dedup AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT passenger_id FROM bookings_dedup WHERE passenger_id != '')
        GROUP BY _id
    ),
    -- Ciudad de OPERACIÓN de Picap (Bogotá, Medellín, Bucaramanga…), no el
    -- departamento: g_adm_area_lv_1 trae "Santander" para Bucaramanga.
    ciudades AS (
        SELECT _id, argMax(name, _sdc_batched_at) AS name
        FROM picapmongoprod.cities   -- tabla chica: se lee entera para no
        GROUP BY _id                 -- re-ejecutar bookings_dedup (CTE inline)
    )
    SELECT
        b._id                                            AS booking_id,
        toTimeZone(b.created_at, 'America/Bogota')       AS fecha_servicio,
        b.status_cd                                      AS status_cd,
        b.requested_service_type_id                      AS requested_service_type_id,
        b.company_id                                     AS company_id,
        c.name                                           AS cliente_nombre,
        b.passenger_id                                   AS passenger_id,
        s.name                                           AS sede_nombre,
        b.driver_id                                      AS driver_id,
        CASE b.g_country
            WHEN 'CO' THEN 'Colombia'
            WHEN 'MX' THEN 'México'
            WHEN 'NI' THEN 'Nicaragua'
            WHEN 'GT' THEN 'Guatemala'
            ELSE b.g_country
        END                                              AS pais,
        b.g_country                                      AS pais_cd,
        CASE
            -- cities.name es JSON de traducciones: {"es":"Bucaramanga","en":…}
            WHEN JSONExtractString(ifNull(ci.name, ''), 'es') != '' THEN JSONExtractString(ci.name, 'es')
            WHEN ifNull(ci.name, '') != '' AND NOT isValidJSON(ci.name) THEN ci.name
            WHEN ifNull(b.g_locality, '') != ''   THEN b.g_locality
            WHEN b.g_adm_area_lv_1 = 'MN' THEN 'Managua'
            WHEN b.g_adm_area_lv_1 = 'Guatemala Department' THEN 'Guatemala'
            WHEN ifNull(b.g_adm_area_lv_1, '') = '' THEN 'Sin ciudad'
            ELSE b.g_adm_area_lv_1
        END                                              AS ciudad,
        -- Valor del servicio = lo que pagó el cliente EN TOTAL (tarifa +
        -- adicionales), mismo criterio que "cobrado al cliente" en Ganancias
        -- Pibox. Si el total no está, cae a company_final_cost.
        -- `cents` llega a veces como texto ("12500") y a veces como número
        -- (12500): JSONExtractRaw + trim de comillas lee los dos.
        if(toFloat64OrZero(trim(BOTH '"' FROM JSONExtractRaw(ifNull(b.total_company_final_cost, ''), 'cents'))) > 0,
           toFloat64OrZero(trim(BOTH '"' FROM JSONExtractRaw(ifNull(b.total_company_final_cost, ''), 'cents'))),
           toFloat64OrZero(trim(BOTH '"' FROM JSONExtractRaw(ifNull(b.company_final_cost, ''), 'cents')))) / 100
                                                         AS valor_servicio,
        coalesce(nullIf(JSONExtractString(ifNull(b.total_company_final_cost, ''), 'currency_iso'), ''),
                 nullIf(JSONExtractString(ifNull(b.company_final_cost, ''), 'currency_iso'), ''),
                 '')                                     AS moneda,
        -- Coordenadas de ORIGEN (donde se creó el servicio) en formato
        -- "lat,lng" listo para pegar en Google Maps. El geojson guarda
        -- [lng, lat]; acá se invierte a lat,lng. Vacío si no hay punto.
        CASE
            WHEN JSONExtractFloat(coalesce(b.origin_geojson, ''), 'coordinates', 2) != 0
            THEN concat(
                toString(JSONExtractFloat(coalesce(b.origin_geojson, ''), 'coordinates', 2)), ',',
                toString(JSONExtractFloat(coalesce(b.origin_geojson, ''), 'coordinates', 1)))
            ELSE ''
        END                                              AS coordenadas
    FROM bookings_dedup       AS b
    INNER JOIN companies_clean AS c ON c._id = b.company_id
    LEFT  JOIN sedes_dedup     AS s ON s._id = b.passenger_id
    LEFT  JOIN ciudades        AS ci ON ci._id = b.city_id
    ORDER BY b.created_at DESC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # GANANCIAS PILOTO PIBOX (B2B) — ganancias por piloto / tipo_vehiculo / mes
  # Grano: 1 fila por (mes, tipo_vehiculo, piloto) con top-3 clientes pivotados.
  # Modelo de plata (validado con CH):
  #   Pagado al piloto   = total_final_cost          (final + adicionales)
  #   Cobrado al cliente = total_company_final_cost  (company + adicionales)
  #   Ganancia neta      = cobrado - pagado          (margen, siempre >= 0)
  #   Comision Pibox     = CommissionDriverPayment REAL en wallet (~15%)
  #   Ranking            = por TOTAL PAGADO AL PILOTO (quien mas gano), por mes
  # Tokens: %{fecha_desde} %{fecha_hasta} %{filtros_adicionales}
  # OJO: rend_at es String -> usar toDate (toDateTime descarta la mayoria de filas).
  # ════════════════════════════════════════════════════════════════════════
  Q_GANANCIAS_PILOTO = <<~'SQL'
    WITH
    companies_clean AS (
        SELECT _id,
               if(argMax(name,_sdc_batched_at) != '',
                  argMax(name,_sdc_batched_at),
                  argMax(business_name,_sdc_batched_at)) AS nombre
        FROM (
            SELECT _id, name, business_name, _sdc_batched_at
            FROM picapmongoprod.companies
            WHERE LOWER(name) NOT LIKE '%tada%'   AND LOWER(name) NOT LIKE '%test%'
              AND LOWER(name) NOT LIKE '%prueba%' AND LOWER(name) NOT LIKE '%qa%'
              AND LOWER(name) NOT LIKE '%onboarding%' AND LOWER(name) NOT LIKE '%demo%'
        )
        GROUP BY _id
    ),
    bookings_dedup AS (
        SELECT _id, driver_id, company_id, rend_at, g_country, g_locality,
               g_adm_area_lv_1, g_adm_area_lv_2, requested_service_type_id,
               served_vehicle_type_id, total_final_cost, total_company_final_cost
        FROM (
            SELECT b._id, b.driver_id, b.company_id, b.rend_at, b.g_country, b.g_locality,
                   b.g_adm_area_lv_1, b.g_adm_area_lv_2, b.requested_service_type_id,
                   b.served_vehicle_type_id, b.total_final_cost, b.total_company_final_cost,
                   ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
            FROM picapmongoprod.bookings b
            WHERE b.status_cd = 4
              AND b.company_id IS NOT NULL AND b.company_id != ''
              AND toDate(b.rend_at) BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
              AND b.company_id IN (SELECT _id FROM companies_clean)
              %{filtros_adicionales}
        )
        WHERE rn = 1
    ),
    comision_wallet AS (
        SELECT toString(booking_id) AS bid,
               sumIf(intDiv(toInt64OrZero(JSONExtractString(amount,'cents')),100),
                     _type = 'WalletAccountTransactionCommissionDriverPayment') AS comision
        FROM picapmongoprod.wallet_account_transactions
        WHERE toString(booking_id) IN (SELECT _id FROM bookings_dedup)
        GROUP BY bid
    ),
    passengers_dedup AS (
        SELECT _id, argMax(name,_sdc_batched_at) AS name, argMax(last_name,_sdc_batched_at) AS last_name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT DISTINCT driver_id FROM bookings_dedup WHERE driver_id != '')
        GROUP BY _id
    ),
    vehicle_types_dedup AS (
        SELECT _id, argMax(name,_sdc_batched_at) AS name
        FROM picapmongoprod.vehicle_types
        WHERE _id IN (SELECT DISTINCT served_vehicle_type_id FROM bookings_dedup WHERE served_vehicle_type_id != '')
        GROUP BY _id
    ),
    base AS (
        SELECT
            toStartOfMonth(toDate(b.rend_at)) AS mes_date,
            b.driver_id,
            b.company_id,
            coalesce(nullIf(JSONExtractString(vt.name,'es'),''), 'Sin vehiculo') AS tipo_vehiculo,
            CASE b.g_country WHEN 'CO' THEN 'Colombia' WHEN 'MX' THEN 'Mexico'
                             WHEN 'NI' THEN 'Nicaragua' WHEN 'GT' THEN 'Guatemala'
                             ELSE b.g_country END AS pais,
            trimBoth(replaceRegexpAll(replaceRegexpAll(
                coalesce(nullIf(b.g_locality,''), nullIf(b.g_adm_area_lv_2,''), nullIf(b.g_adm_area_lv_1,''), 'Sin ciudad'),
                ',', ' '), ' +', ' ')) AS ciudad,
            concat(coalesce(p.name,''),' ',coalesce(p.last_name,'')) AS piloto,
            c.nombre AS cliente,
            toFloat64OrZero(JSONExtractString(b.total_final_cost,'cents'))/100         AS pagado_piloto,
            toFloat64OrZero(JSONExtractString(b.total_company_final_cost,'cents'))/100 AS cobrado_cliente,
            ifNull(cw.comision,0) AS comision
        FROM bookings_dedup b
        INNER JOIN companies_clean    c  ON c._id  = b.company_id
        LEFT  JOIN comision_wallet    cw ON cw.bid = b._id
        LEFT  JOIN passengers_dedup   p  ON p._id  = b.driver_id
        LEFT  JOIN vehicle_types_dedup vt ON vt._id = b.served_vehicle_type_id
    ),
    por_cliente AS (
        SELECT mes_date, tipo_vehiculo, driver_id, company_id,
               any(cliente) AS cliente,
               sum(cobrado_cliente) AS cobrado_cliente
        FROM base
        GROUP BY mes_date, tipo_vehiculo, driver_id, company_id
    ),
    pivot_cliente AS (
        SELECT mes_date, tipo_vehiculo, driver_id,
               arrayReverseSort(x -> tupleElement(x,1),
                                groupArray( (cobrado_cliente, cliente, company_id) )) AS arr
        FROM por_cliente
        GROUP BY mes_date, tipo_vehiculo, driver_id
    ),
    por_piloto AS (
        SELECT mes_date, tipo_vehiculo, driver_id,
               any(piloto)                          AS piloto,
               arrayElement(topK(1)(ciudad),1)      AS ciudad,
               count()                              AS servicios,
               round(sum(pagado_piloto))            AS total_pagado_piloto,
               round(sum(cobrado_cliente) - sum(pagado_piloto)) AS ganancia_neta,
               round(abs(sum(comision)))            AS comision_pibox
        FROM base
        GROUP BY mes_date, tipo_vehiculo, driver_id
    )
    SELECT
        pp.tipo_vehiculo                                                                 AS tipo_vehiculo,
        formatDateTime(pp.mes_date, '%Y-%m')                                             AS mes,
        concat(dateName('month', pp.mes_date), ' ', toString(toYear(pp.mes_date)))       AS mes_nombre,
        dense_rank() OVER (PARTITION BY pp.mes_date ORDER BY pp.total_pagado_piloto DESC) AS ranking,
        pp.driver_id                                                                     AS id_piloto,
        pp.piloto                                                                        AS piloto,
        pp.ciudad                                                                        AS ciudad,
        pp.servicios                                                                     AS servicios,
        pp.total_pagado_piloto                                                           AS total_pagado_piloto,
        pp.ganancia_neta                                                                 AS ganancia_neta,
        pp.comision_pibox                                                                AS comision_pibox,
        if(length(pc.arr) >= 1, tupleElement(arrayElement(pc.arr,1),3), '')              AS id_cliente_1,
        if(length(pc.arr) >= 1, tupleElement(arrayElement(pc.arr,1),2), '')              AS cliente_1,
        if(length(pc.arr) >= 1, round(tupleElement(arrayElement(pc.arr,1),1)), 0)        AS ingresos_1,
        if(length(pc.arr) >= 2, tupleElement(arrayElement(pc.arr,2),2), '')              AS cliente_2,
        if(length(pc.arr) >= 2, round(tupleElement(arrayElement(pc.arr,2),1)), 0)        AS ingresos_2,
        if(length(pc.arr) >= 3, tupleElement(arrayElement(pc.arr,3),2), '')              AS cliente_3,
        if(length(pc.arr) >= 3, round(tupleElement(arrayElement(pc.arr,3),1)), 0)        AS ingresos_3,
        round(pp.total_pagado_piloto / pp.servicios)                                     AS conteo_valor_servicio,
        round(pp.total_pagado_piloto / pp.servicios * 0.85)                              AS valor_sin_comision_servicio,
        round(pp.total_pagado_piloto / pp.servicios * 0.15)                              AS valor_comision_servicio,
        round(pp.total_pagado_piloto * 0.15)                                             AS valor_comision_total
    FROM por_piloto pp
    LEFT JOIN pivot_cliente pc
           ON pc.mes_date = pp.mes_date
          AND pc.tipo_vehiculo = pp.tipo_vehiculo
          AND pc.driver_id = pp.driver_id
    ORDER BY pp.mes_date DESC, pp.total_pagado_piloto DESC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # GANANCIAS PILOTO PIBOX — ESTADISTICAS (6 Top-20 en una sola query)
  # Devuelve filas (grupo, etiqueta, detalle, valor, servicios) con grupo en:
  #   pilotos_vehiculo / pilotos_operacion / ciudades /
  #   clientes_ciudad / clientes_operacion / clientes_vehiculo
  # Pilotos: valor = total pagado al piloto. Clientes: valor = total cobrado.
  # Ciudad a nivel ciudad real (g_adm_area_lv_2 primero) para no partir Medellin.
  # Operacion: Carry/NHR/NPR/NKR/Vagon=Carga ; Moto/Carro=Mensajeria paq(hrs).
  # Tokens: %{fecha_desde} %{fecha_hasta} %{filtros_adicionales}
  # ════════════════════════════════════════════════════════════════════════
  Q_GANANCIAS_STATS = <<~'SQL'
    WITH
    companies_clean AS (
        SELECT _id,
               if(argMax(name,_sdc_batched_at) != '',
                  argMax(name,_sdc_batched_at),
                  argMax(business_name,_sdc_batched_at)) AS nombre
        FROM (
            SELECT _id, name, business_name, _sdc_batched_at
            FROM picapmongoprod.companies
            WHERE LOWER(name) NOT LIKE '%tada%'   AND LOWER(name) NOT LIKE '%test%'
              AND LOWER(name) NOT LIKE '%prueba%' AND LOWER(name) NOT LIKE '%qa%'
              AND LOWER(name) NOT LIKE '%onboarding%' AND LOWER(name) NOT LIKE '%demo%'
        )
        GROUP BY _id
    ),
    bookings_dedup AS (
        SELECT _id, driver_id, company_id, g_locality, g_adm_area_lv_1, g_adm_area_lv_2,
               served_vehicle_type_id, total_final_cost, total_company_final_cost
        FROM (
            SELECT b._id, b.driver_id, b.company_id, b.g_locality, b.g_adm_area_lv_1, b.g_adm_area_lv_2,
                   b.served_vehicle_type_id, b.total_final_cost, b.total_company_final_cost,
                   ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
            FROM picapmongoprod.bookings b
            WHERE b.status_cd = 4
              AND b.company_id IS NOT NULL AND b.company_id != ''
              AND toDate(b.rend_at) BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
              AND b.company_id IN (SELECT _id FROM companies_clean)
              %{filtros_adicionales}
        )
        WHERE rn = 1
    ),
    passengers_dedup AS (
        SELECT _id, argMax(name,_sdc_batched_at) AS name, argMax(last_name,_sdc_batched_at) AS last_name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT DISTINCT driver_id FROM bookings_dedup WHERE driver_id != '')
        GROUP BY _id
    ),
    vehicle_types_dedup AS (
        SELECT _id, argMax(name,_sdc_batched_at) AS name
        FROM picapmongoprod.vehicle_types
        WHERE _id IN (SELECT DISTINCT served_vehicle_type_id FROM bookings_dedup WHERE served_vehicle_type_id != '')
        GROUP BY _id
    ),
    svc AS (
        SELECT
            b.driver_id  AS id_piloto,
            concat(coalesce(p.name,''),' ',coalesce(p.last_name,'')) AS piloto,
            b.company_id AS id_cliente,
            c.nombre     AS cliente,
            coalesce(nullIf(JSONExtractString(vt.name,'es'),''), 'Sin vehiculo') AS tipo_vehiculo,
            trimBoth(replaceRegexpAll(replaceRegexpAll(
                coalesce(nullIf(b.g_adm_area_lv_2,''), nullIf(b.g_locality,''), nullIf(b.g_adm_area_lv_1,''), 'Sin ciudad'),
                ',', ' '), ' +', ' ')) AS ciudad,
            toFloat64OrZero(JSONExtractString(b.total_final_cost,'cents'))/100         AS pagado,
            toFloat64OrZero(JSONExtractString(b.total_company_final_cost,'cents'))/100 AS cobrado
        FROM bookings_dedup b
        INNER JOIN companies_clean    c  ON c._id  = b.company_id
        LEFT  JOIN passengers_dedup   p  ON p._id  = b.driver_id
        LEFT  JOIN vehicle_types_dedup vt ON vt._id = b.served_vehicle_type_id
    ),
    agg AS (
        SELECT id_piloto, piloto, id_cliente, cliente, tipo_vehiculo, ciudad,
               multiIf(
                   tipo_vehiculo IN ('Carry','NHR','NPR','NKR') OR positionCaseInsensitive(tipo_vehiculo,'vag') > 0, 'Carga',
                   tipo_vehiculo IN ('Moto','Carro') OR positionCaseInsensitive(tipo_vehiculo,'moto') > 0 OR positionCaseInsensitive(tipo_vehiculo,'carro') > 0, 'Mensajeria paq(hrs)',
                   'Otro') AS operacion,
               sum(pagado)  AS pagado,
               sum(cobrado) AS cobrado,
               count()      AS servicios
        FROM svc
        GROUP BY id_piloto, piloto, id_cliente, cliente, tipo_vehiculo, ciudad, operacion
    )
    SELECT * FROM (
        SELECT 'pilotos_vehiculo' AS grupo, piloto AS etiqueta, tipo_vehiculo AS detalle,
               round(sum(pagado)) AS valor, sum(servicios) AS servicios
        FROM agg GROUP BY piloto, tipo_vehiculo ORDER BY valor DESC LIMIT 20
    )
    UNION ALL SELECT * FROM (
        SELECT 'pilotos_operacion', piloto, operacion, round(sum(pagado)), sum(servicios)
        FROM agg GROUP BY piloto, operacion ORDER BY 4 DESC LIMIT 20
    )
    UNION ALL SELECT * FROM (
        SELECT 'ciudades', ciudad, '', round(sum(pagado)), sum(servicios)
        FROM agg GROUP BY ciudad ORDER BY 4 DESC LIMIT 20
    )
    UNION ALL SELECT * FROM (
        SELECT 'clientes_ciudad', cliente, ciudad, round(sum(cobrado)), sum(servicios)
        FROM agg GROUP BY cliente, ciudad ORDER BY 4 DESC LIMIT 20
    )
    UNION ALL SELECT * FROM (
        SELECT 'clientes_operacion', cliente, operacion, round(sum(cobrado)), sum(servicios)
        FROM agg GROUP BY cliente, operacion ORDER BY 4 DESC LIMIT 20
    )
    UNION ALL SELECT * FROM (
        SELECT 'clientes_vehiculo', cliente, tipo_vehiculo, round(sum(cobrado)), sum(servicios)
        FROM agg GROUP BY cliente, tipo_vehiculo ORDER BY 4 DESC LIMIT 20
    )
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # GANANCIAS PILOTO PIBOX — PERMANENCIA (datos mensuales por piloto + rankings)
  # Devuelve 1 fila por (piloto, mes) con: pagado, ganancia, servicios y el
  # ranking de ESE mes (global, por vehiculo y por operacion, por pagado desc).
  # El controller arma la tabla y calcula rachas de #1 consecutivas en Ruby.
  # Tokens: %{fecha_desde} %{fecha_hasta} %{filtros_adicionales}
  # ════════════════════════════════════════════════════════════════════════
  Q_GANANCIAS_PERMANENCIA = <<~'SQL'
    WITH
    companies_clean AS (
        SELECT _id,
               if(argMax(name,_sdc_batched_at) != '',
                  argMax(name,_sdc_batched_at),
                  argMax(business_name,_sdc_batched_at)) AS nombre
        FROM (
            SELECT _id, name, business_name, _sdc_batched_at
            FROM picapmongoprod.companies
            WHERE LOWER(name) NOT LIKE '%tada%'   AND LOWER(name) NOT LIKE '%test%'
              AND LOWER(name) NOT LIKE '%prueba%' AND LOWER(name) NOT LIKE '%qa%'
              AND LOWER(name) NOT LIKE '%onboarding%' AND LOWER(name) NOT LIKE '%demo%'
        )
        GROUP BY _id
    ),
    bookings_dedup AS (
        SELECT _id, driver_id, company_id, rend_at,
               served_vehicle_type_id, total_final_cost, total_company_final_cost
        FROM (
            SELECT b._id, b.driver_id, b.company_id, b.rend_at,
                   b.served_vehicle_type_id, b.total_final_cost, b.total_company_final_cost,
                   ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC) AS rn
            FROM picapmongoprod.bookings b
            WHERE b.status_cd = 4
              AND b.company_id IS NOT NULL AND b.company_id != ''
              AND toDate(b.rend_at) BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
              AND b.company_id IN (SELECT _id FROM companies_clean)
              %{filtros_adicionales}
        )
        WHERE rn = 1
    ),
    passengers_dedup AS (
        SELECT _id, argMax(name,_sdc_batched_at) AS name, argMax(last_name,_sdc_batched_at) AS last_name
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT DISTINCT driver_id FROM bookings_dedup WHERE driver_id != '')
        GROUP BY _id
    ),
    vehicle_types_dedup AS (
        SELECT _id, argMax(name,_sdc_batched_at) AS name
        FROM picapmongoprod.vehicle_types
        WHERE _id IN (SELECT DISTINCT served_vehicle_type_id FROM bookings_dedup WHERE served_vehicle_type_id != '')
        GROUP BY _id
    ),
    svc AS (
        SELECT
            toStartOfMonth(toDate(b.rend_at)) AS mes_date,
            b.driver_id AS id_piloto,
            concat(coalesce(p.name,''),' ',coalesce(p.last_name,'')) AS piloto,
            coalesce(nullIf(JSONExtractString(vt.name,'es'),''), 'Sin vehiculo') AS tipo_vehiculo,
            toFloat64OrZero(JSONExtractString(b.total_final_cost,'cents'))/100         AS pagado,
            toFloat64OrZero(JSONExtractString(b.total_company_final_cost,'cents'))/100 AS cobrado
        FROM bookings_dedup b
        INNER JOIN companies_clean    c  ON c._id  = b.company_id
        LEFT  JOIN passengers_dedup   p  ON p._id  = b.driver_id
        LEFT  JOIN vehicle_types_dedup vt ON vt._id = b.served_vehicle_type_id
    ),
    pmv AS (
        SELECT mes_date, id_piloto, any(piloto) AS piloto, tipo_vehiculo,
               multiIf(
                   tipo_vehiculo IN ('Carry','NHR','NPR','NKR') OR positionCaseInsensitive(tipo_vehiculo,'vag') > 0, 'Carga',
                   tipo_vehiculo IN ('Moto','Carro') OR positionCaseInsensitive(tipo_vehiculo,'moto') > 0 OR positionCaseInsensitive(tipo_vehiculo,'carro') > 0, 'Mensajeria paq(hrs)',
                   'Otro') AS operacion,
               sum(pagado) AS pagado, sum(cobrado) AS cobrado, count() AS servicios
        FROM svc
        GROUP BY mes_date, id_piloto, tipo_vehiculo
    ),
    pmv_ranked AS (
        SELECT mes_date, id_piloto, piloto, tipo_vehiculo, operacion, pagado, cobrado, servicios,
               row_number() OVER (PARTITION BY mes_date, id_piloto ORDER BY pagado DESC) AS veh_rn
        FROM pmv
    ),
    pm AS (
        SELECT mes_date, id_piloto, any(piloto) AS piloto,
               anyIf(tipo_vehiculo, veh_rn = 1) AS vehiculo,
               anyIf(operacion, veh_rn = 1)     AS operacion,
               sum(pagado) AS pagado, sum(cobrado) AS cobrado, sum(servicios) AS servicios
        FROM pmv_ranked
        GROUP BY mes_date, id_piloto
    ),
    ranked AS (
        SELECT *,
               dense_rank() OVER (PARTITION BY mes_date ORDER BY pagado DESC)            AS rank_global,
               dense_rank() OVER (PARTITION BY mes_date, vehiculo ORDER BY pagado DESC)  AS rank_vehiculo,
               dense_rank() OVER (PARTITION BY mes_date, operacion ORDER BY pagado DESC) AS rank_operacion
        FROM pm
    )
    SELECT
        formatDateTime(mes_date, '%Y-%m') AS mes,
        id_piloto,
        piloto,
        vehiculo,
        operacion,
        round(pagado)            AS pagado,
        round(cobrado - pagado)  AS ganancia,
        servicios,
        rank_global,
        rank_vehiculo,
        rank_operacion
    FROM ranked
    ORDER BY id_piloto, mes_date
  SQL

  # Anti-test expr para auditoría (replica _ANTI_TEST_EXPR del Python)
  AUDITORIA_ANTI_TEST_EXPR = <<~'SQL'.gsub("\n", " ").strip
    NOT multiSearchAnyCaseInsensitive(
        lowerUTF8(concat(
            ifNull(com.name,''), ' ',
            ifNull(d.name,''), ' ',
            ifNull(com.commercial_manager_id,'')
        )),
        ['test','testeo','pruebas','qa','dummy','sandbox',
         'demo','ejemplo','testing','user test','internal',
         'liliana peña','liliana pena',
         'pibox admin']
    )
  SQL

  # Helper auditoría: construye los 5 filtros dinámicos
  def self.auditoria_filtros(company_id: "", tarifa_id: "", moneda: "",
                             anti_test: true, last_desde: "", last_hasta: "")
    fc = company_id.to_s.empty? ? "" : "AND com._id = '#{QueriesService.lit(company_id)}'"
    ft = tarifa_id.to_s.empty? ? "" : "AND _id = '#{QueriesService.lit(tarifa_id)}'"
    fm = moneda.to_s.empty?    ? "" : "AND JSONExtractString(com.max_wallet_negative,'currency_iso') = '#{QueriesService.lit(moneda)}'"
    at = anti_test ? "AND #{AUDITORIA_ANTI_TEST_EXPR}" : ""
    fls = []
    # v3.3.170 (hallazgo auditoría post-incidente): last_desde/last_hasta entraban
    # CRUDOS en el literal — inyección idéntica a la del 1-oct, y explotable por
    # cualquier usuario logueado (run_auditoria solo pide authenticate_user!).
    # Los otros dos *_filtros ya escapaban; este se había quedado afuera.
    unless last_desde.to_s.empty?
      fls << "AND toTimeZone(last_service,'America/Bogota') >= '#{fecha!(last_desde, campo: "last_desde")} 00:00:00'"
    end
    unless last_hasta.to_s.empty?
      fls << "AND toTimeZone(last_service,'America/Bogota') <= '#{fecha!(last_hasta, campo: "last_hasta")} 23:59:59'"
    end
    {
      filtro_company:      fc,
      filtro_tarifa:       ft,
      filtro_moneda:       fm,
      anti_test:           at,
      filtro_last_service: fls.join(" "),
    }
  end

  # v3.3.149 — Filtros del submódulo "Clientes Sin Tarifas".
  #
  # Va aparte de auditoria_filtros y no como una bandera más adentro porque los
  # dos submódulos filtran cosas distintas: allá la unidad es la línea de tarifa
  # (y por eso hay filtro_tarifa), acá es el cliente, y aparecen tres filtros que
  # el otro no tiene — creación de la company, país y clase.
  #
  # `clases` es un arreglo con cualquier combinación de sin_tarifa / null / ok.
  # Vacío o con las tres = sin filtro. Se valida contra una lista blanca, así que
  # lo que llegue por parámetro nunca entra crudo al SQL.
  #
  # El anti-test es el MISMO de la auditoría de comisiones y créditos
  # (AUDITORIA_ANTI_TEST_EXPR), que mira el nombre de la company, el del KAM y el
  # id del comercial. Se referencia y no se copia: si mañana se agrega una
  # palabra a la lista, los tres submódulos tienen que verla igual.
  CLASES_SIN_TARIFA = %w[sin_tarifa null ok].freeze

  def self.auditoria_sin_tarifas_filtros(company_id: "", busqueda: "", moneda: "",
                                         pais: "", clases: [], anti_test: true,
                                         creado_desde: "", creado_hasta: "",
                                         last_desde: "", last_hasta: "")
    esc = ->(v) { QueriesService.lit(v) }

    fc = company_id.to_s.strip.empty? ? "" : "AND com.id_company = '#{esc.(company_id.strip)}'"

    # Un solo campo busca por id EXACTO o por nombre PARCIAL: es lo que pidió
    # Comercial ("buscar el id company o el nombre"). Se resuelve con un OR y no
    # con dos campos porque quien pega un id no quiere elegir antes qué es.
    b  = busqueda.to_s.strip
    fb = b.empty? ? "" : "AND (com.id_company = '#{esc.(b)}' OR positionCaseInsensitiveUTF8(ifNull(com.name,''), '#{esc.(b)}') > 0)"

    fm = moneda.to_s.strip.empty? ? "" :
         "AND JSONExtractString(com.max_wallet_negative,'currency_iso') = '#{esc.(moneda.strip)}'"

    # El país sale de countries vía geo_fence_id. Se compara sobre el nombre en
    # español, que es lo que ve el usuario en el selector.
    fp = pais.to_s.strip.empty? ? "" :
         "AND JSONExtractString(pa.name,'es') = '#{esc.(pais.strip)}'"

    # El mismo país, pero aplicado al scan de bookings. Va por el ISO de
    # `g_country` y no por el nombre, así que se traduce con PAIS_A_ISO. Sin
    # esto, `last_service` seguiría saliendo de los servicios de TODOS los
    # países aunque el listado esté filtrado a uno.
    iso = PAIS_A_ISO[pais.to_s.strip]
    fpb = iso.nil? ? "" : "AND g_country = '#{esc.(iso)}'"

    at = anti_test ? "AND #{AUDITORIA_ANTI_TEST_EXPR}" : ""

    fcr = []
    fcr << "AND toTimeZone(com.created_at,'America/Bogota') >= toDateTime('#{esc.(creado_desde)} 00:00:00')" unless creado_desde.to_s.strip.empty?
    fcr << "AND toTimeZone(com.created_at,'America/Bogota') <= toDateTime('#{esc.(creado_hasta)} 23:59:59')" unless creado_hasta.to_s.strip.empty?

    # `last_service` ya viene como String formateado en Bogotá, así que la
    # comparación es de texto sobre 'YYYY-MM-DD ...' — que ordena bien — y NO
    # hay que volver a convertir la zona. Una company sin servicios trae la
    # cadena vacía y queda fuera en cuanto se pide un desde, que es lo correcto:
    # se está preguntando por actividad en un rango.
    fls = []
    fls << "AND last_service >= '#{esc.(last_desde)} 00:00:00'" unless last_desde.to_s.strip.empty?
    fls << "AND last_service != '' AND last_service <= '#{esc.(last_hasta)} 23:59:59'" unless last_hasta.to_s.strip.empty?

    sel = Array(clases).map(&:to_s).select { |c| CLASES_SIN_TARIFA.include?(c) }.uniq
    fcl = (sel.empty? || sel.size == CLASES_SIN_TARIFA.size) ? "" :
          "AND clase IN (#{sel.map { |c| "'#{c}'" }.join(',')})"

    {
      filtro_company:       fc,
      filtro_busqueda:      fb,
      filtro_moneda:        fm,
      filtro_pais:          fp,
      filtro_pais_bookings: fpb,
      filtro_creacion:      fcr.join(" "),
      filtro_last_service:  fls.join(" "),
      filtro_clase:         fcl,
      anti_test:            at,
    }
  end

  # v3.3.150 — Filtros del submódulo "Comerciales".
  #
  # Comercial pidió los de siempre MENOS los de estado de tarifa y tipo de
  # alerta, que ahí no aplican: este submódulo no audita hallazgos, muestra el
  # reparto de la cartera. Quedan KAM, país, cliente y una búsqueda por id.
  #
  # `busqueda` es un solo campo que acepta tres cosas distintas —id de KAM, id de
  # tarifa o id/nombre de cliente— porque quien pega un id no tiene por qué
  # saber de antemano cuál de los tres es. El id de tarifa se resuelve con un
  # subquery contra fare_configs: es el único que no vive en `companies`.
  def self.auditoria_comerciales_filtros(kam: "", pais: "", cliente: "", busqueda: "",
                                         anti_test: true)
    esc = ->(v) { QueriesService.lit(v) }

    # El KAM entra por id exacto o por parte del nombre. 'sin_comercial' es un
    # valor especial: los clientes sin `commercial_manager_id` no se pueden
    # pedir por id porque justamente no tienen ninguno.
    k = kam.to_s.strip
    fk = if k.empty?
           ""
         elsif k == "sin_comercial"
           "AND ifNull(com.commercial_manager_id, '') = ''"
         else
           "AND (com.commercial_manager_id = '#{esc.(k)}' OR positionCaseInsensitiveUTF8(ifNull(d.name,''), '#{esc.(k)}') > 0)"
         end

    fp = pais.to_s.strip.empty? ? "" :
         "AND JSONExtractString(pa.name,'es') = '#{esc.(pais.strip)}'"

    iso = PAIS_A_ISO[pais.to_s.strip]
    fpb = iso.nil? ? "" : "AND g_country = '#{esc.(iso)}'"

    c = cliente.to_s.strip
    fc = c.empty? ? "" :
         "AND (com.id_company = '#{esc.(c)}' OR positionCaseInsensitiveUTF8(ifNull(com.name,''), '#{esc.(c)}') > 0" \
         " OR positionCaseInsensitiveUTF8(ifNull(com.business_name,''), '#{esc.(c)}') > 0)"

    b = busqueda.to_s.strip
    fb = if b.empty?
           ""
         else
           e = esc.(b)
           "AND (com.id_company = '#{e}' OR com.commercial_manager_id = '#{e}'" \
           " OR ifNull(com.tax_id,'') = '#{e}'" \
           " OR com.id_company IN (SELECT company_parent_id FROM picapmongoprod.fare_configs WHERE _id = '#{e}'))"
         end

    at = anti_test ? "AND #{AUDITORIA_ANTI_TEST_EXPR}" : ""

    {
      filtro_kam:           fk,
      filtro_pais:          fp,
      filtro_pais_bookings: fpb,
      filtro_cliente:       fc,
      filtro_busqueda:      fb,
      anti_test:            at,
    }
  end

  # v3.3.152 — Filtros del submódulo "Tarifas".
  #
  # ⚠️ Los dos rangos de fecha NO recortan qué tarifas se auditan por su
  # configuración —eso sigue siendo el estado vigente— sino que traen la
  # ACTIVIDAD del cliente: el "rango de servicios" define la ventana de
  # `bookings` con la que se calculan el último servicio y el contador, y la
  # "antigüedad del último servicio" filtra por esa fecha. Son los mismos dos
  # de Comisiones y significan lo mismo.
  #
  # La moneda por defecto es COP y eso es deliberado: la tabla de referencia
  # que dio Comercial está en pesos colombianos, así que auditar una tarifa
  # mexicana contra ella diría "tarifa baja" por el tipo de cambio y no por el
  # precio. `moneda: ""` (todas) se puede pedir explícitamente, pero entonces
  # las de otra moneda salen clasificadas como `sin_referencia`.
  def self.auditoria_tarifas_filtros(company_id: "", busqueda: "", moneda: "COP",
                                     ciudad: "", tipo_servicio: "", anti_test: true,
                                     last_desde: "", last_hasta: "")
    esc = ->(v) { QueriesService.lit(v) }

    fm = moneda.to_s.strip.empty? ? "" :
         "AND fc.moneda = '#{esc.(moneda.strip)}'"

    fc = company_id.to_s.strip.empty? ? "" :
         "AND fc.id_company = '#{esc.(company_id.strip)}'"

    # Un solo campo para los tres identificadores que alguien puede pegar: el
    # id de la TARIFA (que acá sí existe, a diferencia de Sin Tarifas), el
    # Company ID, o parte del nombre del cliente.
    b  = busqueda.to_s.strip
    fb = b.empty? ? "" :
         "AND (fc.tarifa_id = '#{esc.(b)}' OR fc.id_company = '#{esc.(b)}'" \
         " OR positionCaseInsensitiveUTF8(ifNull(com.name,''), '#{esc.(b)}') > 0)"

    # La ciudad se compara sobre el nombre en español, que es lo que ve el
    # usuario en el selector. 'nacional' es un valor especial: las tarifas de
    # geocerca de país no tienen ciudad con la cual pedirlas.
    c = ciudad.to_s.strip
    fci = if c.empty?
            ""
          elsif c == "nacional"
            "AND ifNull(nullIf(JSONExtractString(ci.name,'es'), ''), '') = ''"
          else
            "AND JSONExtractString(ci.name,'es') = '#{esc.(c)}'"
          end

    ts  = tipo_servicio.to_s.strip
    fts = ts.empty? ? "" : "AND JSONExtractString(ti.name,'es') = '#{esc.(ts)}'"

    at = anti_test ? "AND #{AUDITORIA_ANTI_TEST_EXPR}" : ""

    # `last_service` ya viene como String formateado en Bogotá, así que la
    # comparación es de texto sobre 'YYYY-MM-DD ...' —que ordena bien— y no hay
    # que volver a convertir la zona. Un cliente sin servicios en la ventana
    # trae la cadena vacía y queda fuera en cuanto se pide un desde, que es lo
    # correcto: se está preguntando por actividad en un rango. Mismo criterio
    # que auditoria_sin_tarifas_filtros.
    fls = []
    fls << "AND last_service >= '#{esc.(last_desde)} 00:00:00'" unless last_desde.to_s.strip.empty?
    fls << "AND last_service != '' AND last_service <= '#{esc.(last_hasta)} 23:59:59'" unless last_hasta.to_s.strip.empty?

    {
      filtro_moneda:        fm,
      filtro_company:       fc,
      filtro_busqueda:      fb,
      filtro_ciudad:        fci,
      filtro_tipo_servicio: fts,
      filtro_last_service:  fls.join(" "),
      anti_test:            at,
    }
  end

  # ════════════════════════════════════════════════════════════════════════
  # BLOQUEOS — Estadística General (api.py 5677-5751)
  # Diferente de Q_BLOQUEOS (que devuelve filas individuales para tablas).
  # Estos 2 queries dan el resumen agregado + breakdown por país que la
  # pestaña "Estadística General" del frontend usa.
  # ════════════════════════════════════════════════════════════════════════
  # v3.3.126 — "reactivado" se define UNA sola vez, igual que en Q_BLOQUEOS:
  # una cuenta está bloqueada hoy si expelled / suspended / is_driver_suspended
  # vale 'true' O '1'. Los campos vienen de Mongo y conviven las dos formas.
  # Antes esta query exigía 'false' LITERAL en los tres campos, así que una cuenta
  # con suspended='0' (reactivada) NO se contaba como reactivada — el defecto
  # espejo del que tenía Q_BLOQUEOS, que inflaba en vez de desinflar. Por eso las
  # pestañas y la Estadística General mostraban reactivados distintos.
  #
  # ⚠️ total_suspendidos NO es "los que siguen suspendidos": es "los no expulsados"
  # (incluye a los ya reactivados). Se conserva porque es la cifra que el Excel del
  # cliente llama así, pero NO sirve como denominador de la tasa de reactivación —
  # ver pct_reactivados en BloqueosController#estadisticas.
  Q_STATS_BLOQUEOS_RESUMEN = <<~'SQL'
    SELECT
        count()                                                        AS total_bloqueados,
        countIf(driver_enrollment_status_cd = 3)                       AS pilotos_bloqueados,
        countIf(driver_enrollment_status_cd != 3)                      AS usuarios_bloqueados,
        countIf(lower(ifNull(toString(expelled),'')) NOT IN ('true','1')) AS total_suspendidos,
        countIf(lower(ifNull(toString(expelled),'')) IN ('true','1'))     AS total_expulsados,
        countIf(NOT (
            lower(ifNull(toString(expelled),''))            IN ('true','1')
         OR lower(ifNull(toString(suspended),''))           IN ('true','1')
         OR lower(ifNull(toString(is_driver_suspended),'')) IN ('true','1')
        ))                                                             AS reactivados,
        countIf(
            lower(ifNull(toString(expelled),''))            IN ('true','1')
         OR lower(ifNull(toString(suspended),''))           IN ('true','1')
         OR lower(ifNull(toString(is_driver_suspended),'')) IN ('true','1')
        )                                                              AS siguen_bloqueados,
        -- Desglose de reactivados por tipo de usuario: es lo que pide la tarjeta
        -- "de N bloqueos de piloto, se reactivaron M".
        countIf(driver_enrollment_status_cd = 3 AND NOT (
            lower(ifNull(toString(expelled),''))            IN ('true','1')
         OR lower(ifNull(toString(suspended),''))           IN ('true','1')
         OR lower(ifNull(toString(is_driver_suspended),'')) IN ('true','1')
        ))                                                             AS pilotos_reactivados,
        countIf(driver_enrollment_status_cd != 3 AND NOT (
            lower(ifNull(toString(expelled),''))            IN ('true','1')
         OR lower(ifNull(toString(suspended),''))           IN ('true','1')
         OR lower(ifNull(toString(is_driver_suspended),'')) IN ('true','1')
        ))                                                             AS usuarios_reactivados
    FROM picapmongoprod.passengers p FINAL
    WHERE p._id IN (
        SELECT passenger_id FROM picapmongoprod.passenger_suspensions
        WHERE created_at IS NOT NULL
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
        UNION DISTINCT
        SELECT driver_id FROM picapmongoprod.driver_suspensions
        WHERE created_at IS NOT NULL
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
    )
  SQL

  Q_STATS_BLOQUEOS_PAIS = <<~'SQL'
    SELECT
        CASE
            WHEN p.g_country = 'CO' THEN 'Colombia'
            WHEN p.g_country = 'MX' THEN 'Mexico'
            WHEN p.g_country = 'NI' THEN 'Nicaragua'
            WHEN p.g_country = 'GT' THEN 'Guatemala'
            -- v3.3.126: VE faltaba y salía el código crudo junto a los nombres.
            WHEN p.g_country = 'VE' THEN 'Venezuela'
            ELSE ifNull(p.g_country, 'Otro')
        END                                                            AS pais,
        count()                                                        AS total,
        countIf(p.driver_enrollment_status_cd = 3)                     AS pilotos,
        countIf(p.driver_enrollment_status_cd != 3)                    AS usuarios,
        countIf(lower(ifNull(toString(p.expelled),'')) NOT IN ('true','1')) AS suspendidos,
        countIf(lower(ifNull(toString(p.expelled),'')) IN ('true','1'))     AS expulsados,
        -- v3.3.126: mismo criterio de "reactivado" que Q_BLOQUEOS y que el resumen
        -- global. Antes exigía 'false' literal y perdía las cuentas con '0'.
        countIf(NOT (
            lower(ifNull(toString(p.expelled),''))            IN ('true','1')
         OR lower(ifNull(toString(p.suspended),''))           IN ('true','1')
         OR lower(ifNull(toString(p.is_driver_suspended),'')) IN ('true','1')
        ))                                                             AS reactivados,
        round(countIf(NOT (
            lower(ifNull(toString(p.expelled),''))            IN ('true','1')
         OR lower(ifNull(toString(p.suspended),''))           IN ('true','1')
         OR lower(ifNull(toString(p.is_driver_suspended),'')) IN ('true','1')
        )) / count() * 100, 1)                                         AS pct_reactivados
    FROM picapmongoprod.passengers p FINAL
    WHERE p._id IN (
        SELECT passenger_id FROM picapmongoprod.passenger_suspensions
        WHERE created_at IS NOT NULL
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
        UNION DISTINCT
        SELECT driver_id FROM picapmongoprod.driver_suspensions
        WHERE created_at IS NOT NULL
          AND created_at >= toDateTime('%{desde} 00:00:00')
          AND created_at <= toDateTime('%{hasta} 23:59:59')
    )
    %{filtro_driver}
    GROUP BY pais
    ORDER BY total DESC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # CÉDULA (Bloque G, paridad api.py 2794-2878)
  # Compara fiscal_number (OCR) vs CC extraída del texto de antecedentes
  # ════════════════════════════════════════════════════════════════════════
  Q_CEDULA_AGG = <<~'SQL'
    SELECT
        toDate(creacion_cuenta)         AS dia,
        count()                         AS total_dia,
        countIf(cc_igual = 'alerta')    AS alertas_dia
    FROM (
        SELECT
            toTimeZone(p.created_at, 'America/Bogota') AS creacion_cuenta,
            CASE
                WHEN JSONExtractString(pwd.rekognition_metadata, 'fiscal_number')
                   = extract(pwd.people_police_records, 'Cédula de Ciudadanía Nº\s*([0-9]+)')
                THEN 'ok' ELSE 'alerta'
            END                                          AS cc_igual,
            JSONExtractString(pwd.rekognition_metadata, 'fiscal_number') AS rk_cc,
            extract(pwd.people_police_records, 'Cédula de Ciudadanía Nº\s*([0-9]+)') AS pr_cc,
            ROW_NUMBER() OVER (PARTITION BY p._id ORDER BY p.created_at DESC) AS rn
        FROM picapmongoprod.passengers_w_data pwd
        LEFT JOIN picapmongoprod.passengers p ON pwd._id = p._id
        WHERE p.created_at BETWEEN toDateTime('%{desde} 00:00:00')
                               AND toDateTime('%{hasta} 23:59:59')
          %{filtro_pais}
    )
    WHERE rn = 1 AND rk_cc != '' AND pr_cc != ''
    GROUP BY dia
    ORDER BY dia
  SQL

  # OJO BACKSLASHES: en Ruby `<<~'SQL'` (single-quoted heredoc), `\\` se
  # convierte a `\`. Por eso `[^\\\\]` (4 backslashes) produce `[^\\]` (2 en SQL)
  # que es lo que CH necesita para "cualquier char que no sea backslash".
  # Igualmente `\s` se preserva literal (no es una secuencia de escape Ruby).
  Q_CEDULA_DETALLE = <<~'SQL'
    SELECT
        creacion_cuenta, id_user, name_user, pais_codigo,
        rekognition_cc, cc_antecedentes, nombre_antecedentes, cc_igual
    FROM (
        SELECT
            toTimeZone(p.created_at, 'America/Bogota') AS creacion_cuenta,
            toString(pwd._id)                          AS id_user,
            toString(p.name)                           AS name_user,
            toString(p.g_country)                      AS pais_codigo,
            JSONExtractString(pwd.rekognition_metadata, 'fiscal_number') AS rekognition_cc,
            extract(pwd.people_police_records, 'Cédula de Ciudadanía Nº\s*([0-9]+)') AS cc_antecedentes,
            trim(extract(pwd.people_police_records, 'Apellidos y Nombres:\s*([^\\\\]+)')) AS nombre_antecedentes,
            CASE
                WHEN JSONExtractString(pwd.rekognition_metadata, 'fiscal_number')
                   = extract(pwd.people_police_records, 'Cédula de Ciudadanía Nº\s*([0-9]+)')
                THEN 'ok' ELSE 'alerta'
            END                                        AS cc_igual,
            ROW_NUMBER() OVER (PARTITION BY p._id ORDER BY p.created_at DESC) AS rn
        FROM picapmongoprod.passengers_w_data pwd
        LEFT JOIN picapmongoprod.passengers p ON pwd._id = p._id
        WHERE p.created_at BETWEEN toDateTime('%{desde} 00:00:00')
                               AND toDateTime('%{hasta} 23:59:59')
          %{filtro_pais}
    )
    WHERE rn = 1 AND rekognition_cc != '' AND cc_antecedentes != ''
    ORDER BY creacion_cuenta DESC
    LIMIT %{limit_filas}
  SQL

  # Pagos stats — global (stub)
  Q_PAGOS_STATS = <<~'SQL'
    SELECT
        CASE b.g_country
            WHEN 'CO' THEN 'Colombia'
            WHEN 'MX' THEN 'Mexico'
            WHEN 'NI' THEN 'Nicaragua'
            WHEN 'GT' THEN 'Guatemala'
            ELSE b.g_country
        END                                    AS pais,
        b.payment_method_cd                    AS medio_pago,
        count()                                AS total_servicios,
        round(sum(toFloat64OrNull(JSONExtractString(b.final_cost,'cents'))/100), 0) AS monto_total_cop
    FROM picapmongoprod.bookings b
    WHERE b.created_at >= toDateTime('%{desde} 00:00:00')
      AND b.created_at <= toDateTime('%{hasta} 23:59:59')
      AND b.payment_method_cd IS NOT NULL
    GROUP BY pais, medio_pago
    ORDER BY total_servicios DESC
    LIMIT 50
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # BLOQUEOS — paridad EXACTA con api.py Python (Q_BLOQUEOS, líneas 890-1045)
  # Cruza passenger_suspensions + driver_suspensions + passengers.
  # Calcula dias_bloqueo_real con lógica especial: si la cuenta fue reactivada
  # (suspended=false, expelled=false), usa updated_at del suspension; si no,
  # cuenta hasta today().
  # Filtra por fecha de la suspensión más reciente entre passenger y driver.
  # ════════════════════════════════════════════════════════════════════════
  # v2.2 (May 2026): RESTRUCTURED — 1 fila por SUSPENSIÓN (no por usuario).
  # Antes (v2.0/v2.1) hacíamos LEFT JOIN deduplicado por user_id → 1 row per
  # user con su suspensión más reciente. Eso sub-contaba vs el Excel del
  # cliente que cuenta 1 row por suspensión.
  #
  # Ahora UNION ALL de:
  #   - passenger_suspensions (quien_suspende = 'USUARIO CONSUMIDOR')
  #   - driver_suspensions    (quien_suspende = 'USUARIO PRESTADOR')
  # Resultado: si un piloto tuvo 3 suspensiones en el período, aparece 3 veces.
  # Esto alinea los conteos con el Excel pivot del cliente.
  #
  # Filtro temporal: created_at de la SUSPENSIÓN dentro del rango (no del user).
  Q_BLOQUEOS = <<~'SQL'
    WITH
    -- v2.5: incluye `message` (motivo de ESTA suspension), `permanent` (true=expulsion),
    -- `rule_id` (FK a regla). Antes usabamos comentarios del passengers table (user-level)
    -- y p.expelled global → ahora la clasificacion es per-suspension.
    ps_susp AS (
        SELECT
            toString(_id)                                    AS suspension_id,
            toString(passenger_id)                           AS user_id,
            created_at                                       AS fecha_suspension_dt,
            starts_at                                        AS starts_block,
            ends_at                                          AS ends_block,
            updated_at                                       AS reactivado_en,
            ''                                               AS service_types_raw,
            'USUARIO CONSUMIDOR'                             AS quien_suspende_origen,
            ifNull(message, '')                              AS message,
            multiIf(
                lower(ifNull(permanent, '')) IN ('true', '1'), 1,
                0
            )                                                AS permanent_flag,
            ifNull(rule_id, '')                              AS rule_id
        FROM picapmongoprod.passenger_suspensions
        WHERE created_at BETWEEN toDateTime('%{fecha_desde} 00:00:00')
                             AND toDateTime('%{fecha_hasta} 23:59:59')
    ),
    ds_susp AS (
        SELECT
            toString(_id)                                    AS suspension_id,
            toString(driver_id)                              AS user_id,
            created_at                                       AS fecha_suspension_dt,
            starts_at                                        AS starts_block,
            ends_at                                          AS ends_block,
            updated_at                                       AS reactivado_en,
            ifNull(toString(suspended_service_types), '')    AS service_types_raw,
            'USUARIO PRESTADOR'                              AS quien_suspende_origen,
            ifNull(message, '')                              AS message,
            multiIf(
                ifNull(permanent, false) = true, 1,
                0
            )                                                AS permanent_flag,
            ifNull(rule_id, '')                              AS rule_id
        FROM picapmongoprod.driver_suspensions
        WHERE created_at BETWEEN toDateTime('%{fecha_desde} 00:00:00')
                             AND toDateTime('%{fecha_hasta} 23:59:59')
    ),
    todas_susp AS (
        SELECT * FROM ps_susp
        UNION ALL
        SELECT * FROM ds_susp
    )
    SELECT
        s.suspension_id                                  AS suspension_id,
        s.user_id                                        AS id_usuario,
        p.name                                           AS nombre,
        p.g_country                                      AS pais_codigo,
        p.g_adm_area_lv_1                                AS ciudad,
        s.starts_block                                   AS starts_block_user,
        s.ends_block                                     AS ends_block_user,
        ifNull(toString(p.suspended), '')                AS suspendido,
        ifNull(p.passenger_suspension_comment, '')       AS comentario_user,
        ifNull(p.passenger_expulsion_comment, '')        AS comentario_expulsion_user,
        dateDiff('day', toDate(s.fecha_suspension_dt), today()) AS dias_suspension_user,
        s.starts_block                                   AS starts_block_driver,
        s.ends_block                                     AS ends_block_driver,
        ifNull(toString(p.is_driver_suspended), '')      AS driver_suspendido,
        ifNull(p.driver_suspension_comment, '')          AS comentario_driver,
        dateDiff('day', toDate(s.fecha_suspension_dt), today()) AS dias_suspension_driver,
        ifNull(toString(p.expelled), '')                 AS expulsado,
        -- v2.5: tipo_bloqueo ahora a nivel de SUSPENSION (no de USER):
        --   permanent=true → EXPULSADO (la suspensión específica es permanente)
        --   permanent=false → SUSPENDIDO (temporal)
        -- Antes (v2.4) usábamos p.expelled global, que marcaba como EXPULSADO
        -- TODAS las suspensiones de un user actualmente expulsado, incluso
        -- las suspensiones temporales históricas.
        multiIf(
            s.permanent_flag = 1, 'EXPULSADO',
            'SUSPENDIDO'
        ) AS tipo_bloqueo,
        CASE
            WHEN p.driver_enrollment_status_cd = 3 THEN 'PILOTO'
            ELSE 'USUARIO'
        END AS tipo_usuario,
        -- v2.4: quien_suspende deriva del ENROLLMENT del user, no de la tabla
        -- origen de la suspensión (data dirty en Mongo).
        CASE
            WHEN p.driver_enrollment_status_cd = 3 THEN 'USUARIO PRESTADOR'
            ELSE 'USUARIO CONSUMIDOR'
        END AS quien_suspende,
        -- quien_suspende_origen: indicador "raw" de la tabla de origen (ps/ds).
        s.quien_suspende_origen                          AS quien_suspende_tabla,
        -- v2.5: nuevos campos per-suspensión
        s.message                                        AS message_suspension,
        s.permanent_flag                                 AS permanent_flag,
        s.rule_id                                        AS rule_id,
        s.service_types_raw                              AS service_types,
        -- tipo_cuenta basado en quien_suspende (enrollment-based) + service_types.
        -- v2.7: el campo suspended_service_types contiene 'picap' (no 'rent') para
        -- pilotos Rent. Buscamos ambos por compatibilidad pero el display es "Piloto Rent".
        multiIf(
            p.driver_enrollment_status_cd != 3,
            'Pasajero',
            positionCaseInsensitive(s.service_types_raw, 'pibox') > 0
              AND (positionCaseInsensitive(s.service_types_raw, 'rent') > 0
                   OR positionCaseInsensitive(s.service_types_raw, 'picap') > 0),
            'Piloto Pibox+Rent',
            positionCaseInsensitive(s.service_types_raw, 'rent') > 0
              OR positionCaseInsensitive(s.service_types_raw, 'picap') > 0,
            'Piloto Rent',
            positionCaseInsensitive(s.service_types_raw, 'pibox') > 0,
            'Piloto Pibox',
            'Piloto Pibox'
        ) AS tipo_cuenta,
        formatDateTime(toTimeZone(s.fecha_suspension_dt, 'America/Bogota'), '%Y-%m-%d %H:%i') AS fecha_ultima_suspension,
        dateDiff('day', toDate(s.fecha_suspension_dt), today()) AS dias_bloqueado_total,
        greatest(0, dateDiff('day',
            toDate(s.starts_block),
            if(
                s.reactivado_en IS NOT NULL
                  AND s.reactivado_en > s.starts_block
                  AND s.reactivado_en <= now()
                  AND lower(ifNull(toString(p.expelled),''))            NOT IN ('true','1')
                  AND lower(ifNull(toString(p.suspended),''))           NOT IN ('true','1')
                  AND lower(ifNull(toString(p.is_driver_suspended),'')) NOT IN ('true','1'),
                toDate(s.reactivado_en),
                today()
            )
        )) AS dias_bloqueo_real,
        CASE
            WHEN lower(ifNull(toString(p.expelled),'')) IN ('true','1') THEN 'Permanente (expulsión)'
            WHEN dateDiff('day', toDate(s.fecha_suspension_dt), today()) > 30 THEN 'Más de 30 días'
            ELSE 'Menos de 30 días'
        END AS estado_suspension,
        -- esta_activo a nivel de USER (no de suspensión individual): si el user
        -- está actualmente bloqueado, TODAS sus suspensiones aparecen como
        -- 'bloqueado'. Si está reactivado, TODAS como 'activo'. Esto preserva
        -- la semántica original de las tabs Bloqueados/Reactivados del frontend.
        --
        -- v3.3.126 — ⚠️ Comparar SOLO contra 'true' inflaba los reactivados. Estos
        -- campos vienen de Mongo y no tienen una representación única: según el
        -- documento pueden llegar como 'true'/'false' o como '1'/'0'. Un usuario
        -- con suspended='1' NO matcheaba 'true', caía en el ELSE y se contaba como
        -- REACTIVADO estando bloqueado.
        -- La prueba de que el caso existe estaba en esta misma query: el cálculo de
        -- dias_bloqueo_real (arriba) ya comparaba contra IN ('false','0','') —
        -- reconocía las dos formas. Acá se quedó con una sola.
        -- Se usa el mismo criterio que Q_CASH_OUT: IN ('true','1').
        CASE
            WHEN lower(ifNull(toString(p.expelled),''))            IN ('true','1')
              OR lower(ifNull(toString(p.suspended),''))           IN ('true','1')
              OR lower(ifNull(toString(p.is_driver_suspended),'')) IN ('true','1') THEN 'bloqueado'
            ELSE 'activo'
        END AS esta_activo
    FROM todas_susp AS s
    LEFT JOIN picapmongoprod.passengers AS p FINAL ON s.user_id = toString(p._id)
    ORDER BY s.fecha_suspension_dt DESC
    LIMIT 50000
  SQL

  # Estafa — stub simple (se reescribirá en bloque D con la query agregada del Python)
  Q_ESTAFA = <<~'SQL'
    SELECT
        b._id                                          AS booking_id,
        b.driver_id,
        pd.name                                        AS nombre_piloto,
        b.passenger_id,
        toTimeZone(b.created_at, 'America/Bogota')     AS creado_en,
        b.cancelation_reason_cd,
        b.g_country,
        b.g_adm_area_lv_1                              AS ciudad,
        toFloat64OrNull(JSONExtractString(b.final_cost,'cents')) / 100 AS monto
    FROM picapmongoprod.bookings b
    LEFT JOIN picapmongoprod.passengers pd ON pd._id = b.driver_id
    WHERE toInt64OrZero(b.cancelation_reason_cd) IN (21, 13)
      AND b.created_at >= toDateTime('%{desde} 00:00:00')
      AND b.created_at <= toDateTime('%{hasta} 23:59:59')
    ORDER BY b.created_at DESC
    LIMIT 500
  SQL

  # ── MoviiRed ───────────────────────────────────────────────────────────────
  # Transacciones MoviiRed (WalletAccountTransactionPinPurchase) — usadas por
  # equipos Admin/Monitoreo/Financiero para reportes regulatorios.
  #
  # Optimizaciones aplicadas vs la query original del usuario:
  # - Reemplazo de `FINAL` por dedup con ROW_NUMBER OVER PARTITION BY _id
  #   (FINAL recorre toda la partición; con ROW_NUMBER es mucho más liviano).
  # - Pushdown de WHERE _type/created_at antes del JOIN para reducir filas.
  # - La normalización de ciudad (replaceRegexpAll anidado) se hace UNA sola
  #   vez en un CTE auxiliar `city_norm`, no en cada uso.
  # - SELECT * → columnas explícitas para evitar leer columnas innecesarias.
  #
  # Placeholders:
  #   %{desde}, %{hasta}              YYYY-MM-DD (rango created_at de wat)
  #   %{filtro_ref}                   AND wat._id ILIKE '%xxx%' (opcional)
  #   %{filtro_user}                  AND wa.passenger_id ILIKE '%xxx%' (opcional)
  #   %{limit_filas}                  LIMIT N (default 20_000 desde el controller)
  Q_MOVIIRED = <<~'SQL'
    WITH
      wat_filtered AS (
        SELECT *
        FROM (
          SELECT
            _id, _type, created_at, amount, account_id, movii_operation_id,
            ROW_NUMBER() OVER (PARTITION BY _id ORDER BY created_at DESC) AS rn
          FROM picapmongoprod.wallet_account_transactions
          WHERE _type = 'WalletAccountTransactionPinPurchase'
            AND toDate(created_at) BETWEEN '%{desde}' AND '%{hasta}'
        )
        WHERE rn = 1
      ),
      wallets AS (
        SELECT *
        FROM (
          SELECT _id, passenger_id,
                 ROW_NUMBER() OVER (PARTITION BY _id ORDER BY _id) AS rn
          FROM picapmongoprod.wallet_accounts
          WHERE _id IN (SELECT account_id FROM wat_filtered)
        )
        WHERE rn = 1
      ),
      passengers_data AS (
        SELECT *
        FROM (
          SELECT _id, g_adm_area_lv_1, g_adm_area_lv_2,
                 ROW_NUMBER() OVER (PARTITION BY _id ORDER BY _id) AS rn
          FROM picapmongoprod.passengers_w_data
          WHERE _id IN (SELECT passenger_id FROM wallets)
        )
        WHERE rn = 1
      ),
      movii_ops AS (
        SELECT *
        FROM (
          SELECT _id, transaction_id,
                 ROW_NUMBER() OVER (PARTITION BY _id ORDER BY _id) AS rn
          FROM picapmongoprod.movii_operations
          WHERE _id IN (SELECT movii_operation_id FROM wat_filtered)
        )
        WHERE rn = 1
      ),
      dane_codes AS (
        SELECT *
        FROM (
          SELECT nombre_municipio, codigo_municipio,
                 ROW_NUMBER() OVER (PARTITION BY nombre_municipio ORDER BY nombre_municipio) AS rn
          FROM picapmongoprod.codigos_dane
        )
        WHERE rn = 1
      ),
      enriched AS (
        SELECT
          wat._id                                    AS id_tx,
          wa.passenger_id                            AS id_user,
          'Incomm'                                   AS codigo_service_type,
          formatDateTime(toTimeZone(wat.created_at, 'America/Bogota'),
                         '%Y-%m-%d %H:%i:%S') AS fecha_hora,
          '3000000000'                               AS numero_moviired,
          ABS(JSONExtractFloat(wat.amount, 'cents') / 100) AS valor_tx,
          wat._id                                    AS numero_referencia_transaccion,
          mii.transaction_id                         AS numero_tx_mahindra,
          '096436'                                   AS codigo_punto,
          -- City normalization (sin acentos, BOGOTA D.C. unificada)
          replaceRegexpAll(
            replaceRegexpAll(
              replaceRegexpAll(
                replaceRegexpAll(
                  replaceRegexpAll(
                    upper(COALESCE(pa.g_adm_area_lv_2, pa.g_adm_area_lv_1)),
                    '[ÁÀÂÃÄáàâãä]', 'A'),
                  '[ÉÈÊËéèêë]', 'E'),
                '[ÍÌÎÏíìîï]', 'I'),
              '[ÓÒÔÕÖóòôõö]', 'O'),
            '[ÚÙÛÜúùûü]', 'U'
          ) AS ciudad_raw
        FROM wat_filtered wat
        INNER JOIN wallets wa             ON wa._id = wat.account_id
        LEFT  JOIN passengers_data pa     ON pa._id = wa.passenger_id
        LEFT  JOIN movii_ops mii          ON mii._id = wat.movii_operation_id
      ),
      with_city AS (
        SELECT
          *,
          IF(ciudad_raw IN ('BOGOTA','BOGOTA D.C.'), 'BOGOTA, D.C.', ciudad_raw) AS ciudad_norm
        FROM enriched
      )
    SELECT
      e.id_tx                                            AS id_tx,
      e.id_user                                          AS id_user,
      e.codigo_service_type                              AS codigo_service_type,
      e.fecha_hora                                       AS fecha_hora,
      e.numero_moviired                                  AS numero_moviired,
      e.valor_tx                                         AS valor_tx,
      e.numero_referencia_transaccion                    AS numero_referencia_transaccion,
      e.numero_tx_mahindra                               AS numero_tx_mahindra,
      IF(cd.codigo_municipio IS NULL OR cd.codigo_municipio = '' OR trim(cd.codigo_municipio) = '',
         '11001', cd.codigo_municipio)                   AS dane,
      e.codigo_punto                                     AS codigo_punto,
      e.ciudad_norm                                      AS ciudad,
      cd.nombre_municipio                                AS nombre_municipio
    FROM with_city e
    LEFT JOIN dane_codes cd ON cd.nombre_municipio = e.ciudad_norm
    WHERE 1=1 %{filtro_ref} %{filtro_user}
    ORDER BY e.fecha_hora DESC
    LIMIT %{limit_filas}
  SQL

  # ── Dispersiones ──────────────────────────────────────────────────────────
  # Transacciones WalletAccountDriverBalanceTransactionDaviplataCashOut —
  # dispersiones de Picap hacia cuentas Daviplata de las companies.
  # Se categorizan en:
  #   - Dispersión Recaudo: company_id IN ('5f9b1847dc3d1101c7ece86c', '5e908acb4f75ba007912a4fd')
  #   - Dispersión Garantía: resto
  # Valores negativos = dispersión efectiva; positivos = reversión.
  #
  # Placeholders:
  #   %{fecha_desde}, %{fecha_hasta}  YYYY-MM-DD (rango created_at en zona Bogotá)
  # ── Reporte OPS CV ────────────────────────────────────────────────────────
  # Reporte operativo de bookings Pibox para companies CV (Cruz Verde):
  #   '60bfe7d575970c0108014b12' y '624dd6cdac8991004cafc881'.
  # Trae 37 columnas: timestamps de booking + booking_stops + packages
  # + costos + distancias + tiempos calculados + evidencias.
  # Roles permitidos: admin, monitoreo, financiero.
  #
  # Placeholders:
  #   %{fecha_desde}, %{fecha_hasta}   YYYY-MM-DD (rango scheduled_at/created_at)
  #   %{booking_ids}                   lista IN(...) de _id ya filtrados (fase 2)
  #
  # v3.3.120: se carga en DOS fases para no re-escanear bookings FINAL ~5x
  # (ClickHouse inyecta los CTE inline, así que q_filtered_bookings re-dispara
  # el scan pesado de bookings por passenger_id en cada referencia). Fase 1 =
  # Q_REPORTE_OPS_CV_IDS (1 scan, saca los _id). Fase 2 = Q_REPORTE_OPS_CV con
  # esos _id como IN(...) → bookings se lee por su índice (_id), no se re-escanea.
  # ⚠️ Esta fase devuelve CANDIDATOS, no el resultado final. A propósito:
  #
  #   · Sin FINAL. FINAL obliga a resolver el merge de TODA la tabla antes de
  #     filtrar y, de paso, desactiva el movimiento automático a PREWHERE
  #     (optimize_move_to_prewhere_if_final = 0 por default), así que se leían
  #     todas las columnas del SELECT para todas las filas de la historia.
  #     Sin FINAL puede aparecer más de una versión del mismo booking; el
  #     DISTINCT las colapsa y la fase 2 (que sí usa FINAL) decide con la
  #     versión buena. Resultado: el set de _id de acá es un SUPERCONJUNTO del
  #     que devolvía la versión con FINAL, nunca un subconjunto — si la versión
  #     final de un booking cae en la ventana, esa misma versión está en la
  #     tabla y la fase 1 la encuentra igual.
  #
  #   · PREWHERE con la ventana: se leen primero scheduled_at/created_at y solo
  #     para las filas que caen en el rango se leen las demás columnas.
  #
  #   · IN (subquery) en vez de INNER JOIN: los dos catálogos son chicos y así
  #     no se arma una hash table sobre el scan completo.
  #
  # ⚠️ Por lo anterior, el filtro de ventana y el de relanzados se re-aplican en
  # la fase 2 sobre la versión FINAL (ver raw_bookings_filtered). No los quites
  # de allá: son los que hacen que el resultado sea idéntico al de antes.
  #
  # bookings NO tiene PARTITION BY y está ordenada por _id, así que la clave
  # primaria no sirve para filtrar por fecha. Lo que sí tiene son índices de
  # salto (data skipping), y hay uno hecho justo para esta consulta:
  #
  #   INDEX idx_effective_date toDate(coalesce(scheduled_at, created_at))
  #         TYPE minmax GRANULARITY 4
  #
  # ⚠️ Para que ClickHouse lo use, la condición tiene que estar escrita EXACTAMENTE
  # igual que la expresión del índice: la comparación es sobre la expresión, no
  # sobre su significado. `ifNull(a, b)` NO matchea con `coalesce(a, b)` aunque
  # hagan lo mismo, y envolverla en `toTimeZone(...)` la rompe del todo. Ese era
  # el motivo real de la lentitud: el índice existía y la query no lo tocaba.
  #
  # Por eso el filtro de fecha va DUPLICADO, y los dos tienen que quedar:
  #
  #   1. La versión que calza con el índice (coalesce, sin toTimeZone) → poda
  #      granulos. Es la que evita leer la tabla entera.
  #   2. La versión real en hora Bogotá → es la que decide qué filas quedan.
  #
  # El ±1 día de la primera absorbe el corrimiento de zona horaria contra la
  # segunda (Bogotá es UTC-5 y no sabemos en qué zona corre el servidor), así
  # que siempre es MÁS ANCHA que el filtro real: no puede dejar afuera ninguna
  # fila, solo deja pasar de más y la segunda las descarta.
  Q_REPORTE_OPS_CV_IDS = <<~'SQL'
    SELECT DISTINCT b._id AS _id
    FROM picapmongoprod.bookings AS b
    PREWHERE toDate(coalesce(b.scheduled_at, b.created_at))
             BETWEEN toDate('%{fecha_desde}') - 1 AND toDate('%{fecha_hasta}') + 1
         AND toDate(toTimeZone(ifNull(b.scheduled_at, b.created_at), 'America/Bogota'))
             BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    WHERE nullIf(trim(toString(b.relaunched_to_id)), '') IS NULL
      AND b.passenger_id IN (
          SELECT _id
          FROM picapmongoprod.passengers FINAL
          WHERE company_id IN ('60bfe7d575970c0108014b12', '624dd6cdac8991004cafc881')
      )
      AND b.requested_service_type_id IN (
          SELECT _id
          FROM picapmongoprod.service_types FINAL
          WHERE JSONExtractString(name, 'es') IN (
              'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
              'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
              'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada', 'Pidelo'
          )
      )
  SQL

  # v3.3.156 — Fase 1c: los PADRES de relanzamiento con su hora de CIERRE.
  # Una fila por (padre, hijo). Un padre es un booking de CV con
  # relaunched_to_id seteado, creado a lo sumo unos días antes de la ventana
  # (la cadena vive dentro de la misma jornada o la siguiente). Se corre UNA
  # vez, en paralelo con las otras fases, y el loader arma en Ruby la cadena
  # (raíz, saltos) y el hueco contra la aceptación del hijo (ev_aceptado_ts de
  # la fase 2). Ver ReporteOpsCvRelanzamiento.
  #
  # ⚠️ Por qué NO va como CTE dentro de Q_REPORTE_OPS_CV: ClickHouse inlinea
  # los CTE en cada referencia. Resolver la cadena en SQL (10 self-joins sobre
  # las aristas) hacía que esta consulta —bookings FINAL + parseo del JSON de
  # events— corriera ~13 veces: la fase 2 pasó de 63 s a 157 s sobre el mismo
  # día (medido 2026-09-10). Como fase aparte corre una sola vez.
  #
  # El cierre se lee de los eventos del booking, parseados como array (no con
  # regex, que dependía del orden de las claves del JSON). Jerarquía:
  #   1. evento TERMINAL: 24 finalizado · 26 canceló el piloto · 4/0 canceló el
  #      usuario · 34 canceló operaciones · 106 expirado. Medido sobre agosto
  #      2026 en Cruz Verde: el 26 sólo aparece en status 100, el 34 sólo en 104,
  #      el 4 en 102 (1.636 de 1.860) y el 106 en 101. Un padre "Cancelado por
  #      operaciones" NO tiene evento 26 — la versión anterior caía al
  #      updated_at, que es la hora del RELANZAMIENTO y no la de cancelación
  #      (caso 6a6d30d8… -> 6a6deec4…: daba 20,5 min y son 678,7).
  #   2. si no hay terminal: el ÚLTIMO evento del booking, sea cual sea.
  #   3. si no hay eventos: updated_at (aprox).
  # TOPE: sólo cuentan eventos anteriores a la creación del hijo (+5 min de
  # margen), que se saca del ObjectId del hijo. Sin eso, 36 padres con un
  # evento [1] agregado por batch semanas después daban huecos negativos.
  # Los created_at de los eventos vienen como ISO sin zona (UTC), igual que el
  # evento 20 del hijo con el que se resta: la diferencia no depende de la zona.
  # Tokens: %{fecha_desde} %{fecha_hasta}
  Q_REPORTE_OPS_CV_PADRES = <<~'SQL'
    SELECT
        b._id                              AS padre_id,
        trim(toString(b.v_relaunched_to_id)) AS hijo_id,
        multiIf(
            b.v_status_cd IN (4, 107, 108),             'Finalizado',
            b.v_status_cd IN (100, 102, 103, 104, 105), 'Cancelado',
            b.v_status_cd = 101,                        'Expirado',
            concat('Status [', toString(b.v_status_cd), ']')
        )                                             AS padre_estado,
        b.v_status_cd                                   AS padre_status,
        -- Creación del hijo, desde los 4 primeros bytes de su ObjectId.
        -- Si el id no es un ObjectId (largo != 24) se deja sin tope.
        if(length(hijo_id) = 24 AND match(hijo_id, '^[0-9a-fA-F]{24}$'),
           toDateTime(reinterpretAsUInt32(reverse(unhex(substring(hijo_id, 1, 8)))), 'UTC') + INTERVAL 5 MINUTE,
           toDateTime('2100-01-01', 'UTC'))          AS hijo_creado_tope,
        -- [(event_cd, created_at)] sólo con fecha parseable y anterior al hijo
        arrayFilter(
            t -> t.2 > toDateTime('1971-01-01') AND t.2 <= hijo_creado_tope,
            arrayMap(
                x -> (toInt32(JSONExtractInt(x, 'event_cd')),
                      parseDateTimeBestEffortOrZero(JSONExtractString(x, 'created_at'))),
                JSONExtractArrayRaw(ifNull(b.v_events, '[]'))
            )
        )                                             AS evs,
        arrayFilter(t -> t.1 IN (24, 26, 34, 106, 4, 0), evs) AS evs_term,
        if(length(evs_term) > 0, arrayMax(t -> t.2, evs_term), NULL)  AS ev_term,
        if(length(evs_term) > 0,
           arrayFirst(t -> t.2 = assumeNotNull(ev_term), evs_term).1, 0) AS ev_term_cd,
        if(length(evs) > 0, arrayMax(t -> t.2, evs), NULL)               AS ev_ult,
        if(length(evs) > 0,
           arrayFirst(t -> t.2 = assumeNotNull(ev_ult), evs).1, 0)       AS ev_ult_cd,
        parseDateTimeBestEffortOrNull(toString(b.v_updated_at))         AS ev_upd,
        multiIf(
            ev_term IS NOT NULL, ev_term,
            ev_ult  IS NOT NULL, ev_ult,
            ev_upd
        )                                             AS padre_cierre,
        toUnixTimestamp(padre_cierre)                 AS padre_cierre_ts,
        if(padre_cierre IS NOT NULL,
           formatDateTime(toTimeZone(padre_cierre, 'America/Bogota'), '%Y-%m-%d %H:%i:%S'),
           '')                                        AS padre_cierre_bog,
        multiIf(
            ev_term_cd = 24,  'evento 24 (finalizado)',
            ev_term_cd = 26,  'evento 26 (cancelado por piloto)',
            ev_term_cd IN (4, 0), concat('evento ', toString(ev_term_cd), ' (cancelado por usuario)'),
            ev_term_cd = 34,  'evento 34 (cancelado por operaciones)',
            ev_term_cd = 106, 'evento 106 (expirado)',
            ev_ult IS NOT NULL, concat('último evento [', toString(ev_ult_cd), ']'),
            ev_upd IS NOT NULL, 'updated_at (aprox)',
            'sin dato'
        )                                             AS padre_cierre_fuente,
        toUnixTimestamp(b.v_created_at)                 AS padre_creado_ts
    FROM (
        -- Sin FINAL y con PREWHERE por rango de created_at. bookings está
        -- ordenada por _id, que es un ObjectId (los 4 primeros bytes son la
        -- hora de creación): un rango de created_at es un tramo CONTIGUO de la
        -- tabla, y `events` (la columna más pesada) se lee una vez, en orden.
        -- La alternativa —`FINAL WHERE _id IN (lista)`— caía en un gránulo
        -- distinto por id y leía `events` de todos ellos antes de filtrar:
        -- 140 s para 1.264 padres (medido 2026-09-10). Esto tarda segundos.
        --
        -- Las versiones del documento (la réplica guarda una fila por cambio y
        -- las recientes no están compactadas) se colapsan a mano con argMax
        -- por _sdc_batched_at, que es lo que FINAL haría con la tabla entera.
        -- ⚠️ Los alias NO repiten el nombre de la columna: en ClickHouse un
        -- alias del SELECT es visible en el WHERE de la misma consulta, y
        -- `argMax(...) AS relaunched_to_id` pisaba a la columna del filtro
        -- (ILLEGAL_AGGREGATION).
        SELECT
            _id,
            argMax(relaunched_to_id, _sdc_batched_at) AS v_relaunched_to_id,
            argMax(status_cd,        _sdc_batched_at) AS v_status_cd,
            argMax(events,           _sdc_batched_at) AS v_events,
            argMax(updated_at,       _sdc_batched_at) AS v_updated_at,
            min(created_at)                           AS v_created_at
        FROM picapmongoprod.bookings
        PREWHERE created_at >= toDateTime('%{fecha_desde}') - INTERVAL 3 DAY
             AND created_at <  toDateTime('%{fecha_hasta}') + INTERVAL 2 DAY
        WHERE nullIf(trim(toString(relaunched_to_id)), '') IS NOT NULL
          AND passenger_id IN (
              SELECT _id
              FROM picapmongoprod.passengers FINAL
              WHERE company_id IN ('60bfe7d575970c0108014b12', '624dd6cdac8991004cafc881')
          )
        GROUP BY _id
    ) AS b
    WHERE nullIf(trim(toString(b.v_relaunched_to_id)), '') IS NOT NULL
  SQL

  # Loader del Reporte OPS CV en fases (1 → 2, con la 1c en paralelo). Devuelve
  # filas crudas de ClickHouse ya enriquecidas con el relanzamiento.
  # metricas: hash opcional que se llena con el tiempo de cada fase. Sirve para
  # saber cuál se está comiendo el tiempo sin tener que mirar system.query_log
  # (al que el usuario del portal no tiene permisos).
  def self.cargar_reporte_ops_cv(ch, fecha_desde, fecha_hasta, metricas: nil)
    t0 = Time.now
    # v3.3.156: la fase 1c (padres de relanzamiento con su cierre) no depende
    # de las otras dos, así que arranca ya y se recoge después de la fase 2.
    # Cada consulta abre su propia conexión HTTP a ClickHouse y acá no se toca
    # ActiveRecord. Best-effort: si falla, el reporte sale igual (sin las
    # columnas de relanzamiento) en vez de caerse entero; esa data es
    # complementaria.
    hilo_aristas = Thread.new do
      t = Time.now
      sql = format(Q_REPORTE_OPS_CV_PADRES, fecha_desde: fecha_desde, fecha_hasta: fecha_hasta)
      filas = ch.query(sql, timeout: 600)
      [filas, (Time.now - t).round(1)]
    rescue => e
      Rails.logger.warn("[ReporteOpsCv] fase 1c (padres de relanzamiento) falló: #{e.class}: #{e.message}")
      [nil, (Time.now - t).round(1)]
    end

    ids_sql = format(Q_REPORTE_OPS_CV_IDS, fecha_desde: fecha_desde, fecha_hasta: fecha_hasta)
    ids = ch.query(ids_sql, timeout: 600).map { |r| r["_id"].to_s }.reject(&:empty?)
    t1 = Time.now

    anotar = lambda do |fase2_seg, aristas, fase1c_seg|
      next unless metricas.is_a?(Hash)
      metricas[:fase1_seg]  = (t1 - t0).round(1)
      metricas[:fase2_seg]  = fase2_seg
      metricas[:fase1c_seg] = fase1c_seg
      metricas[:ids]        = ids.size
      metricas[:padres]     = aristas ? aristas.size : nil
    end

    if ids.empty?
      aristas, seg1c = hilo_aristas.value
      anotar.call(0.0, aristas, seg1c)
      return []
    end

    in_list = ids.map { |id| "'#{lit(id)}'" }.join(",") # v3.3.171: lit (quitar `'` dejaba pasar `\`)
    main_sql = format(Q_REPORTE_OPS_CV,
                      fecha_desde: fecha_desde, fecha_hasta: fecha_hasta,
                      booking_ids: in_list)
    # max_query_size alto: la lista IN puede pesar cientos de KB en rangos amplios.
    filas = ch.query(main_sql, timeout: 600, settings: { max_query_size: 500_000_000 })
    t2 = Time.now
    aristas, seg1c = hilo_aristas.value
    filas = ReporteOpsCvRelanzamiento.enriquecer(filas, aristas)
    anotar.call((t2 - t1).round(1), aristas, seg1c)
    Rails.logger.info("[ReporteOpsCv] fase1=#{(t1 - t0).round(1)}s (#{ids.size} ids) " \
                      "fase2=#{(t2 - t1).round(1)}s · fase1c=#{seg1c}s " \
                      "(#{aristas ? aristas.size : 'falló'} aristas) · relanzamiento=#{(Time.now - t2).round(2)}s")
    filas
  end

  Q_REPORTE_OPS_CV = <<~'SQL'
    WITH
        toDate('%{fecha_desde}') AS dat_inicio,
        toDate('%{fecha_hasta}') AS dat_fin,

        q_service_types AS (
            SELECT
                _id,
                multiIf(
                    JSONExtractString(name, 'es') IN (
                        'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
                        'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
                        'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada', 'Pidelo'
                    ), 'Pibox',
                    'Other'
                ) AS type
            FROM picapmongoprod.service_types FINAL
            WHERE JSONExtractString(name, 'es') IN (
                'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
                'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
                'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada', 'Pidelo'
            )
        ),

        -- v3.3.10: filter early - solo pasajeros Cruz Verde (~decenas de IDs)
        -- Esto reduce el universo de bookings de millones a miles ANTES del FINAL
        cv_passengers AS (
            SELECT _id AS _id, name AS name, company_id AS company_id
            FROM picapmongoprod.passengers FINAL
            WHERE company_id IN ('60bfe7d575970c0108014b12', '624dd6cdac8991004cafc881')
        ),

        cv_passenger_ids AS (
            SELECT _id FROM cv_passengers
        ),

        pibox_service_type_ids AS (
            SELECT _id FROM q_service_types
        ),

        -- v3.3.x: catálogo de SEDES (company_areas). NO hay FK booking→sede
        -- (owner_id viene vacío, bookings no tiene area_id), así que el puente
        -- es el NÚMERO compartido entre passengers.name ('402 Cruz Verde...')
        -- y company_areas.name ('COCV_402_Cruz Verde...'). Agrupamos por número
        -- y preferimos la fila COCV_ (la "activa" del admin, con dirección).
        cv_sedes AS (
            SELECT
                sede_num,
                argMax(sede_name_raw, is_cocv) AS sede_name
            FROM (
                SELECT
                    toUInt32OrZero(extract(name, '(\\d+)')) AS sede_num,
                    name                                    AS sede_name_raw,
                    if(name LIKE 'COCV%', 1, 0)             AS is_cocv
                FROM picapmongoprod.company_areas FINAL
                WHERE company_id IN ('60bfe7d575970c0108014b12', '624dd6cdac8991004cafc881')
                  AND extract(name, '(\\d+)') != ''
            )
            GROUP BY sede_num
        ),

        -- v3.3.120: sedes de Cruz Verde INTEGRACIÓN (60bfe7…) con coordenadas.
        -- En esta company el passenger es genérico ("Cruz Verde Integración") y
        -- NO trae el número de sede, así que el puente por número (cv_sedes) no
        -- aplica. El origen del booking (origin_geojson) se setea con las coords
        -- EXACTAS de la tienda, así que la sede se resuelve por cercanía (geoDistance).
        cv_sedes_geo AS (
            SELECT name AS sede_name, lat, lon
            FROM picapmongoprod.company_areas FINAL
            WHERE company_id = '60bfe7d575970c0108014b12'
              AND lat IS NOT NULL AND lon IS NOT NULL
        ),

        -- bookings con filter early via INNER JOIN ANTES del FINAL pesado
        raw_bookings_filtered AS (
            SELECT
                b._id                          AS _id,
                b.requested_service_type_id    AS requested_service_type_id,
                b.country_id                   AS country_id,
                b.passenger_id                 AS passenger_id,
                b.city_id                      AS city_id,
                b.relaunched_to_id             AS relaunched_to_id,
                b.scheduled_at                 AS scheduled_at,
                b.created_at                   AS created_at,
                b.status_cd                    AS status_cd,
                b.express_service              AS express_service,
                b.address                      AS address,
                b.events                       AS events,
                b.accepted_time                AS accepted_time,
                b.total_company_final_cost     AS total_company_final_cost,
                b.total_final_cost             AS total_final_cost,
                b.final_cost                   AS final_cost,
                b.estimated_traveled_distance  AS estimated_traveled_distance,
                b.driver_id                    AS driver_id,
                b.g_locality                   AS g_locality,
                b.g_sublocality_lv_1           AS g_sublocality_lv_1
            -- v3.3.120: filtrado por IN(_id) de la fase 1 → lookup por índice
            -- (bookings ordenada por _id), NO scan completo por passenger_id.
            FROM picapmongoprod.bookings AS b FINAL
            WHERE b._id IN (%{booking_ids})
              -- ⚠️ NO QUITAR: la fase 1 devuelve candidatos (corre sin FINAL, así
              -- que puede traer bookings cuya versión vieja caía en la ventana o
              -- no estaba relanzada todavía). Estos dos filtros, aplicados acá
              -- sobre la versión FINAL, son los que dejan el resultado idéntico
              -- al que daba la fase 1 con FINAL. Ver Q_REPORTE_OPS_CV_IDS.
              AND toDate(toTimeZone(ifNull(b.scheduled_at, b.created_at), 'America/Bogota'))
                  BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
              AND nullIf(trim(toString(b.relaunched_to_id)), '') IS NULL
        ),

        -- v3.3.120: para cada booking de Integración, la sede más cercana al
        -- origen. En la práctica dist=0 (el origen = coords de la tienda); el
        -- umbral evita atribuir sede si el origen no cae sobre una tienda.
        -- v3.3.121: umbral subido 50m -> 250m. El passenger de Integración es
        -- genérico (sin número), así que la sede SOLO se resuelve por cercanía;
        -- con 50m el geocoding/GPS del origen dejaba ~18% de servicios sin sede
        -- (coords presentes pero >50m de la tienda). argMin siempre elige la MÁS
        -- cercana => subir el umbral NO cambia matches existentes, solo rellena
        -- huérfanos; las tiendas CV rara vez están a <250m entre sí (sin riesgo
        -- de mala atribución).
        -- PERF: escanea SOLO bookings de Integración (subconjunto chico de CV),
        -- NO se cuelga del raw_bookings_filtered del camino caliente.
        integ_sede AS (
            SELECT
                bc.booking_id,
                argMin(sg.sede_name, geoDistance(bc.orig_lon, bc.orig_lat, sg.lon, sg.lat)) AS sede_name,
                min(geoDistance(bc.orig_lon, bc.orig_lat, sg.lon, sg.lat))                  AS dist_m
            FROM (
                SELECT
                    b._id AS booking_id,
                    arrayElement(JSONExtract(ifNull(b.origin_geojson, '{"coordinates":[0,0]}'), 'coordinates', 'Array(Float64)'), 1) AS orig_lon,
                    arrayElement(JSONExtract(ifNull(b.origin_geojson, '{"coordinates":[0,0]}'), 'coordinates', 'Array(Float64)'), 2) AS orig_lat
                FROM picapmongoprod.bookings AS b FINAL
                INNER JOIN (
                    SELECT _id FROM cv_passengers WHERE company_id = '60bfe7d575970c0108014b12'
                ) ip ON ip._id = b.passenger_id
                WHERE b._id IN (%{booking_ids})
                  AND NOT empty(b.origin_geojson)
            ) bc
            CROSS JOIN cv_sedes_geo sg
            GROUP BY bc.booking_id
            HAVING dist_m <= 250
        ),

        raw_countries  AS (SELECT _id, name FROM picapmongoprod.countries FINAL),
        raw_companies  AS (SELECT _id, name FROM picapmongoprod.companies FINAL),
        -- v3.3.x: lookup de nombre de piloto. FINAL + filtro por _id (llave
        -- primaria) = búsqueda por índice, NO escaneo de toda passengers.
        cv_drivers AS (
            SELECT _id, name
            FROM picapmongoprod.passengers FINAL
            WHERE _id IN (SELECT DISTINCT driver_id FROM raw_bookings_filtered WHERE driver_id != '')
        ),

        q_filtered_bookings_full AS (
            SELECT
                b._id                          AS _id,
                b.requested_service_type_id    AS requested_service_type_id,
                b.country_id                   AS country_id,
                b.passenger_id                 AS passenger_id,
                b.city_id                      AS city_id,
                b.relaunched_to_id             AS relaunched_to_id,
                b.scheduled_at                 AS scheduled_at,
                b.created_at                   AS created_at,
                b.status_cd                    AS status_cd,
                b.express_service              AS express_service,
                b.address                      AS address,
                b.events                       AS events,
                b.accepted_time                AS accepted_time,
                b.total_company_final_cost     AS total_company_final_cost,
                b.total_final_cost             AS total_final_cost,
                b.final_cost                   AS final_cost,
                b.estimated_traveled_distance  AS estimated_traveled_distance,
                st.type                        AS service_type,
                c.name                         AS country_name,
                p.name                         AS passenger_name,
                p.company_id                   AS passenger_company_id,
                compp.name                     AS company_name,
                b.driver_id                    AS driver_id,
                b.g_locality                   AS booking_g_locality,
                b.g_sublocality_lv_1           AS booking_g_sublocality_lv_1,
                drv.name                       AS driver_name
            FROM raw_bookings_filtered b
            INNER JOIN q_service_types st   ON st._id    = b.requested_service_type_id
            INNER JOIN raw_countries c      ON c._id     = b.country_id
            INNER JOIN cv_passengers p      ON p._id     = b.passenger_id
            INNER JOIN raw_companies compp  ON compp._id = p.company_id
            LEFT  JOIN cv_drivers    drv    ON drv._id   = b.driver_id
            WHERE st.type = 'Pibox'
        ),

        -- v3.3.6: vista delgada para los JOINs intermedios (solo _id)
        -- Esto reduce la hash table de 22 columnas → 1 columna, evitando OOM
        -- y permitiendo usar parallel_hash en lugar de grace_hash.
        q_filtered_bookings AS (
            SELECT _id FROM q_filtered_bookings_full
        ),

        -- v3.3.8: FINAL + INNER JOIN filter. FINAL hace merge streaming (low RAM),
        -- INNER JOIN limita scan a solo booking_ids relevantes.
        q_filtered_booking_stops AS (
            SELECT
                bs._id                AS _id,
                bs.booking_id         AS booking_id,
                bs.created_at         AS created_at,
                bs.updated_at         AS updated_at,
                bs.address            AS address,
                bs.address_geojson    AS address_geojson,
                bs.rend_geojson       AS rend_geojson,
                bs.is_return_stop     AS is_return_stop,
                bs.finished           AS finished,
                bs.rend_at            AS rend_at,
                bs.started_at         AS started_at,
                bs.g_country          AS g_country,
                bs.g_adm_area_lv_1    AS g_adm_area_lv_1,
                bs.g_adm_area_lv_2    AS g_adm_area_lv_2,
                bs.g_locality         AS g_locality,
                bs.g_neighborhood     AS g_neighborhood,
                bs.g_sublocality_lv_1 AS g_sublocality_lv_1
            FROM picapmongoprod.booking_stops AS bs FINAL
            INNER JOIN q_filtered_bookings AS qfb ON qfb._id = bs.booking_id
        ),

        q_filtered_packages AS (
            SELECT
                pk._id                       AS _id,
                pk.booking_id                AS booking_id,
                pk.booking_stop_id           AS booking_stop_id,
                pk.passenger_id              AS passenger_id,
                pk.company_id                AS company_id,
                pk.counter_delivery          AS counter_delivery,
                pk.created_at                AS created_at,
                pk.updated_at                AS updated_at,
                pk.indications               AS indications,
                pk.reference                 AS reference,
                pk.status_cd                 AS status_cd,
                pk.size_cd                   AS size_cd,
                pk.not_received_reason_cd    AS not_received_reason_cd,
                pk.canceled_pickup_reason_cd AS canceled_pickup_reason_cd,
                pk.picked_up                 AS picked_up,
                pk.rating_by_customer        AS rating_by_customer,
                pk.stop_before_return_id     AS stop_before_return_id,
                pk.declared_value            AS declared_value,
                pk.events                    AS events
            FROM picapmongoprod.packages AS pk FINAL
            INNER JOIN q_filtered_bookings AS qfb ON qfb._id = pk.booking_id
        ),

        q_filtered_dm_processed_events AS (
            -- ⚠️ FIX TIMEZONE: las columnas tms_* en dm_processed_events están
            -- tipadas como DateTime('America/Bogota') pero almacenan el wall-clock
            -- en UTC (bug del ETL Mongo→ClickHouse). Por eso un toTimeZone(...,
            -- 'America/Bogota') simple es no-op (la zona ya es Bogotá) y deja el
            -- +5h. Solución: reinterpretar el wall-clock como UTC y convertirlo a
            -- Bogotá -> toTimeZone(toDateTime(toString(x),'UTC'),'America/Bogota').
            -- El guard >= '1971-01-01' deja intactos NULL y centinelas epoch (que
            -- el resto de la query trata como "vacío") y evita parsear pre-1970.
            SELECT
                dpe.booking_id             AS booking_id,
                if(dpe.tms_accepted           >= toDateTime('1971-01-01'), toTimeZone(toDateTime(toString(dpe.tms_accepted),           'UTC'), 'America/Bogota'), dpe.tms_accepted)           AS tms_accepted,
                if(dpe.tms_arrived            >= toDateTime('1971-01-01'), toTimeZone(toDateTime(toString(dpe.tms_arrived),            'UTC'), 'America/Bogota'), dpe.tms_arrived)            AS tms_arrived,
                if(dpe.tms_picked_up          >= toDateTime('1971-01-01'), toTimeZone(toDateTime(toString(dpe.tms_picked_up),          'UTC'), 'America/Bogota'), dpe.tms_picked_up)          AS tms_picked_up,
                if(dpe.tms_arrived_to_deliver >= toDateTime('1971-01-01'), toTimeZone(toDateTime(toString(dpe.tms_arrived_to_deliver), 'UTC'), 'America/Bogota'), dpe.tms_arrived_to_deliver) AS tms_arrived_to_deliver,
                if(dpe.tms_dropped_off        >= toDateTime('1971-01-01'), toTimeZone(toDateTime(toString(dpe.tms_dropped_off),        'UTC'), 'America/Bogota'), dpe.tms_dropped_off)        AS tms_dropped_off
            FROM picapmongoprod.dm_processed_events AS dpe FINAL
            INNER JOIN q_filtered_bookings AS qfb ON qfb._id = dpe.booking_id
        ),

        q_booking_stops_precoord AS (
            SELECT
                bs._id AS booking_stop_raw_id,
                bs.booking_id, bs.created_at, bs.updated_at, bs.address,
                bs.is_return_stop, bs.finished, bs.rend_at, bs.started_at,
                bs.g_country, bs.g_adm_area_lv_1, bs.g_adm_area_lv_2,
                bs.g_locality, bs.g_neighborhood, bs.g_sublocality_lv_1,
                ifNull(arrayElement(JSONExtract(ifNull(bs.address_geojson, '{"coordinates":[0,0]}'), 'coordinates', 'Array(Float64)'), 2), 0) AS num_latitude,
                ifNull(arrayElement(JSONExtract(ifNull(bs.address_geojson, '{"coordinates":[0,0]}'), 'coordinates', 'Array(Float64)'), 1), 0) AS num_longitude,
                ifNull(arrayElement(JSONExtract(ifNull(bs.rend_geojson,    '{"coordinates":[0,0]}'), 'coordinates', 'Array(Float64)'), 2), 0) AS num_end_latitude,
                ifNull(arrayElement(JSONExtract(ifNull(bs.rend_geojson,    '{"coordinates":[0,0]}'), 'coordinates', 'Array(Float64)'), 1), 0) AS num_end_longitude,
                parseDateTimeBestEffortOrNull(nullIf(trim(toString(bs.rend_at)),    '')) AS parsed_rend_at,
                parseDateTimeBestEffortOrNull(nullIf(trim(toString(bs.started_at)),'')) AS parsed_started_at
            FROM q_filtered_booking_stops bs
        ),

        q_booking_stops AS (
            SELECT
                bs.booking_stop_raw_id AS booking_stop_id,
                bs.booking_id,
                toDate(toTimeZone(bs.created_at, 'America/Bogota'))   AS dat_created,
                toTimeZone(bs.created_at, 'America/Bogota')           AS tms_created,
                toTimeZone(bs.updated_at, 'America/Bogota')           AS tms_updated,
                bs.address                                             AS str_address,
                bs.num_latitude, bs.num_longitude,
                bs.num_end_latitude, bs.num_end_longitude,
                (toString(bs.is_return_stop) = 'true')                 AS flg_return_stop,
                (toString(bs.finished)       = 'true')                 AS flg_service_finished,
                if(
                    ifNull(bs.parsed_rend_at, be.tms_picked_up) IS NOT NULL
                    AND ifNull(bs.parsed_rend_at, be.tms_picked_up) >= toDateTime('1971-01-01'),
                    toTimeZone(ifNull(bs.parsed_rend_at, ifNull(be.tms_picked_up, bs.created_at)), 'America/Bogota'),
                    NULL
                ) AS tms_ended,
                if(
                    ifNull(
                        bs.parsed_started_at,
                        leadInFrame(ifNull(bs.parsed_rend_at, ifNull(be.tms_picked_up, bs.created_at)))
                        OVER (PARTITION BY bs.booking_id ORDER BY bs.created_at ASC)
                    ) IS NOT NULL
                    AND ifNull(
                        bs.parsed_started_at,
                        leadInFrame(ifNull(bs.parsed_rend_at, ifNull(be.tms_picked_up, bs.created_at)))
                        OVER (PARTITION BY bs.booking_id ORDER BY bs.created_at ASC)
                    ) >= toDateTime('1971-01-01'),
                    toTimeZone(
                        ifNull(
                            bs.parsed_started_at,
                            leadInFrame(ifNull(bs.parsed_rend_at, ifNull(be.tms_picked_up, bs.created_at)))
                            OVER (PARTITION BY bs.booking_id ORDER BY bs.created_at ASC)
                        ),
                        'America/Bogota'
                    ),
                    NULL
                ) AS tms_started,
                NULL AS booking_event_id,
                -- v3.3.122: desempate por _id. booking_stops.created_at tiene
                -- granularidad de 1 s y TODAS las paradas de una ruta se crean
                -- en el mismo segundo → el row_number quedaba arbitrario y el
                -- "Orden Parada" cambiaba entre ejecuciones (~10% de las filas).
                -- El _id de Mongo es monotónico por inserción y coincide con el
                -- orden real de la ruta (verificado contra rend_at), así que
                -- ordenar por (created_at, _id) devuelve la secuencia real.
                row_number() OVER (PARTITION BY bs.booking_id ORDER BY bs.created_at ASC, bs.booking_stop_raw_id ASC) AS num_sequence,
                count(*)     OVER (PARTITION BY bs.booking_id)                            AS num_total_stops,
                bs.g_country, bs.g_adm_area_lv_1, bs.g_adm_area_lv_2,
                bs.g_locality, bs.g_neighborhood, bs.g_sublocality_lv_1
            FROM q_booking_stops_precoord bs
            LEFT JOIN q_filtered_dm_processed_events be ON be.booking_id = bs.booking_id
        ),

        -- v3.3.7: mini-CTE para filtrar vw_dim_customers_pibox por booking_stop_id
        q_booking_stop_ids AS (
            SELECT booking_stop_id FROM q_booking_stops
        ),

        q_packages_with_events AS (
            SELECT _id AS package_id, events
            FROM q_filtered_packages
            WHERE events IS NOT NULL
                AND nullIf(trim(toString(events)), '') IS NOT NULL
        ),

        parsed_events AS (
            SELECT
                p.package_id,
                raw_event
            FROM q_packages_with_events p
            ARRAY JOIN JSONExtractArrayRaw(assumeNotNull(toString(p.events))) AS raw_event
            WHERE raw_event != ''
        ),

        final_events_collapsed AS (
            SELECT
                package_id,
                if(dt_created IS NOT NULL AND dt_created >= toDateTime('1971-01-01'),
                   toTimeZone(dt_created, 'America/Bogota'), NULL) AS tms_created,
                if(dt_updated IS NOT NULL AND dt_updated >= toDateTime('1971-01-01'),
                   toTimeZone(dt_updated, 'America/Bogota'), NULL) AS tms_updated,
                toFloat64OrZero(JSONExtractString(raw_event, 'status_cd')) AS status_cd
            FROM (
                SELECT
                    package_id, raw_event,
                    ifNull(
                        parseDateTimeBestEffortOrNull(nullIf(trim(JSONExtractString(raw_event, 'created_at')), '')),
                        parseDateTimeBestEffortOrNull(nullIf(trim(JSONExtractString(raw_event, 'updated_at')), ''))
                    ) AS dt_created,
                    parseDateTimeBestEffortOrNull(nullIf(trim(JSONExtractString(raw_event, 'updated_at')), '')) AS dt_updated
                FROM parsed_events
            )
        ),

        package_events_pivot AS (
            SELECT
                package_id,
                maxIf(tms_created, status_cd = 1) AS tms_picked_up,
                maxIf(tms_created, status_cd = 2) AS tms_delivered,
                maxIf(tms_created, status_cd = 3) AS tms_canceled,
                maxIf(tms_created, status_cd = 4) AS tms_not_received,
                maxIf(tms_created, status_cd = 5) AS tms_returned
            FROM final_events_collapsed
            GROUP BY package_id
        ),

        fs_solutions AS (
            SELECT
                ss._id        AS _id,
                ss.booking_id AS booking_id,
                ss.package_id AS package_id
            FROM picapmongoprod.service_type_specification_form_solutions AS ss FINAL
            INNER JOIN q_filtered_bookings AS qfb ON qfb._id = ss.booking_id
            WHERE nullIf(trim(toString(ss.package_id)), '') IS NOT NULL
        ),
        ff_field_solutions AS (
            SELECT
                fld.solution_form_id AS solution_form_id,
                fld.field_key        AS field_key,
                fld.photo_url        AS photo_url,
                fld.created_at       AS created_at
            FROM picapmongoprod.service_type_specification_form_field_solutions AS fld FINAL
            INNER JOIN fs_solutions AS fss ON fss._id = fld.solution_form_id
            WHERE fld.field_key IN ('destination_package_image', 'origin_package_image')
                AND nullIf(trim(toString(fld.photo_url)), '') IS NOT NULL
        ),
        qry_package_evidence_ranked AS (
            SELECT
                fs.booking_id, fs.package_id, ff.field_key, ff.photo_url,
                row_number() OVER (
                    PARTITION BY fs.booking_id, fs.package_id, ff.field_key
                    ORDER BY ff.created_at DESC
                ) AS rn
            FROM fs_solutions fs
            INNER JOIN ff_field_solutions ff ON fs._id = ff.solution_form_id
        ),

        qry_package_evidence AS (
            SELECT booking_id, package_id, field_key, photo_url
            FROM qry_package_evidence_ranked
            WHERE rn = 1
        ),

        q_packages AS (
            SELECT
                fc._id                                                    AS package_id,
                fc.booking_id,
                row_number() OVER (PARTITION BY fc.booking_id      ORDER BY fc.created_at) AS seq_booking,
                fc.booking_stop_id,
                row_number() OVER (PARTITION BY fc.booking_stop_id ORDER BY fc.created_at) AS seq_booking_stop,
                fc.passenger_id,
                ifNull(toString(fc.counter_delivery), 'false')            AS flg_is_counter_delivery_paid,
                toDate(toTimeZone(fc.created_at, 'America/Bogota'))       AS dat_created,
                toTimeZone(fc.created_at, 'America/Bogota')               AS tms_created,
                toTimeZone(fc.updated_at, 'America/Bogota')               AS tms_updated,
                pe.tms_picked_up,
                pe.tms_delivered,
                pe.tms_canceled,
                pe.tms_not_received,
                pe.tms_returned,
                fc.indications                                            AS str_indications,
                fc.reference,
                ifNull(fc.status_cd, -1)                                  AS package_status_cd,
                ifNull(toInt64OrZero(toString(fc.size_cd)), -1)           AS package_size_cd,
                ifNull(toInt64OrZero(toString(fc.not_received_reason_cd)), -1)   AS not_received_reason_cd,
                ifNull(toInt64OrZero(toString(fc.canceled_pickup_reason_cd)),-1) AS canceled_pickup_reason_cd,
                ifNull(toString(fc.picked_up), 'true')                    AS flg_picked_up,
                fc.company_id,
                toFloat64OrZero(toString(fc.rating_by_customer))          AS num_rating_by_customer,
                fc.stop_before_return_id,
                toFloat64OrZero(JSONExtractString(fc.declared_value, 'cents')) / 100        AS declared_value_amount,
                ifNull(upper(JSONExtractString(fc.declared_value, 'currency_iso')), 'N/A')  AS cur_declared_value,
                eori.photo_url                                            AS url_origin_package_image,
                edst.photo_url                                            AS url_destination_package_image,
                fc.events                                                 AS jsn_events
            FROM q_filtered_packages fc
            LEFT JOIN package_events_pivot pe
                ON fc._id = pe.package_id
            LEFT JOIN qry_package_evidence eori
                ON fc._id = eori.package_id AND fc.booking_id = eori.booking_id
                AND eori.field_key = 'origin_package_image'
            LEFT JOIN qry_package_evidence edst
                ON fc._id = edst.package_id AND fc.booking_id = edst.booking_id
                AND edst.field_key = 'destination_package_image'
        ),

        q_tiempos AS (
            SELECT
                b._id AS _id,
                toFloat64(multiIf(
                    be.tms_accepted IS NULL AND b.accepted_time > 0, toFloat64(b.accepted_time),
                    be.tms_accepted IS NOT NULL
                        AND be.tms_accepted <= toTimeZone(b.created_at, 'America/Bogota')
                        AND b.accepted_time > 0, toFloat64(b.accepted_time),
                    be.tms_accepted IS NOT NULL
                        AND be.tms_accepted >= toTimeZone(b.created_at, 'America/Bogota'),
                        toFloat64(greatest(0, dateDiff('second',
                            greatest(
                                ifNull(toTimeZone(b.scheduled_at, 'America/Bogota'), toTimeZone(b.created_at, 'America/Bogota')),
                                toTimeZone(b.created_at, 'America/Bogota')
                            ),
                            be.tms_accepted
                        ))),
                    toFloat64(0)
                )) AS bkn_tiempo_aceptacion,
                toFloat64(if(be.tms_accepted IS NOT NULL AND be.tms_arrived IS NOT NULL
                    AND be.tms_arrived >= be.tms_accepted,
                    dateDiff('second', be.tms_accepted, be.tms_arrived), 0)) AS bkn_tiempo_llegada,
                toFloat64(if(be.tms_accepted IS NOT NULL AND be.tms_arrived IS NOT NULL
                    AND be.tms_picked_up IS NOT NULL AND be.tms_picked_up >= be.tms_arrived,
                    dateDiff('second', be.tms_arrived, be.tms_picked_up), 0)) AS bkn_tiempo_recogida,
                toFloat64(if(be.tms_picked_up IS NOT NULL AND be.tms_arrived_to_deliver IS NOT NULL
                    AND be.tms_arrived_to_deliver >= be.tms_picked_up,
                    dateDiff('second', be.tms_picked_up, be.tms_arrived_to_deliver), 0)) AS bkn_tiempo_final_llegada_destino,
                toFloat64(if(be.tms_arrived_to_deliver IS NOT NULL AND be.tms_dropped_off IS NOT NULL
                    AND be.tms_dropped_off >= be.tms_arrived_to_deliver,
                    dateDiff('second', be.tms_arrived_to_deliver, be.tms_dropped_off), 0)) AS bkn_tiempo_final_entrega
            FROM q_filtered_bookings_full b
            LEFT JOIN q_filtered_dm_processed_events be ON be.booking_id = b._id
        ),

        base_final AS (
            SELECT
                b._id                                                AS uuid_booking,
                bs.booking_stop_id                                   AS id_parada,
                toTimeZone(b.created_at, 'America/Bogota')           AS iniciado,
                if(be.tms_accepted           >= toDateTime('1971-01-01'), be.tms_accepted,           NULL) AS asignado,
                if(be.tms_arrived            >= toDateTime('1971-01-01'), be.tms_arrived,            NULL) AS llego_al_origen,
                if(be.tms_picked_up          >= toDateTime('1971-01-01'), be.tms_picked_up,          NULL) AS salio_de_origen,
                if(be.tms_arrived_to_deliver >= toDateTime('1971-01-01'), be.tms_arrived_to_deliver, NULL) AS llego_donde_el_cliente,
                pck.package_id                                       AS id_paquete,
                if(pck.tms_delivered         >= toDateTime('1971-01-01'), pck.tms_delivered,         NULL) AS fecha_entrega_paquete,
                -- Estado del paquete en español, tal cual lo muestra la app Pibox
                -- (ref: "Estado: Paquete entregado"). Enum autoritativo:
                -- status_details['package_status_cd'] (= vw_dim_st_package):
                --   -1 Pending Status · 0 Waiting For Pick-Up · 1 Picked-Up
                --    2 Delivered · 3 Canceled · 4 Not Received · 5 Returned
                --
                -- 2026-07-31: se corrigen tres rótulos que no salían del catálogo
                -- (reportado sobre el servicio 6a4818aebdadb8f3016c5c48):
                --
                --   · 0 decía "Paquete no recolectado", pero son paquetes SIN
                --     ningún evento — todavía en espera de que los recojan
                --     (13.773 en julio, 0 con eventos). Usaba el mismo texto que
                --     el 3, así que dos estados distintos se leían igual.
                --
                --   · 3 decía "Paquete cancelado". En julio, 183.930 de 183.965
                --     (99,98%) traen el evento `3` como único evento, sin evento
                --     `1` de recolección: nunca se recogieron. Su motivo sale de
                --     canceled_pickup_reason_cd, que es el enum de cancelación DE
                --     RECOLECCIÓN (Not Available / Wrong Address / Closed) — por
                --     eso la app los muestra como "Paquete no recolectado".
                --     Los pocos que sí se recogieron antes de cancelarse
                --     (secuencia 1>4>5>3) siguen diciendo "Paquete cancelado";
                --     se distinguen por el evento de recolección, no por el flag
                --     packages.picked_up, que viene en 'false' aun habiendo
                --     evento `1` y no es confiable.
                --
                --   · 15 decía "Paquete no visitado". El código NO existe en el
                --     catálogo (status_details solo llega hasta el 5), así que se
                --     caracterizó con datos de julio: los 211 casos tienen evento
                --     `1` y foto de evidencia en ORIGEN, y CERO de los 211 tiene
                --     foto en destino (contra 156.484/156.239 de los entregados).
                --     199 de 211 tienen el booking en status 100 = Canceled By
                --     Driver. Otros 115 paquetes pasan por el evento `15` camino
                --     a un `5` (secuencia 1>15>5, devuelto). Es decir: el piloto
                --     recogió la mercancía y nunca la entregó.
                --     ⚠️ La app Pibox muestra estos paquetes como "Paquete
                --     entregado" — es incorrecto (no hay evidencia de entrega) y
                --     probablemente sea su texto por defecto para un código que
                --     tampoco reconoce. No replicar ese rótulo aquí.
                multiIf(
                    toInt64(pck.package_status_cd) = -1, 'Estado pendiente',
                    toInt64(pck.package_status_cd) =  0, 'Paquete en espera de recolección',
                    toInt64(pck.package_status_cd) =  1, 'Paquete recolectado',
                    toInt64(pck.package_status_cd) =  2, 'Paquete entregado',
                    toInt64(pck.package_status_cd) =  3,
                        if(ifNull(pck.tms_picked_up >= toDateTime('1971-01-01'), 0),
                           'Paquete cancelado',
                           'Paquete no recolectado'),
                    toInt64(pck.package_status_cd) =  4, 'Paquete no entregado',
                    toInt64(pck.package_status_cd) =  5, 'Paquete devuelto',
                    toInt64(pck.package_status_cd) = 15, 'Paquete recolectado sin entregar',
                    concat('Estado [', toString(pck.package_status_cd), ']')
                ) AS descripcion,
                if(pck.tms_returned     >= toDateTime('1971-01-01'), pck.tms_returned,     NULL) AS fecha_devolucion_paquete,
                if(pck.tms_canceled     >= toDateTime('1971-01-01'), pck.tms_canceled,     NULL) AS fecha_cancelacion_paquete,
                if(pck.tms_not_received >= toDateTime('1971-01-01'), pck.tms_not_received, NULL) AS fecha_paquete_no_recibido,
                multiIf(
                    b.status_cd IN (4, 107, 108),             'Finalizado',
                    b.status_cd IN (100, 102, 103, 104, 105), 'Cancelado',
                    b.status_cd = 101,                        'Expirado',
                    concat('Status [', toString(b.status_cd), '] - Sin clasificar')
                ) AS estado,
                -- v3.3.122: "estado" en la nomenclatura del archivo del CLIENTE
                -- (Cruz Verde / Tableau). Es la MISMA data, solo cambia cómo se
                -- nombran los status_cd 200/201/202 ("Waiting for Activation" /
                -- "Optimizing" / "Optimized" según status_details.booking_status_cd),
                -- que en el reporte que CV recibe hoy aparecen como "Enrutado" y
                -- en el nuestro caían en "Status [202] - Sin clasificar".
                -- Columna aparte para NO alterar la hoja Data Interna.
                multiIf(
                    b.status_cd IN (4, 107, 108),             'Finalizado',
                    b.status_cd IN (100, 102, 103, 104, 105), 'Cancelado',
                    b.status_cd = 101,                        'Expirado',
                    b.status_cd IN (200, 201, 202),           'Enrutado',
                    concat('Status [', toString(b.status_cd), '] - Sin clasificar')
                ) AS estado_cliente,
                -- v3.3.122: "Descripcion" tal cual la trae el archivo del cliente:
                -- el MOTIVO en inglés (vacío cuando no hubo problema), no el estado
                -- del paquete en español que usamos internamente.
                --   · Cancelado          -> nombre del booking_status_cd
                --   · Finalizado fallido -> package_not_received_reason_cd
                --                           (o canceled_pickup_reason_cd)
                -- El motivo SOLO se muestra cuando hubo problema (cancelado o
                -- finalizado fallido); en el resto va vacío, igual que el archivo
                -- que CV recibe hoy. Validado contra PiboxSemanal.xlsx (abril
                -- 2026): 30.618/30.618 filas idénticas en esta columna.
                multiIf(
                    b.status_cd = 100, 'Canceled By Driver',
                    b.status_cd = 102, 'Canceled By Passenger',
                    b.status_cd = 103, 'Canceled By Store',
                    b.status_cd = 104, 'Canceled By Ops',
                    b.status_cd = 105, 'Canceled By Insufficient Funds',
                    NOT (b.status_cd IN (4, 107, 108) AND pck.package_status_cd != 2), '',
                    pck.not_received_reason_cd    = 0, 'None',
                    pck.not_received_reason_cd    = 1, 'Incorrect Address',
                    pck.not_received_reason_cd    = 2, 'Rejected By Client',
                    pck.not_received_reason_cd    = 3, 'Missing Client',
                    pck.not_received_reason_cd    = 4, 'Client Does Not Have Money',
                    pck.canceled_pickup_reason_cd = 0, 'Not Available',
                    pck.canceled_pickup_reason_cd = 1, 'Wrong Address',
                    pck.canceled_pickup_reason_cd = 2, 'Closed',
                    ''
                ) AS descripcion_cliente,
                'NO' AS programado,
                multiIf(
                    toString(b.express_service) = 'true',  'Same Day',
                    toString(b.express_service) = 'false', 'Next Day',
                    'Other'
                ) AS next_day,
                if(b.status_cd IN (4, 107, 108) AND pck.package_status_cd != 2, 'SI', 'NO') AS finalizado_fallido,
                if(be.tms_dropped_off >= toDateTime('1971-01-01'), be.tms_dropped_off, NULL) AS finalizo_servicio,
                replaceRegexpAll(pck.reference,             '[\\n\\r]', ' ') AS num_orden,
                replaceRegexpAll(b.passenger_name,          '[\\n\\r]', ' ') AS nombre_usuario,
                JSONExtractString(cty.name, 'es')                            AS ciudad,
                replaceRegexpAll(b.address,                 '[\\n\\r]', ' ') AS direccion_origen,
                replaceRegexpAll(trimRight(bs.str_address), '[\\n\\r]', ' ') AS direccion_de_destino,
                bs.flg_return_stop                                            AS parada_de_regreso,
                replaceRegexpAll(
                    ifNull(cus.txt_name,  trim(assumeNotNull(splitByString('-', ifNull(pck.str_indications, '')))[1])),
                    '[\\n\\r]', ' '
                ) AS nombre_cliente,
                replaceRegexpAll(
                    ifNull(cus.txt_phone, trim(assumeNotNull(splitByString('-', ifNull(pck.str_indications, '')))[2])),
                    '[\\n\\r]', ' '
                ) AS telefono_cliente,
                -- v3.3.123: "Razón de la no entrega" en español, derivada de
                -- packages.not_received_reason_cd (ya cargado en q_packages).
                -- Mapeo espejo del enum Pibox (mismo que descripcion_cliente):
                --   0 None · 1 Incorrect Address · 2 Rejected By Client
                --   3 Missing Client · 4 Client Does Not Have Money
                -- null/-1 (sin motivo) y cualquier otro caen en 'Ninguna', igual
                -- que el 0, para reflejar el archivo del cliente (la mayoría de
                -- paquetes entregados traen 'Ninguna'). Reemplaza a la columna
                -- "telefono_cliente" en la hoja Data Interna.
                caseWithExpression(
                    toInt64(pck.not_received_reason_cd),
                    1, 'Direccion Incorrecta',
                    2, 'Rechazado por cliente',
                    3, 'Cliente Ausente',
                    4, 'Cliente sin dinero',
                    'Ninguna'
                ) AS razon_no_entrega,
                0 AS duracion_espera,
                0 AS duracion_servicio_copy,
                -- v3.3.156: instante (epoch UTC) de la PRIMERA aceptación (evento 20)
            -- del booking. Con esto y el cierre del padre (fase 1c) el loader
            -- arma en Ruby el hueco de relanzamiento. Por array y no con regex:
            -- 'event_cd":20' también matcheaba el evento 202. NULL si nunca se
            -- aceptó (expirado / cancelado antes de asignar).
            arrayFilter(
                t -> t.1 = 20 AND t.2 > toDateTime('1971-01-01'),
                arrayMap(
                    x -> (toInt32(JSONExtractInt(x, 'event_cd')),
                          parseDateTimeBestEffortOrZero(JSONExtractString(x, 'created_at'))),
                    JSONExtractArrayRaw(ifNull(b.events, '[]'))
                )
            ) AS evs_acept,
            if(
                length(evs_acept) > 0,
                toUnixTimestamp(arrayMin(t -> t.2, evs_acept)),
                NULL
            ) AS ev_aceptado_ts,
            toFloat64(0) / 60 AS min_tiempo_de_relanzamiento_min,
                (
                    toFloat64(t.bkn_tiempo_aceptacion) +
                    toFloat64(t.bkn_tiempo_llegada)    +
                    toFloat64(t.bkn_tiempo_recogida)   +
                    toFloat64(t.bkn_tiempo_final_llegada_destino)
                ) / 60 AS min_tiempo_de_servicio,
                round(bs.num_latitude,  3) AS latitud,
                round(bs.num_longitude, 3) AS longitud,
                coalesce(nullIf(sed.sede_name, ''), isede.sede_name, '') AS sede,
                ifNull(
                    toFloat64OrZero(JSONExtractString(b.total_company_final_cost, 'cents')) / 100,
                    ifNull(
                        toFloat64OrZero(JSONExtractString(b.total_final_cost,     'cents')) / 100,
                        toFloat64OrZero(JSONExtractString(b.final_cost,           'cents')) / 100
                    )
                ) AS costo_servicio,
                toFloat64OrZero(toString(b.estimated_traveled_distance)) / 1000 AS distancia_km,
                toFloat64(t.bkn_tiempo_llegada) / 60 AS llegada_a_origen_min,
                bs.num_sequence AS orden_parada,
                pck.declared_value_amount AS valor_declarado,
                b.company_name AS nombre_empresa,
                b.driver_id    AS id_piloto,
                b.driver_name  AS nombre_piloto,
                coalesce(nullIf(b.booking_g_locality, ''), b.booking_g_sublocality_lv_1) AS localidad_origen,
                coalesce(nullIf(bs.g_locality, ''), bs.g_sublocality_lv_1)               AS localidad_destino
            FROM q_booking_stops bs
            INNER JOIN q_filtered_bookings_full b ON b._id = bs.booking_id
            LEFT JOIN (
                SELECT cus_v.id_booking_stop AS id_booking_stop,
                       cus_v.txt_name        AS txt_name,
                       cus_v.txt_phone       AS txt_phone
                FROM picapmongoprod.vw_dim_customers_pibox AS cus_v FINAL
                INNER JOIN q_booking_stop_ids AS bsids
                    ON bsids.booking_stop_id = cus_v.id_booking_stop
                WHERE cus_v.seq_booking_stop = 1
            ) cus ON bs.booking_stop_id = cus.id_booking_stop
            LEFT JOIN q_packages pck ON pck.booking_stop_id = bs.booking_stop_id
            LEFT JOIN (SELECT _id, name FROM picapmongoprod.cities FINAL) cty ON b.city_id = cty._id
            -- v3.3.x: los JOIN a vw_dim_st_package / _canceled_pickup / _not_received
            -- se eliminaron: `descripcion` ahora deriva el estado directo de
            -- pck.package_status_cd (caseWithExpression), sin tablas de dimensión.
            LEFT JOIN q_filtered_dm_processed_events be ON be.booking_id = b._id
            LEFT JOIN q_tiempos t ON t._id = b._id
            LEFT JOIN cv_sedes sed ON sed.sede_num = toUInt32OrZero(extract(b.passenger_name, '^(\\d+)'))
            LEFT JOIN integ_sede isede ON isede.booking_id = b._id
        ),

        base_final_ranked AS (
            SELECT
                *,
                row_number() OVER (
                    PARTITION BY id_paquete
                    ORDER BY
                        if(finalizo_servicio IS NULL, 1, 0) ASC,
                        finalizo_servicio DESC,
                        fecha_entrega_paquete DESC,
                        iniciado DESC
                ) AS rn_dedup
            FROM base_final
            WHERE id_paquete IS NOT NULL
        )
    SELECT
        uuid_booking, id_parada, iniciado, asignado, llego_al_origen,
        salio_de_origen, llego_donde_el_cliente, id_paquete,
        fecha_entrega_paquete, descripcion, estado_cliente, descripcion_cliente,
        fecha_devolucion_paquete,
        fecha_cancelacion_paquete, fecha_paquete_no_recibido, estado,
        programado, next_day, finalizado_fallido, finalizo_servicio,
        num_orden, nombre_usuario, nombre_empresa, id_piloto, nombre_piloto,
        ciudad, localidad_origen, localidad_destino, direccion_origen,
        direccion_de_destino, parada_de_regreso, nombre_cliente,
        telefono_cliente, razon_no_entrega, duracion_espera, duracion_servicio_copy,
        ev_aceptado_ts,
        min_tiempo_de_relanzamiento_min, min_tiempo_de_servicio,
        latitud, longitud, sede, costo_servicio,
        distancia_km, llegada_a_origen_min, orden_parada, valor_declarado
    FROM base_final_ranked
    WHERE rn_dedup = 1
    ORDER BY iniciado, uuid_booking
    SETTINGS join_algorithm = 'parallel_hash', max_threads = 8, max_bytes_before_external_sort = 4000000000, max_bytes_before_external_group_by = 4000000000
  SQL

  Q_DISPERSIONES = <<~'SQL'
    WITH filtered_wat AS (
        SELECT *
        FROM picapmongoprod.wallet_account_transactions FINAL
        WHERE _type = 'WalletAccountDriverBalanceTransactionDaviplataCashOut'
          AND toDate(toTimeZone(created_at, 'America/Bogota'))
              BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    )
    SELECT DISTINCT
        toString(wat._id)                                                 AS id_tx,
        toString(toDate(toTimeZone(wat.created_at, 'America/Bogota')))    AS fecha_tx,
        ifNull(JSONExtractFloat(wat.amount, 'cents') / 100, 0)            AS valor,
        wat._type                                                         AS tipo_tx,
        toString(comp._id)                                                AS company_id,
        comp.name                                                         AS company_name,
        CASE
            WHEN toString(comp._id) IN (
                '5f9b1847dc3d1101c7ece86c',
                '5e908acb4f75ba007912a4fd'
            ) THEN 'Dispersión Recaudo'
            ELSE 'Dispersión Garantía'
        END                                                               AS tipo_dispersion
    FROM filtered_wat wat
    INNER JOIN picapmongoprod.wallet_accounts wa ON wa._id = wat.account_id
    INNER JOIN picapmongoprod.companies comp     ON comp._id = wa.company_id
    ORDER BY fecha_tx DESC, id_tx
    LIMIT 50000
  SQL

  # v3.3.23: Bonos de Ayuda Voluntaria
  # WalletAccountTransactionBookingHelpBonus = "bono de ayuda" entre passenger.
  # UNION ALL de 2 sub-queries: masivo (wallet_accounts.company_id vacío) y
  # corporativo (con company_id). Devuelve 1 fila por transacción con campos
  # para clasificarla y detectar incoherencias.
  Q_BONOS_AYUDA_VOLUNTARIA = <<~'SQL'
    WITH
        q_wat_base AS (
            SELECT
                _id, booking_id, account_id, _type, created_at,
                description, daviplata_response, from_trump, reverted_to_id,
                custom_message, amount
            FROM picapmongoprod.wallet_account_transactions FINAL
            WHERE toDate(toTimeZone(created_at, 'America/Bogota'))
                  BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
              AND _type IN ('WalletAccountTransactionBookingHelpBonus')
              AND JSONExtractString(amount, 'currency_iso') = 'COP'
        ),
        q_account_ids AS (
            SELECT DISTINCT account_id FROM q_wat_base
        ),
        q_wallet_accounts AS (
            SELECT _id, type_cd, passenger_id, company_id
            FROM picapmongoprod.wallet_accounts FINAL
            WHERE _id IN (SELECT account_id FROM q_account_ids)
        ),
        q_passengers AS (
            SELECT _id, g_country FROM picapmongoprod.passengers_w_data FINAL
        ),
        q_companies AS (
            SELECT _id, name FROM picapmongoprod.companies FINAL
        )
    SELECT
        wat._id                                                              AS id_transaccion,
        p._id                                                                AS id_passenger,
        toDate(toTimeZone(wat.created_at, 'America/Bogota'))                 AS fecha,
        ''                                                                   AS company_id,
        ''                                                                   AS company_name,
        wa.type_cd                                                           AS type_cd,
        wat._type                                                            AS tipo_tx,
        CAST(JSONExtractString(wat.amount, 'cents') AS Float64) / 100        AS monto_cop,
        wat.description                                                      AS descripcion,
        multiIf(
            wat.description IN (
                'Has recibido una ayuda por mensajería!',
                'Reverso de Has recibido una ayuda por mensajería!'
            ),
            'masivo pibox',
            'masivo picap'
        )                                                                    AS wallet_type,
        wat.daviplata_response                                               AS daviplata_response,
        ifNull(p.g_country, '')                                              AS pais,
        ifNull(toString(wat.from_trump), '')                                 AS from_trump,
        ifNull(toString(wat.reverted_to_id), '')                             AS reverted_to_id,
        ifNull(wat.custom_message, '')                                       AS custom_message
    FROM q_wat_base AS wat
    INNER JOIN q_wallet_accounts AS wa ON wa._id = wat.account_id
    INNER JOIN q_passengers      AS p  ON p._id  = wa.passenger_id
    WHERE wa.company_id = ''

    UNION ALL

    SELECT
        wat._id                                                              AS id_transaccion,
        wa.passenger_id                                                      AS id_passenger,
        toDate(toTimeZone(wat.created_at, 'America/Bogota'))                 AS fecha,
        comp._id                                                             AS company_id,
        comp.name                                                            AS company_name,
        wa.type_cd                                                           AS type_cd,
        wat._type                                                            AS tipo_tx,
        CAST(JSONExtractString(wat.amount, 'cents') AS Float64) / 100        AS monto_cop,
        wat.description                                                      AS descripcion,
        'corporativo pibox'                                                  AS wallet_type,
        wat.daviplata_response                                               AS daviplata_response,
        ''                                                                   AS pais,
        ''                                                                   AS from_trump,
        ''                                                                   AS reverted_to_id,
        ''                                                                   AS custom_message
    FROM q_wat_base AS wat
    INNER JOIN q_wallet_accounts AS wa  ON wa._id    = wat.account_id
    INNER JOIN q_companies       AS comp ON comp._id = wa.company_id
    WHERE wa.company_id != ''

    ORDER BY fecha DESC, id_transaccion
    SETTINGS join_algorithm = 'parallel_hash', max_threads = 8, max_memory_usage = 12000000000
  SQL

  # v3.3.24: MINTIC — reporte trimestral de bookings B2B Pibox.
  # v3.3.24-rc3: OPTIMIZACIÓN — push-down de filtros de fecha antes de FINAL,
  # remoción de envoltorios `(SELECT * FROM ... FINAL)` que forzaban full-scan,
  # grace_hash en vez de parallel_hash (menos memoria, spill a disco).
  # Devuelve todas las columnas necesarias para construir el Informe General
  # (cruce con facturas extraídas del Drive vía NIT + período de fechas).
  # Parámetros: %{fecha_desde}, %{fecha_hasta} (formato YYYY-MM-DD).
  Q_MINTIC = <<~'SQL'
    WITH q_service_types AS (
      SELECT
        _id,
        CASE
          WHEN name_es IN (
            'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor
', 'Moto favor',
            'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
            'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
          ) THEN 'Pibox'
          ELSE 'Other'
        END AS type
      FROM picapmongoprod.service_types
      WHERE name_es != 'Test'
    ),
    q_country_co AS (
      SELECT _id FROM picapmongoprod.countries
      WHERE JSONExtractString(name, 'es') = 'Colombia'
    ),
    -- 1 solo scan de bookings con TODOS los filtros aplicados. La operacion
    -- mas cara — solo se hace una vez. Las CTEs hijas referencian q_bookings_full.
    --
    -- v3.3.173: SIN FINAL y con PREWHERE sobre el índice de salto
    -- idx_effective_date = toDate(coalesce(scheduled_at, created_at)). Antes era
    -- `bookings FINAL` + `toDate(toTimeZone(coalesce(...)))`: FINAL apaga el
    -- PREWHERE automático y el toTimeZone no calza con la expresión del índice,
    -- así que se leía la tabla ENTERA — y como ClickHouse inlinea el CTE en cada
    -- referencia (6), seis veces. El 3T 2026 pasó los 240 s (TIMEOUT_EXCEEDED).
    -- El filtro va duplicado (ver Q_REPORTE_OPS_CV_IDS): el ±1 día calza con el
    -- índice y poda gránulos; el de hora Bogotá se re-aplica abajo sobre la
    -- versión vigente. Las versiones del documento se colapsan con argMax por
    -- _sdc_batched_at (lo que haría FINAL), y los filtros de estado, relanzado,
    -- empresa, servicio y país van DESPUÉS del argMax para decidir con la
    -- versión vigente. ⚠️ Alias v_* para no pisar las columnas del WHERE
    -- (ILLEGAL_AGGREGATION).
    q_bookings_full AS (
      SELECT
        b._id AS _id,
        b.v_company_id AS company_id, b.v_country_id AS country_id,
        b.v_requested_service_type_id AS requested_service_type_id,
        b.v_passenger_id AS passenger_id, b.v_driver_id AS driver_id,
        b.v_served_vehicle_type_id AS served_vehicle_type_id, b.v_city_id AS city_id,
        b.v_cost_center_id AS cost_center_id, b.v_payment_method_cd AS payment_method_cd,
        b.v_scheduled_at AS scheduled_at, b.v_created_at AS created_at, b.v_status_cd AS status_cd,
        b.v_address AS address, b.v_end_address AS end_address,
        b.v_estimated_traveled_distance AS estimated_traveled_distance,
        b.v_traveled_distance AS traveled_distance, b.v_traveled_time AS traveled_time,
        b.v_company_final_cost AS company_final_cost,
        b.v_total_company_final_cost AS total_company_final_cost,
        b.v_final_cost AS final_cost, b.v_additional_final_cost AS additional_final_cost,
        b.v_dispute_final_cost AS dispute_final_cost, b.v_total_final_cost AS total_final_cost,
        b.v_additional_company_final_cost AS additional_company_final_cost,
        b.v_dispute_company_final_cost AS dispute_company_final_cost,
        b.v_amount_charged_to_company_wallet AS amount_charged_to_company_wallet,
        b.v_express_service AS express_service, b.v_return_to_origin AS return_to_origin
      FROM (
        SELECT
          _id,
          argMax(company_id,                    _sdc_batched_at) AS v_company_id,
          argMax(country_id,                    _sdc_batched_at) AS v_country_id,
          argMax(requested_service_type_id,     _sdc_batched_at) AS v_requested_service_type_id,
          argMax(passenger_id,                  _sdc_batched_at) AS v_passenger_id,
          argMax(driver_id,                     _sdc_batched_at) AS v_driver_id,
          argMax(served_vehicle_type_id,        _sdc_batched_at) AS v_served_vehicle_type_id,
          argMax(city_id,                       _sdc_batched_at) AS v_city_id,
          argMax(cost_center_id,                _sdc_batched_at) AS v_cost_center_id,
          argMax(payment_method_cd,             _sdc_batched_at) AS v_payment_method_cd,
          argMax(scheduled_at,                  _sdc_batched_at) AS v_scheduled_at,
          argMax(created_at,                    _sdc_batched_at) AS v_created_at,
          argMax(status_cd,                     _sdc_batched_at) AS v_status_cd,
          argMax(relaunched_to_id,              _sdc_batched_at) AS v_relaunched_to_id,
          argMax(address,                       _sdc_batched_at) AS v_address,
          argMax(end_address,                   _sdc_batched_at) AS v_end_address,
          argMax(estimated_traveled_distance,   _sdc_batched_at) AS v_estimated_traveled_distance,
          argMax(traveled_distance,             _sdc_batched_at) AS v_traveled_distance,
          argMax(traveled_time,                 _sdc_batched_at) AS v_traveled_time,
          argMax(company_final_cost,            _sdc_batched_at) AS v_company_final_cost,
          argMax(total_company_final_cost,      _sdc_batched_at) AS v_total_company_final_cost,
          argMax(final_cost,                    _sdc_batched_at) AS v_final_cost,
          argMax(additional_final_cost,         _sdc_batched_at) AS v_additional_final_cost,
          argMax(dispute_final_cost,            _sdc_batched_at) AS v_dispute_final_cost,
          argMax(total_final_cost,              _sdc_batched_at) AS v_total_final_cost,
          argMax(additional_company_final_cost, _sdc_batched_at) AS v_additional_company_final_cost,
          argMax(dispute_company_final_cost,    _sdc_batched_at) AS v_dispute_company_final_cost,
          argMax(amount_charged_to_company_wallet, _sdc_batched_at) AS v_amount_charged_to_company_wallet,
          argMax(express_service,               _sdc_batched_at) AS v_express_service,
          argMax(return_to_origin,              _sdc_batched_at) AS v_return_to_origin
        FROM picapmongoprod.bookings
        PREWHERE toDate(coalesce(scheduled_at, created_at))
                 BETWEEN toDate('%{fecha_desde}') - 1 AND toDate('%{fecha_hasta}') + 1
        GROUP BY _id
      ) AS b
      WHERE b.v_status_cd IN (4, 107, 108)
        AND nullIf(trim(b.v_relaunched_to_id), '') IS NULL
        AND b.v_company_id IS NOT NULL AND b.v_company_id != ''
        AND toDate(toTimeZone(coalesce(b.v_scheduled_at, b.v_created_at), 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
        AND b.v_requested_service_type_id IN (SELECT _id FROM q_service_types WHERE type = 'Pibox')
        AND b.v_country_id IN (SELECT _id FROM q_country_co)
    ),
    -- alias para compatibilidad con el SELECT final.
    q_filtered_bookings AS (
      SELECT b._id AS booking_id, b.* FROM q_bookings_full AS b
    ),
    q_transactions AS (
      SELECT
        wat.v_booking_id AS booking_id,
        JSONExtractString(wat.v_amount, 'currency_iso') AS currency,
        SUM(if(wat.v_type = 'WalletAccountTransactionCommissionDriverPayment', -toFloat64OrZero(JSONExtractString(wat.v_amount, 'cents')) / 100, 0)) AS driver,
        SUM(if(wat.v_type = 'WalletAccountTransactionCommissionCompanyPayment', -toFloat64OrZero(JSONExtractString(wat.v_amount, 'cents')) / 100, 0)) AS company,
        SUM(if(wat.v_type = 'WalletAccountTransactionBookingDriverPayment', toFloat64OrZero(JSONExtractString(wat.v_amount, 'cents')) / 100, 0)) AS booking_driver_payment
      -- v3.3.173: sin FINAL (que leía la historia completa de wat) y con piso de
      -- created_at: un pago no puede ser anterior a su booking. booking_id,
      -- _type y created_at no cambian entre versiones de una transacción, así
      -- que filtrar antes del argMax es seguro; el argMax colapsa versiones.
      FROM (
        SELECT
          _id,
          argMax(booking_id, _sdc_batched_at) AS v_booking_id,
          argMax(_type,      _sdc_batched_at) AS v_type,
          argMax(amount,     _sdc_batched_at) AS v_amount
        FROM picapmongoprod.wallet_account_transactions
        PREWHERE created_at >= toDateTime('%{fecha_desde}') - INTERVAL 120 DAY
        WHERE booking_id IN (SELECT _id FROM q_bookings_full)
          AND _type IN (
            'WalletAccountTransactionCommissionDriverPayment',
            'WalletAccountTransactionCommissionCompanyPayment',
            'WalletAccountTransactionBookingDriverPayment')
        GROUP BY _id
      ) AS wat
      GROUP BY booking_id, currency
    ),
    q_packages AS (
      SELECT DISTINCT
        pck._id, pck.booking_id, pck.reference, pck.declared_value,
        pck.status_cd, pck.counter_delivery
      FROM picapmongoprod.packages AS pck FINAL
      WHERE pck.booking_id IN (SELECT _id FROM q_bookings_full)
    ),
    -- 1 scan de passengers_w_data filtrando por (passenger_id ∪ driver_id).
    q_passengers_all AS (
      SELECT DISTINCT p._id, p.name, p.company_id, p.document_type, p.cod_identification
      FROM picapmongoprod.passengers_w_data AS p FINAL
      WHERE p._id IN (
        SELECT passenger_id FROM q_bookings_full
        UNION DISTINCT
        SELECT driver_id    FROM q_bookings_full WHERE driver_id IS NOT NULL
      )
    ),
    q_passengers_p AS (
      SELECT _id, name, company_id FROM q_passengers_all
    ),
    q_passengers_d AS (
      SELECT _id, name, document_type, cod_identification FROM q_passengers_all
    ),
    q_passengers_k AS (
      SELECT DISTINCT k._id, k.name
      FROM picapmongoprod.passengers_w_data AS k FINAL
      WHERE k._id IN (
        SELECT commercial_manager_id
        FROM picapmongoprod.companies
        WHERE _id IN (SELECT company_id FROM q_bookings_full WHERE company_id != '')
          AND commercial_manager_id IS NOT NULL
      )
    )
    SELECT DISTINCT
      b._id AS Booking_ID,
      ifNull(b.company_id, p.company_id) AS Company_ID,
      toDate(toTimeZone(coalesce(b.scheduled_at, b.created_at), 'America/Bogota')) AS Fecha_VERDADERA,
      toTimeZone(b.created_at, 'America/Bogota') AS Date_Time,
      toTimeZone(b.scheduled_at, 'America/Bogota') AS Scheduled_Time,
      JSONExtractString(cit.name, 'es') AS Ciudad,
      comp.name AS Nombre_Compania,
      p.name AS Usuario_Tienda,
      replaceAll(pck.reference, '\n', '-') AS Package_Reference_Numbers,
      toString(toFloat64OrZero(JSONExtractString(pck.declared_value, 'cents')) / 100) AS Package_Declared_Value,
      CASE pck.status_cd
        WHEN -1 THEN 'Pending_Status'
        WHEN 0  THEN 'Waiting_For_Pick-Up'
        WHEN 1  THEN 'Picked-Up'
        WHEN 2  THEN 'Delivered'
        WHEN 3  THEN 'Canceled'
        WHEN 4  THEN 'Not_Received'
        WHEN 5  THEN 'Returned'
        WHEN 15 THEN 'No_visitado'
        ELSE 'Other'
      END AS Estado_Paquete,
      CASE WHEN lower(pck.counter_delivery) = 'true' THEN 'SI' ELSE 'NO' END AS Contraentrega,
      replaceAll(b.address, '\n', '-') AS Direccion_Salida,
      replaceAll(b.end_address, '\n', '-') AS Direccion_Entrega,
      if(b.estimated_traveled_distance <> 0, b.estimated_traveled_distance, b.traveled_distance) AS Distancia_Recorrida,
      b.traveled_time AS Traveled_Time,
      ifNull(toFloat64OrZero(JSONExtractString(b.company_final_cost, 'cents')), 0) / 100 AS Final_Service_Cost,
      if(t.booking_driver_payment != 0,
         t.booking_driver_payment + t.company,
         toFloat64OrZero(JSONExtractString(b.total_company_final_cost, 'cents')) / 100) AS Valor_final_con_Ajuste,
      (ifNull(toFloat64OrZero(JSONExtractString(b.company_final_cost, 'cents')) / 100,
              ifNull(toFloat64OrZero(JSONExtractString(b.final_cost, 'cents')) / 100, 0)) +
       ifNull(toFloat64OrZero(JSONExtractString(b.additional_company_final_cost, 'cents')) / 100, 0) +
       ifNull(toFloat64OrZero(JSONExtractString(b.dispute_company_final_cost, 'cents')) / 100, 0)) AS GMV,
      comp.name AS Company,
      t.driver AS Ganancia_piloto,
      t.company AS Ganancia_Corporativo,
      (t.driver + t.company) AS Ganancia_Total,
      k.name AS KAM,
      b.driver_id AS Driver_ID,
      d.name AS Nombre_Driver,
      d.document_type AS Document_Type,
      d.cod_identification AS COD_Identification,
      ifNull(JSONExtractString(vt.name, 'es'), '') AS vt_name_es,
      if(b.company_id IS NOT NULL, 'B2B', 'B2C') AS business_type,
      pck._id AS id_paquete,
      comp.tax_id AS NIT,
      cs.name AS cost_center
    FROM q_filtered_bookings b
      INNER JOIN q_passengers_p   p  ON p._id  = b.passenger_id
      INNER JOIN q_passengers_d   d  ON d._id  = b.driver_id
      LEFT  JOIN picapmongoprod.companies comp ON comp._id = b.company_id
      LEFT  JOIN q_transactions   t  ON t.booking_id = b._id
      LEFT  JOIN q_packages       pck ON pck.booking_id = b._id
      LEFT  JOIN picapmongoprod.vehicle_types vt ON vt._id = b.served_vehicle_type_id
      LEFT  JOIN picapmongoprod.cities        cit ON cit._id = b.city_id
      LEFT  JOIN picapmongoprod.cost_centers  cs  ON cs._id  = b.cost_center_id
      LEFT  JOIN q_passengers_k   k  ON k._id  = comp.commercial_manager_id
    SETTINGS
      enable_analyzer = 0,
      join_algorithm = 'grace_hash',
      max_bytes_in_join = 4000000000,
      max_threads = 12,
      max_memory_usage = 12000000000,
      max_execution_time = 240,
      optimize_read_in_order = 1,
      optimize_skip_unused_shards = 1
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # SALDO RECAUDOS — Reporte mensual del balance Recaudos vs Servicios B2B.
  # Paridad EXACTA con recaudos_bi/generar_recaudos.py (validado abril 2026
  # cuadra centavo a centavo: $414,712,527 total, Surtitodo -$33,910.04).
  # ════════════════════════════════════════════════════════════════════════

  # Hoja 1: detalle por booking con contraentrega cobrada (data cruda).
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_SALDO_RECAUDOS_RECAUDOS = <<~'SQL'
    WITH
      q_service_types AS (
        SELECT
          _id,
          name_es AS name,
          CASE
            WHEN name_es IN (
              'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
              'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
              'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
            ) THEN 'Pibox'
            WHEN name_es IN (
              'Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta','Carro Subasta','Taxi', 'Carro',
              'Carro sin conductor', 'Moto VIP', 'Moto Económica', 'Carro Queen','Rapidín','Espero tranqui',
              'Moto lite', 'Moto Queen', 'Picap Carro', 'Picap Moto', 'Grúa Carro', 'Grúa Moto'
            ) THEN 'Picap'
            ELSE 'Other'
          END AS type
        FROM (SELECT * FROM picapmongoprod.service_types FINAL)
      ),
      q_wat_filtered AS (
        SELECT
          wat._id AS transaction_id,
          wat.booking_id AS booking_id,
          wat.package_id AS package_id,
          wat.account_id AS account_id,
          wat.amount AS amount,
          wat.normalized_amount_after_transaction AS normalized_amount_after_transaction,
          wat.transaction_state_cd AS transaction_state_cd,
          wat._type AS tx_type,
          wat.created_at AS created_at,
          b.created_at AS booking_created_at,
          pck.reference AS package_reference,
          pck.declared_value AS package_declared_value,
          pck.counter_delivery AS package_counter_delivery,
          b.passenger_id AS passenger_id,
          b.driver_id AS driver_id,
          b.served_vehicle_type_id AS served_vehicle_type_id,
          b.city_id AS city_id,
          b.requested_service_type_id AS requested_service_type_id,
          b.country_id AS country_id,
          wa._id AS wallet_account_id,
          p.company_id AS passenger_company_id,
          p.name AS passenger_name,
          d.name AS driver_name
        FROM picapmongoprod.wallet_account_transactions AS wat FINAL
        INNER JOIN picapmongoprod.packages AS pck FINAL ON pck._id = wat.package_id
        INNER JOIN picapmongoprod.bookings AS b FINAL ON b._id = wat.booking_id
        INNER JOIN picapmongoprod.wallet_accounts AS wa FINAL ON wa._id = wat.account_id
        INNER JOIN picapmongoprod.passengers AS p FINAL ON p._id = b.passenger_id
        INNER JOIN picapmongoprod.passengers AS d FINAL ON d._id = b.driver_id
        INNER JOIN picapmongoprod.countries AS c FINAL ON c._id = b.country_id
        WHERE
          JSONExtractString(c.name, 'es') = 'Colombia'
          AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
          AND pck.counter_delivery = 'true'
          AND wat._type = 'WalletAccountCounterDeliveryPaymentTransaction'
          AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
              BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
      )
    SELECT
      toDate(toTimeZone(qtf.created_at, 'America/Bogota'))                        AS Date_transaction,
      JSONExtractString(qtf.amount, 'currency_iso')                               AS Transaction_currency,
      toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100               AS Transaction_amount,
      qtf.transaction_id                                                          AS Transaction_ID,
      toFloat64OrZero(JSONExtractString(qtf.normalized_amount_after_transaction, 'cents')) / 100 AS Normalized_Amount_After_Transaction,
      toDate(toTimeZone(qtf.booking_created_at, 'America/Bogota'))                AS Date_booking,
      qtf.booking_id                                                              AS ID_Booking,
      qtf.package_id                                                              AS ID_Package,
      qtf.package_reference                                                       AS Reference,
      qtf.passenger_id                                                            AS ID_User,
      compp.name                                                                  AS User_Company,
      qtf.passenger_name                                                          AS User_Name,
      toFloat64OrZero(JSONExtractString(qtf.package_declared_value, 'cents')) / 100 AS Declared_Value,
      qtf.transaction_state_cd                                                    AS transaction_state_cd,
      qtf.driver_id                                                               AS ID_Driver,
      qtf.driver_name                                                             AS Driver_Name,
      st.type                                                                     AS type,
      st.name                                                                     AS service_type_name,
      JSONExtractString(cit.name, 'es')                                           AS Ciudad,
      JSONExtractString(vt.name, 'es')                                            AS name_vehicle,
      qtf.passenger_company_id                                                    AS company_id
    FROM q_wat_filtered qtf
    LEFT JOIN picapmongoprod.companies      AS compp FINAL ON compp._id = qtf.passenger_company_id
    LEFT JOIN picapmongoprod.vehicle_types  AS vt    FINAL ON vt._id    = qtf.served_vehicle_type_id
    LEFT JOIN picapmongoprod.cities         AS cit   FINAL ON cit._id   = qtf.city_id
    LEFT JOIN q_service_types               AS st          ON st._id    = qtf.requested_service_type_id
    ORDER BY Date_transaction ASC
  SQL

  # Hoja 3: detalle de transacciones (3 tipos) — alimenta cols Recaudos + Servicios.
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_SALDO_RECAUDOS_TRANSACCIONES = <<~'SQL'
    WITH q_service_types AS (
      SELECT
        _id,
        any(name_es) AS name,
        any(multiIf(
          name_es IN (
            'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor',
            'Moto favor', 'Carga', 'Carga Carry', 'Carga Moto-Vagón',
            'Carga NHR', 'Carga NKR', 'Carga NPR', 'Mensajería',
            'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
          ), 'Pibox',
          name_es IN (
            'Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta', 'Taxi',
            'Carro', 'Rapidín', 'Carro sin conductor', 'Moto VIP',
            'Moto Económica', 'Carro Queen', 'Espero tranqui',
            'Moto lite', 'Moto Queen', 'Picap Carro', 'Picap Moto',
            'Grúa Carro', 'Grúa Moto'
          ), 'Picap',
          'Other'
        )) AS type
      FROM picapmongoprod.service_types
      GROUP BY _id
    ),
    q_transactions_filtered AS (
      SELECT
        wat._id AS _id,
        wat.booking_id,
        wat.account_id,
        wat._type AS txt_type,
        wat.created_at AS created_at,
        wat.amount,
        s.payment_method_cd,
        toFloat64OrZero(JSONExtractString(s.amount_charged_to_passenger_wallet, 'cents')) / 100 AS amount_charged_to_passenger_wallet,
        toFloat64OrZero(JSONExtractString(s.amount_charged_to_company_wallet, 'cents')) / 100   AS amount_charged_to_company_wallet,
        wa.passenger_id AS passenger_id,
        comp._id   AS company_id,
        comp.name  AS company_name,
        st.type    AS service_type
      FROM picapmongoprod.wallet_account_transactions wat FINAL
      ANY LEFT JOIN picapmongoprod.bookings        s    FINAL ON s._id    = wat.booking_id
      ANY LEFT JOIN q_service_types                st         ON st._id   = s.requested_service_type_id
      ANY LEFT JOIN picapmongoprod.wallet_accounts wa   FINAL ON wa._id   = wat.account_id
      ANY LEFT JOIN picapmongoprod.companies       comp FINAL ON comp._id = s.company_id
      WHERE
        wat._type IN (
          'WalletAccountCounterDeliveryPaymentTransaction',
          'WalletAccountTransactionBookingCompanyCharge',
          'WalletAccountTransactionCommissionCompanyPayment'
        )
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND st.type = 'Pibox'
        AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    ),
    q_transactions AS (
      SELECT
        t.booking_id,
        JSONExtractString(t.amount, 'currency_iso') AS currency,
        SUM(IF(t._type = 'WalletAccountTransactionBookingDriverPayment',
               JSONExtractFloat(t.amount, 'cents') / 100, 0)) AS booking_driver_payment
      FROM picapmongoprod.wallet_account_transactions t FINAL
      INNER JOIN (SELECT DISTINCT booking_id FROM q_transactions_filtered) qtf ON t.booking_id = qtf.booking_id
      GROUP BY t.booking_id, currency
    ),
    q_payment_methods AS (
      SELECT
        b._id AS booking_id,
        multiIf(
          b.payment_method_cd = '1', 'Cash',
          b.payment_method_cd = '2', 'Voucher',
          b.payment_method_cd = '3', 'Credit Card',
          'Other'
        ) AS txt_payment_method
      FROM picapmongoprod.bookings b FINAL
      WHERE b._id IN (SELECT booking_id FROM q_transactions_filtered)
      GROUP BY b._id, b.payment_method_cd
    )
    SELECT
      qtf.passenger_id,
      qtf.company_id,
      qtf.company_name                                                     AS Company_name,
      qtf.txt_type                                                         AS TXT_TYPE,
      toDate(toTimeZone(qtf.created_at, 'America/Bogota'))                 AS TMS_CREATED,
      qtf.booking_id,
      toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100        AS VAL_AMOUNT,
      qtf._id,
      ifNull(t.booking_driver_payment, 0)                                  AS VAL_AMOUNT_BOOKING_DRIVER_PAYMENT,
      multiIf(
        (pm.txt_payment_method = 'Cash') AND (t.booking_driver_payment != 0), 'Company Wallet',
        pm.txt_payment_method != 'Cash', pm.txt_payment_method,
        qtf.amount_charged_to_company_wallet > 0, 'Company Wallet',
        'Cash'
      ) AS Payment_Type
    FROM q_transactions_filtered qtf
    LEFT JOIN q_transactions  t  ON t.booking_id  = qtf.booking_id
    LEFT JOIN q_payment_methods pm ON pm.booking_id = qtf.booking_id
    ORDER BY TMS_CREATED, qtf.booking_id
  SQL

  # Auxiliar: collection_fee por company_id (porcentaje de comisión por
  # pago contra-entrega). Variables: %{ids} (string CSV de IDs entre comillas).
  Q_SALDO_RECAUDOS_COMMISSION = <<~'SQL'
    SELECT _id, toFloat64OrZero(collection_fee) / 100.0 AS fee
    FROM picapmongoprod.companies FINAL
    WHERE _id IN (%{ids})
      AND collection_fee IS NOT NULL AND collection_fee != ''
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # COMISIONES RECAUDO — Informe automatizado de 9 hojas (validado abril 2026
  # cuadra centavo a centavo contra plantilla del usuario).
  # Replica recaudos_bi/generar_comisiones.py.
  # ════════════════════════════════════════════════════════════════════════

  # Query A: data para Hoja 2 (Recaudos) — txt_type = CounterDelivery.
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_COMISIONES_RECAUDO_A = <<~'SQL'
    WITH q_service_types AS (
      SELECT _id, any(name_es) AS name,
        any(multiIf(
          name_es IN ('Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
                      'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
                      'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'), 'Pibox',
          name_es IN ('Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta', 'Taxi',
                      'Carro', 'Rapidín', 'Carro sin conductor', 'Moto VIP',
                      'Moto Económica', 'Carro Queen', 'Espero tranqui',
                      'Moto lite', 'Moto Queen', 'Picap Carro', 'Picap Moto',
                      'Grúa Carro', 'Grúa Moto'), 'Picap',
          'Other'
        )) AS type
      FROM picapmongoprod.service_types GROUP BY _id
    ),
    q_transactions_filtered AS (
      SELECT
        wat._id AS _id, wat.booking_id, wat.account_id,
        wat._type AS txt_type, wat.created_at AS created_at, wat.amount,
        s.payment_method_cd,
        toFloat64OrZero(JSONExtractString(s.amount_charged_to_passenger_wallet, 'cents')) / 100 AS amount_charged_to_passenger_wallet,
        toFloat64OrZero(JSONExtractString(s.amount_charged_to_company_wallet, 'cents')) / 100   AS amount_charged_to_company_wallet,
        wa.passenger_id AS passenger_id,
        comp._id AS company_id, comp.name AS company_name,
        st.type AS service_type
      FROM picapmongoprod.wallet_account_transactions wat FINAL
      ANY LEFT JOIN picapmongoprod.bookings        s    FINAL ON s._id    = wat.booking_id
      ANY LEFT JOIN q_service_types                st         ON st._id   = s.requested_service_type_id
      ANY LEFT JOIN picapmongoprod.wallet_accounts wa   FINAL ON wa._id   = wat.account_id
      ANY LEFT JOIN picapmongoprod.companies       comp FINAL ON comp._id = s.company_id
      WHERE wat._type = 'WalletAccountCounterDeliveryPaymentTransaction'
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND st.type = 'Pibox'
        AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    ),
    q_transactions AS (
      SELECT t.booking_id,
        JSONExtractString(t.amount, 'currency_iso') AS currency,
        SUM(IF(t._type = 'WalletAccountTransactionBookingDriverPayment',
               JSONExtractFloat(t.amount, 'cents') / 100, 0)) AS booking_driver_payment
      FROM picapmongoprod.wallet_account_transactions t FINAL
      INNER JOIN (SELECT DISTINCT booking_id FROM q_transactions_filtered) qtf ON t.booking_id = qtf.booking_id
      GROUP BY t.booking_id, currency
    ),
    q_payment_methods AS (
      SELECT b._id AS booking_id,
        multiIf(b.payment_method_cd = '1', 'Cash',
                b.payment_method_cd = '2', 'Voucher',
                b.payment_method_cd = '3', 'Credit Card',
                'Other') AS txt_payment_method
      FROM picapmongoprod.bookings b FINAL
      WHERE b._id IN (SELECT booking_id FROM q_transactions_filtered)
      GROUP BY b._id, b.payment_method_cd
    )
    SELECT
      qtf.passenger_id AS passenger_id,
      qtf.company_id   AS company_id,
      qtf.company_name AS Company_name,
      qtf.txt_type     AS TXT_TYPE,
      toDate(toTimeZone(qtf.created_at, 'America/Bogota')) AS TMS_CREATED,
      qtf.booking_id   AS booking_id,
      toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100 AS VAL_AMOUNT,
      qtf._id          AS _id,
      ifNull(t.booking_driver_payment, 0) AS VAL_AMOUNT_BOOKING_DRIVER_PAYMENT,
      multiIf((pm.txt_payment_method = 'Cash') AND (t.booking_driver_payment != 0), 'Company Wallet',
              pm.txt_payment_method != 'Cash', pm.txt_payment_method,
              qtf.amount_charged_to_company_wallet > 0, 'Company Wallet',
              'Cash') AS Payment_Type
    FROM q_transactions_filtered qtf
    LEFT JOIN q_transactions   t  ON t.booking_id  = qtf.booking_id
    LEFT JOIN q_payment_methods pm ON pm.booking_id = qtf.booking_id
    ORDER BY TMS_CREATED, qtf.booking_id
  SQL

  # Query B: data para Hoja 1 (Comisión Recaudo) — txt_type = BookingCompanyCollectionFee.
  # Misma estructura que Q_COMISIONES_RECAUDO_A pero con otro _type.
  Q_COMISIONES_RECAUDO_B = Q_COMISIONES_RECAUDO_A.gsub(
    "WalletAccountCounterDeliveryPaymentTransaction",
    "WalletAccountTransactionBookingCompanyCollectionFee",
  )

  # Query C: collection_fee de companies (Hoja 3 → Porcentaje Real).
  # Devuelve fee_decimal ya dividido por 100 (0.01 = 1%).
  Q_COMISIONES_RECAUDO_FEE = <<~'SQL'
    SELECT _id, name,
      toFloat64OrZero(collection_fee) / 100.0 AS fee_decimal
    FROM picapmongoprod.companies FINAL
    WHERE collection_fee IS NOT NULL AND collection_fee != ''
  SQL

  # Query D: Resumen Recaudo por User_Company (Hoja 5).
  # Variables: %{fecha_desde}, %{fecha_hasta}
  #
  # ⚠️ El JOIN con `packages` NO es sólo un enriquecimiento: es lo que separa el
  # recaudo del LOTE DE COMPENSACIÓN. Cada recaudo contra entrega se registra dos
  # veces el mismo día con signo opuesto — el cobro por la mañana (con `package_id`)
  # y un lote que lo deshace horas después (sin `package_id`, mismo `_type`). Netear
  # las dos patas da ~0 por booking: en agosto 2026 tocó 411 de 413 bookings de
  # Calypso. Por eso NO se puede quitar el filtro de package.
  #
  # Pero como `INNER JOIN` también botaba los recaudos positivos que no tienen
  # paquete asociado, a Calypso le faltaban $1.974.000 (6 filas) contra la hoja del
  # usuario: 160.596.408 en vez de 162.570.408. Era el único cliente afectado.
  # Ahora el join es LEFT y la condición es explícita: entra el recaudo con paquete
  # contra entrega, y además el positivo sin paquete. El lote de compensación, que
  # es negativo y sin paquete, sigue afuera.
  Q_COMISIONES_RECAUDO_RESUMEN = <<~'SQL'
    WITH q_wat_filtered AS (
      SELECT wat.amount AS amount, p.company_id AS passenger_company_id
      FROM picapmongoprod.wallet_account_transactions AS wat FINAL
      INNER JOIN    picapmongoprod.bookings   AS b   FINAL ON b._id   = wat.booking_id
      INNER JOIN    picapmongoprod.passengers AS p   FINAL ON p._id   = b.passenger_id
      INNER JOIN    picapmongoprod.countries  AS c   FINAL ON c._id   = b.country_id
      ANY LEFT JOIN picapmongoprod.packages   AS pck FINAL ON pck._id = wat.package_id
      WHERE JSONExtractString(c.name, 'es') = 'Colombia'
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND wat._type = 'WalletAccountCounterDeliveryPaymentTransaction'
        AND (
          pck.counter_delivery = 'true'
          OR (empty(ifNull(pck._id, ''))
              AND toFloat64OrZero(JSONExtractString(wat.amount, 'cents')) > 0)
        )
        AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    )
    SELECT
      compp.name AS User_Company,
      SUM(toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100) AS Suma_Transaction_amount
    FROM q_wat_filtered qtf
    LEFT JOIN picapmongoprod.companies AS compp FINAL ON compp._id = qtf.passenger_company_id
    GROUP BY compp.name
    ORDER BY Suma_Transaction_amount DESC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # COMISIÓN POR RECAUDO CV — informe de facturación de Cruz Verde (2 hojas).
  # ════════════════════════════════════════════════════════════════════════
  #
  # Query provista por el usuario. NO se cambió su lógica: sólo se parametrizó
  # la ventana de fechas y se agregaron dos filtros opcionales que quedan vacíos
  # cuando no se usan.
  #
  # ⚠️ El BETWEEN va sobre `b.created_at` CRUDO, o sea en UTC, y filtra por la
  # fecha de creación del SERVICIO, no por la del recaudo. Está así a pedido; se
  # documenta porque mueve las cifras del borde del mes contra el módulo de
  # Comisiones por Recaudo, que sí convierte a America/Bogota.
  #
  # ⚠️ El `> 0` no es un detalle de limpieza, es obligatorio: cada recaudo contra
  # entrega se registra DOS veces con signo opuesto — el cobro y un lote de
  # compensación que lo deshace horas después el mismo día. Sin ese filtro la
  # suma da ~0 por booking. Ver [Comisiones por Recaudo] para el detalle.
  #
  # La columna `fecha` sale como texto dd/mm/yyyy tal como se pidió; el builder
  # de Excel la reconvierte a fecha real para que `TEXTO(B2;"mmmm")` funcione.
  #
  # Variables: %{fecha_desde}, %{fecha_hasta}, %{filtro_compania}, %{filtro_servicio}
  Q_COMISION_RECAUDO_CV = <<~'SQL'
    SELECT * EXCEPT rn
    FROM (
        SELECT
            c.name AS compania,
            formatDateTime(
                toTimeZone(b.created_at, 'America/Bogota'),
                '%d/%m/%Y'
            ) AS fecha,
            b._id AS id_servicio,
            toFloat64OrZero(
                JSONExtractString(wat.amount, 'cents')
            ) / 100 AS recaudo,
            ROW_NUMBER() OVER (
                PARTITION BY wat._id
                ORDER BY wat.created_at ASC
            ) AS rn
        FROM picapmongoprod.bookings b
        LEFT JOIN picapmongoprod.wallet_account_transactions wat
            ON b._id = wat.booking_id
        LEFT JOIN picapmongoprod.companies c
            ON b.company_id = c._id
        WHERE wat._type = 'WalletAccountCounterDeliveryPaymentTransaction'
          AND c.name LIKE '%Cruz Verde%'
          AND b.created_at BETWEEN
              toDateTime('%{fecha_desde} 00:00:00')
              AND toDateTime('%{fecha_hasta} 23:59:59')
          AND toFloat64OrZero(
              JSONExtractString(wat.amount, 'cents')
          ) > 0
          %{filtro_compania}
          %{filtro_servicio}
    )
    WHERE rn = 1
    ORDER BY id_servicio
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # RECAUDOS Y DISPERSIONES — informe mensual de 7 hojas.
  # Validado contra plantilla "Recaudos y Dispersiones Abril 2026.xlsx" (100%).
  # Replica recaudos_dispersiones_bi/generar_recaudos_dispersiones.py.
  # ════════════════════════════════════════════════════════════════════════

  # Query A: Dispersiones Daviplata CashOut (sólo "Dispersión Recaudo").
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_DISPERSIONES_DAVIPLATA = <<~'SQL'
    WITH filtered_wat AS (
        SELECT * FROM picapmongoprod.wallet_account_transactions FINAL
        WHERE _type = 'WalletAccountDriverBalanceTransactionDaviplataCashOut'
          AND toDate(toTimeZone(created_at, 'America/Bogota'))
              BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    )
    SELECT DISTINCT
        wat._id AS _id,
        toDate(toTimeZone(wat.created_at, 'America/Bogota')) AS created_at,
        ifNull(JSONExtractFloat(wat.amount, 'cents') / 100, 0) AS amount_cents,
        wat._type AS _type,
        comp._id AS company_id,
        comp.name AS Company_name,
        CASE
            WHEN comp._id IN (
                '5f9b1847dc3d1101c7ece86c',
                '5e908acb4f75ba007912a4fd'
            ) THEN 'Dispersión Recaudo'
            ELSE 'Dispersión Garantía'
        END AS tipo_dispersion
    FROM filtered_wat wat
    INNER JOIN picapmongoprod.wallet_accounts wa   ON wa._id   = wat.account_id
    INNER JOIN picapmongoprod.companies      comp ON comp._id = wa.company_id
    WHERE tipo_dispersion = 'Dispersión Recaudo'
    ORDER BY created_at ASC
  SQL

  # Query B: Recaudos (22 cols, CounterDelivery).
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_DISPERSIONES_RECAUDOS = <<~'SQL'
    WITH
    q_service_types AS (
      SELECT
        _id,
        name_es AS name,
        CASE
          WHEN name_es IN (
            'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
            'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
            'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
          ) THEN 'Pibox'
          WHEN name_es IN (
            'Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta','Carro Subasta','Taxi', 'Carro',
            'Carro sin conductor', 'Moto VIP', 'Moto Económica', 'Carro Queen','Rapidín','Espero tranqui',
            'Moto lite', 'Moto Queen', 'Picap Carro', 'Picap Moto', 'Grúa Carro', 'Grúa Moto'
          ) THEN 'Picap'
          ELSE 'Other'
        END AS type
      FROM (SELECT * FROM picapmongoprod.service_types FINAL)
    ),
    q_wat_filtered AS (
      SELECT
        wat._id          AS transaction_id,
        wat.booking_id   AS booking_id,
        wat.package_id   AS package_id,
        wat.account_id   AS account_id,
        wat.amount       AS amount,
        wat.normalized_amount_after_transaction AS normalized_amount_after_transaction,
        wat.transaction_state_cd AS transaction_state_cd,
        wat._type        AS tx_type,
        wat.created_at   AS created_at,
        b.created_at     AS booking_created_at,
        pck.reference    AS package_reference,
        pck.declared_value AS package_declared_value,
        pck.counter_delivery AS package_counter_delivery,
        b.passenger_id   AS passenger_id,
        b.driver_id      AS driver_id,
        b.served_vehicle_type_id AS served_vehicle_type_id,
        b.city_id        AS city_id,
        b.requested_service_type_id AS requested_service_type_id,
        b.country_id     AS country_id,
        wa._id           AS wallet_account_id,
        p.company_id     AS passenger_company_id,
        p.name           AS passenger_name,
        d.name           AS driver_name
      FROM picapmongoprod.wallet_account_transactions AS wat FINAL
      INNER JOIN picapmongoprod.packages AS pck FINAL ON pck._id = wat.package_id
      INNER JOIN picapmongoprod.bookings AS b   FINAL ON b._id   = wat.booking_id
      INNER JOIN picapmongoprod.wallet_accounts AS wa FINAL ON wa._id = wat.account_id
      INNER JOIN picapmongoprod.passengers AS p FINAL ON p._id = b.passenger_id
      INNER JOIN picapmongoprod.passengers AS d FINAL ON d._id = b.driver_id
      INNER JOIN picapmongoprod.countries AS c FINAL ON c._id = b.country_id
      WHERE
        JSONExtractString(c.name, 'es') = 'Colombia'
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND pck.counter_delivery = 'true'
        AND wat._type = 'WalletAccountCounterDeliveryPaymentTransaction'
        AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    )
    SELECT
      toDate(toTimeZone(qtf.created_at, 'America/Bogota')) AS Date_transaction,
      JSONExtractString(qtf.amount, 'currency_iso') AS Transaction_currency,
      toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100 AS Transaction_amount,
      qtf.transaction_id AS Transaction_ID,
      toFloat64OrZero(JSONExtractString(qtf.normalized_amount_after_transaction, 'cents')) / 100 AS Normalized_Amount_After_Transaction,
      toDate(toTimeZone(qtf.booking_created_at, 'America/Bogota')) AS Date_booking,
      qtf.booking_id AS ID_Booking,
      qtf.package_id AS ID_Package,
      qtf.package_reference AS Reference,
      qtf.passenger_id AS ID_User,
      compp.name AS User_Company,
      qtf.passenger_name AS User_Name,
      toFloat64OrZero(JSONExtractString(qtf.package_declared_value, 'cents')) / 100 AS Declared_Value,
      qtf.transaction_state_cd AS transaction_state_cd,
      qtf.driver_id AS ID_Driver,
      qtf.driver_name AS Driver_Name,
      st.type AS type,
      st.name AS service_type_name,
      JSONExtractString(cit.name, 'es') AS Ciudad,
      JSONExtractString(vt.name, 'es') AS name_vehicle,
      multiIf(sf.new_final_score_rent < 0, 0,
              sf.new_final_score_rent >= 5, 5,
              sf.new_final_score_rent) AS score_rent_fixed,
      multiIf(sf.new_final_score_pibox < 0, 0,
              sf.new_final_score_pibox >= 5, 5,
              sf.new_final_score_pibox) AS score_pibox_fixed
    FROM q_wat_filtered qtf
    LEFT JOIN picapmongoprod.companies     AS compp FINAL ON compp._id = qtf.passenger_company_id
    LEFT JOIN picapmongoprod.vehicle_types AS vt    FINAL ON vt._id    = qtf.served_vehicle_type_id
    LEFT JOIN picapmongoprod.cities        AS cit   FINAL ON cit._id   = qtf.city_id
    LEFT JOIN q_service_types              AS st          ON st._id    = qtf.requested_service_type_id
    LEFT JOIN picapmongoprod.vw_atr_driver_scoring_with_frauds AS sf FINAL ON sf.driver_id = qtf.driver_id
    ORDER BY Date_transaction ASC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # ESTADO DE CUENTA SURTITODO — informe mensual 3 hojas (con logo Pibox).
  # Replica estado_cuenta_bi/generar_estado_cuenta.py (validado abril 2026).
  # ════════════════════════════════════════════════════════════════════════

  # Query A: Recaudos (CounterDelivery filtrado por Surtitodo). 4 cols.
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_ESTADO_CUENTA_RECAUDOS = <<~'SQL'
    WITH
    q_service_types AS (
      SELECT
        _id,
        name_es AS name,
        CASE
          WHEN name_es IN (
            'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
            'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
            'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
          ) THEN 'Pibox'
          WHEN name_es IN (
            'Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta','Carro Subasta','Taxi', 'Carro',
            'Carro sin conductor', 'Moto VIP', 'Moto Económica', 'Carro Queen','Rapidín','Espero tranqui',
            'Moto lite', 'Moto Queen', 'Picap Carro', 'Picap Moto', 'Grúa Carro', 'Grúa Moto'
          ) THEN 'Picap'
          ELSE 'Other'
        END AS type
      FROM (SELECT * FROM picapmongoprod.service_types FINAL)
    ),
    q_wat_filtered AS (
      SELECT
        wat._id          AS transaction_id,
        wat.booking_id   AS booking_id,
        wat.amount       AS amount,
        wat.created_at   AS created_at,
        b.created_at     AS booking_created_at,
        pck.reference    AS package_reference,
        compp.name       AS company_name
      FROM picapmongoprod.wallet_account_transactions AS wat FINAL
      INNER JOIN picapmongoprod.packages       AS pck   FINAL ON pck._id   = wat.package_id
      INNER JOIN picapmongoprod.bookings       AS b     FINAL ON b._id     = wat.booking_id
      INNER JOIN picapmongoprod.wallet_accounts AS wa   FINAL ON wa._id    = wat.account_id
      INNER JOIN picapmongoprod.passengers     AS p     FINAL ON p._id     = b.passenger_id
      INNER JOIN picapmongoprod.countries      AS c     FINAL ON c._id     = b.country_id
      INNER JOIN picapmongoprod.companies      AS compp FINAL ON compp._id = p.company_id
      WHERE
        JSONExtractString(c.name, 'es') = 'Colombia'
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND pck.counter_delivery = 'true'
        AND wat._type = 'WalletAccountCounterDeliveryPaymentTransaction'
        AND lowerUTF8(compp.name) LIKE '%surtitodo%'
        AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    )
    SELECT
      qtf.transaction_id                                            AS ID_TRANSACCION,
      toDate(toTimeZone(qtf.booking_created_at, 'America/Bogota'))  AS FECHA,
      qtf.package_reference                                         AS DESCRIPCION,
      toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100 AS MONTO
    FROM q_wat_filtered qtf
    ORDER BY FECHA ASC
  SQL

  # Query B: Valor Mensajería (BookingCompanyCharge + Commission). 5 cols.
  # Variables: %{fecha_desde}, %{fecha_hasta}
  Q_ESTADO_CUENTA_VALOR_MENSAJERIA = <<~'SQL'
    WITH q_service_types AS (
      SELECT
        _id,
        any(name_es) AS name,
        any(
          multiIf(
            name_es IN (
              'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor',
              'Moto favor', 'Carga', 'Carga Carry', 'Carga Moto-Vagón',
              'Carga NHR', 'Carga NKR', 'Carga NPR', 'Mensajería',
              'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
            ), 'Pibox',
            name_es IN (
              'Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta', 'Taxi',
              'Carro', 'Rapidín', 'Carro sin conductor', 'Moto VIP',
              'Moto Económica', 'Carro Queen', 'Espero tranqui',
              'Moto lite', 'Moto Queen', 'Picap Carro', 'Picap Moto',
              'Grúa Carro', 'Grúa Moto'
            ), 'Picap',
            'Other'
          )
        ) AS type
      FROM picapmongoprod.service_types
      GROUP BY _id
    ),
    q_transactions_filtered AS (
      SELECT
        wat._id          AS _id,
        wat.booking_id   AS booking_id,
        wat._type        AS txt_type,
        wat.created_at   AS created_at,
        wat.amount       AS amount,
        s.served_vehicle_type_id AS served_vehicle_type_id,
        comp.name        AS company_name,
        st.type          AS service_type
      FROM picapmongoprod.wallet_account_transactions wat FINAL
      ANY LEFT JOIN picapmongoprod.bookings        s    FINAL ON s._id    = wat.booking_id
      ANY LEFT JOIN q_service_types                st         ON st._id   = s.requested_service_type_id
      ANY LEFT JOIN picapmongoprod.wallet_accounts wa   FINAL ON wa._id   = wat.account_id
      ANY LEFT JOIN picapmongoprod.companies       comp FINAL ON comp._id = s.company_id
      WHERE
        wat._type IN (
          'WalletAccountTransactionBookingCompanyCharge',
          'WalletAccountTransactionCommissionCompanyPayment'
        )
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND st.type = 'Pibox'
        AND lowerUTF8(comp.name) LIKE '%surtitodo%'
        AND toDate(toTimeZone(wat.created_at, 'America/Bogota'))
            BETWEEN toDate('%{fecha_desde}') AND toDate('%{fecha_hasta}')
    )
    SELECT
      qtf.booking_id                                                AS ID_SERVICIO,
      toDate(toTimeZone(qtf.created_at, 'America/Bogota'))          AS FECHA,
      qtf.company_name                                              AS EMPRESA,
      JSONExtractString(vt.name, 'es')                              AS TIPO_VEHICULO,
      toFloat64OrZero(JSONExtractString(qtf.amount, 'cents')) / 100 AS MONTO
    FROM q_transactions_filtered qtf
    LEFT JOIN picapmongoprod.vehicle_types AS vt FINAL ON vt._id = qtf.served_vehicle_type_id
    ORDER BY FECHA ASC, qtf.booking_id
  SQL

  # ═══════════════════════════════════════════════════════════════════════════
  # v3.3.52: Validador de Dispersiones — submódulo de Cash Out.
  # Muestra transacciones de dispersión (wallet_account_transactions) con su
  # estado real (Pago exitoso / Aprobado / Reembolso / Pendiente / Otro).
  #
  # Variables placeholder:
  #   %{fecha_desde}    requerido (date_time YYYY-MM-DD HH:MM:SS, America/Bogota)
  #   %{fecha_hasta}    requerido
  #   %{filtro_extra}   opcional - bloque AND ... AND ... ya sanitizado en Ruby.
  # ═══════════════════════════════════════════════════════════════════════════
  # ═══════════════════════════════════════════════════════════════════════════
  # v3.3.56: Consolidado Cash Out — informe mensual de retiros por jornada,
  # tipo de usuario y categoría. Construido sobre la misma base que el
  # Validador pero clasificando además clientes (company_id NOT NULL).
  #
  # Devuelve: ID_Transaccion, Fecha, Jornada, Tipo_de_Usuario, ID_Usuario, Tipo,
  #           Tipo_de_Desglosado, Campana, Valor, Es_Cliente (UInt8),
  #           Cliente_Nombre, ID_Cliente.
  # v3.3.144: + Campana (nombre de la campaña, sólo en las filas de
  #           'Pago de Campaña'). Agregar columnas no afecta a los consumidores:
  #           arman sus tablas con `slice` de claves explícitas.
  # v3.3.143: + ID_Transaccion (el wat._id por el que ya deduplicaba) e
  #           ID_Cliente (company_id), que le hacían falta a la hoja
  #           "Detalle Origen" del informe de la revisión Cash Out. Agregar
  #           columnas no afecta al submódulo: arma sus tablas con `slice` de
  #           claves explícitas.
  # ═══════════════════════════════════════════════════════════════════════════
  Q_CONSOLIDADO_CASH_OUT = <<~'SQL'
    -- Una fila por TRANSACCIÓN, garantizado por el dedup por wat._id (ROW_NUMBER
    -- después de los JOINs, el mismo patrón con el que Q_CASH_OUT trata esta
    -- tabla; ahí nunca se confió en FINAL).
    --
    -- MEDIDO en jul-2026, ventana 01→09: con FINAL y los cinco JOINs el
    -- resultado ya era 1:1 (168.056 filas = 168.056 _id únicos). O sea que hoy
    -- los JOINs NO multiplican filas y el dedup no baja ningún total.
    --
    -- Se deja por dos razones: permite sacar el FINAL de
    -- wallet_account_transactions y de bookings —lo más caro que hacía la
    -- query— y deja el 1:1 garantizado por construcción, en vez de depender de
    -- que nadie agregue un JOIN que multiplique filas sin que se note.
    WITH base AS (
      SELECT * EXCEPT _rn FROM (
        SELECT
            -- v3.3.143: el _id de la transacción. La query ya deduplicaba por él
            -- (el ROW_NUMBER de abajo) pero no lo devolvía, así que no había con
            -- qué rastrear un movimiento del consolidado hasta la transacción.
            -- Lo pide la hoja "Detalle Origen" del informe de la revisión.
            wat._id                                                                            AS ID_Transaccion,
            formatDateTime(toTimeZone(wat.created_at, 'America/Bogota'), '%d/%m/%Y %H:%i:%S') AS Fecha,
            toTimeZone(wat.created_at, 'America/Bogota')                                       AS _ts_bog,
            wat._type                                                                          AS _wat_type,
            lower(JSONExtractString(st.name, 'es'))                                            AS _svc_name,
            p.driver_enrollment_status_cd                                                      AS _driver_status,
            -- v3.3.134: id del piloto (Pibox/Rent) o del pasajero, para poder
            -- rastrear un movimiento hasta la persona. En este esquema los dos
            -- viven en `passengers` (driver_enrollment_status_cd = 3 marca al
            -- piloto), así que el MISMO campo sirve para ambos casos.
            -- Se toma de wallet_accounts y no de p._id a propósito: si la fila de
            -- passengers no aparece en el JOIN, el FK igual trae el id y la
            -- columna no queda vacía.
            toString(wa.passenger_id)                                                          AS ID_Usuario,
            -- Pesos enteros: los montos se guardan en centavos y COP no usa
            -- decimales, así que se redondea acá y no arrastra centavos hasta
            -- el Excel (donde el formato los ocultaba pero seguían en la celda).
            round(toFloat64OrNull(JSONExtractString(wat.amount, 'cents')) / 100)               AS Valor,
            wa.company_id                                                                      AS _company_id,
            if(notEmpty(toString(wa.company_id)) AND wa.company_id != '', comp.name, '')       AS Cliente_Nombre,
            -- v3.3.144: nombre de la campaña. Sólo tiene sentido para
            -- WalletAccountTransactionPromoCampaign: en el resto de los _type
            -- `campaign_id` viene vacío y la columna quedaría con ruido.
            -- Sin esto, el detallado muestra al mismo piloto cobrando el mismo
            -- monto varias veces en el mismo minuto y no hay con qué explicarlo:
            -- medido el 2026-08-24 sobre 21→24/08, de 53 pares (piloto, monto)
            -- repetidos 46 son la MISMA campaña y 49 el mismo día — la campaña
            -- 'PICALE AL BONO · Escalonada Colombia' paga por entradas
            -- progresivas y una entrada puede pagar varias veces seguidas.
            if(lower(wat._type) = 'walletaccounttransactionpromocampaign',
               ifNull(coalesce(nullIf(JSONExtractString(cmp.name, 'es'), ''), cmp.name), ''),
               '')                                                                             AS Campana,
            ROW_NUMBER() OVER (PARTITION BY wat._id ORDER BY wat.created_at DESC)               AS _rn
        FROM picapmongoprod.wallet_account_transactions       AS wat
        INNER JOIN picapmongoprod.wallet_accounts             AS wa   FINAL ON wa._id   = wat.account_id
        LEFT  JOIN picapmongoprod.passengers                  AS p    FINAL ON p._id    = wa.passenger_id
        -- bookings sin FINAL: solo aporta el tipo de servicio (inmutable desde
        -- que se creó el viaje) y el dedup posterior ya colapsa sus duplicados.
        LEFT  JOIN picapmongoprod.bookings                    AS b          ON b._id    = wat.booking_id
        LEFT  JOIN picapmongoprod.service_types               AS st   FINAL ON st._id   = b.requested_service_type_id
        LEFT  JOIN picapmongoprod.companies                   AS comp FINAL ON comp._id = wa.company_id
        -- v3.3.144: campaigns es chica y sólo engancha en las filas de campaña.
        -- Va con FINAL para no traer versiones viejas del nombre; aunque
        -- multiplicara filas, el dedup por wat._id de abajo las colapsa igual.
        LEFT  JOIN picapmongoprod.campaigns                   AS cmp  FINAL ON cmp._id  = wat.campaign_id
        WHERE wat.created_at BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
                                 AND toDateTime('%{fecha_hasta}', 'America/Bogota')
        AND JSONExtractString(wat.amount, 'currency_iso') = 'COP'
        AND wat.status_cd IN (0, 1, 2)
        AND lower(wat._type) NOT IN (
            'walletaccounttransactionpocketconciliation',
            'walletaccounttransactionpenaltycancelpayment',
            'walletaccounttransactioncommissiondriverpayment',
            'walletaccounttransactiondirectpayment',
            'walletaccounttransactionexpirepromobalance',
            'walletaccounttransactionpromocodemultipleuse',
            'walletaccounttransactionpenaltycancelrefund',
            'walletaccountdriverbalancetransactiondaviplatacashout',
            'walletaccounttransactiondriverproplancheckout',
            'walletaccounttransactionpiboxpenalty',
            'walletaccounttransactioncompanyinvoiceadjustment',
            'walletaccounttransactionpinpurchase',
            'walletaccounttransactionbookingcompanycharge',
            'walletaccounttransactionextracharge',
            'walletaccounttransactioncommissioncompanypayment',
            'walletaccounttransactionbookingcompanycollectionfee',
            'walletaccounttransactionbookingcompanyivacharge',
            'walletaccounttransactionbookingpassengercharge',
            'walletaccounttransactionpenaltycancel',
            'walletaccounttransactionpenaltycancelpaymentcommission',
            'walletaccounttransactionfraudcommission',
            'walletaccounttransactionbookingdriverretention'
        )
      ) WHERE _rn = 1
    ),
    classified AS (
      SELECT
          ID_Transaccion,
          Fecha,
          multiIf(
            (toHour(_ts_bog) * 60 + toMinute(_ts_bog)) BETWEEN 481 AND 720, 'Bolsa Tarde',
            (toHour(_ts_bog) * 60 + toMinute(_ts_bog)) >= 721
              OR (toHour(_ts_bog) * 60 + toMinute(_ts_bog)) <= 480,          'Bolsa Mañana',
            'Otro'
          ) AS Jornada,
          multiIf(
            lower(_wat_type) = 'walletaccounttransactionbatchdispersion', 'Empleado',
            _driver_status = 3,                                            'Piloto',
            'Pasajero'
          ) AS Tipo_de_Usuario,
          CASE
            WHEN lower(_wat_type) = 'walletaccounttransactionbookingdriverpayment' AND _svc_name IN ('mensajería','mensajeria','delivery')                                            THEN 'Pibox Moto'
            WHEN lower(_wat_type) = 'walletaccounttransactionbookingdriverpayment' AND _svc_name IN ('moto','moto vip','rapidín','rapidin','espero tranqui','carro','picap moto','picap carro','subasta') THEN 'Rent'
            WHEN lower(_wat_type) = 'walletaccounttransactionbookingdriverpayment' AND _svc_name IN ('carga','carga carry','carga nhr','carga moto-vagón','carga moto-vagon','carga npr','carga nkr','carro mensajeria','carga trailer','nhr refrigerada','mensajería en bicicleta','moto favor') THEN 'Mensajería Pibox'
            WHEN lower(_wat_type) IN ('walletaccountcounterdeliverytransaction','walletaccountcounterdeliverypaymenttransaction')                                                      THEN 'Pago contraentrega Pibox'
            WHEN lower(_wat_type) = 'walletaccounttransactiondriverrecharge'                  THEN 'Recarga'
            WHEN lower(_wat_type) = 'walletaccounttransactionbookingpssgretentiondiscount'    THEN 'Motor de Retención'
            WHEN lower(_wat_type) = 'walletaccounttransactioncreditinstalmentpayment'         THEN 'Crédito Pibank'
            WHEN lower(_wat_type) = 'walletaccountsendmoneytransaction'                       THEN 'Envío'
            WHEN lower(_wat_type) = 'walletaccounttransactionbookingdriverincentive'          THEN 'Pago de Incentivo'
            WHEN lower(_wat_type) = 'walletaccounttransactiondriverstreak'                    THEN 'Bono de Racha'
            WHEN lower(_wat_type) = 'walletaccounttransactionchargemoney'                     THEN 'Recarga TC'
            WHEN lower(_wat_type) = 'walletaccounttransactionbatchdispersion'                 THEN 'Bono Pibox'
            WHEN lower(_wat_type) = 'walletaccounttransactionpromocampaign'                   THEN 'Pago de Campaña'
            WHEN lower(_wat_type) = 'walletaccounttransactionbookinghelpbonus'                THEN 'Inmovilizaciones'
            WHEN lower(_wat_type) = 'walletaccounttransactionrefacilnequipayment'             THEN 'Recarga Refacilpay'
            WHEN lower(_wat_type) = 'walletaccounttransactionsacrequest'                      THEN 'SAC Reclamaciones'
            ELSE 'Otro'
          END AS Tipo_de_Desglosado,
          if(notEmpty(toString(_company_id)) AND _company_id != '', 1, 0) AS Es_Cliente,
          Cliente_Nombre,
          -- v3.3.143: el id de la compañía. Para un movimiento de comercio,
          -- ID_Usuario trae el passenger_id de la cuenta (vacío o irrelevante);
          -- el identificador de la contraparte es este.
          ifNull(toString(_company_id), '')                                AS ID_Cliente,
          ID_Usuario,
          Campana,
          Valor,
          _ts_bog
      FROM base
    )
    SELECT
        ID_Transaccion,
        Fecha,
        Jornada,
        Tipo_de_Usuario,
        ID_Usuario,
        multiIf(
          -- v3.3.57: Bono Pibox entra en Mensajería Pibox
          Tipo_de_Desglosado IN ('Pibox Moto','Pago contraentrega Pibox','Mensajería Pibox','Bono Pibox'), 'Mensajería Pibox',
          Tipo_de_Desglosado = 'Rent',                                                                     'Rent',
          Tipo_de_Desglosado IN ('Inmovilizaciones','SAC Reclamaciones'),                                  'Pago Reclamaciones',
          Tipo_de_Desglosado
        ) AS Tipo,
        Tipo_de_Desglosado,
        Campana,
        Valor,
        Es_Cliente,
        Cliente_Nombre,
        ID_Cliente
    FROM classified
    -- v3.3.57: solo entradas a la Picash (positivas) y sin 'Otro' (catch-all sin clasificar)
    WHERE Valor > 0
      AND Tipo_de_Desglosado != 'Otro'
      -- El informe mide el ORIGEN del dinero retirable: lo que la operación le
      -- pagó al piloto, al pasajero o al empleado. Estos conceptos entran a la
      -- billetera pero NO son eso:
      --   · Recarga / Recarga TC / Recarga Refacilpay → plata que el propio
      --     usuario mete a su billetera, no algo que haya ganado.
      --   · Envío (SendMoney) → plata que pasa de una billetera a otra dentro
      --     de Picap: ya se contó cuando entró la primera vez, así que sumarla
      --     de nuevo es doble conteo.
      --   · Crédito Pibank → desembolso de un crédito, no un ingreso ganado.
      --   · Pago contraentrega Pibox → plata DEL COMERCIO que el piloto recauda
      --     al cliente final y le abona a Picap; no es suya. Va como un par de
      --     movimientos que deben cuadrar a cero (ver Q_RECAUDOS: "el piloto
      --     recauda al cliente y abona a Picap... si la suma negativa (recaudo)
      --     + positiva (abono) cuadran a 0, está OK"). Como acá el WHERE se
      --     queda con Valor > 0, entraba SOLO la pata positiva del par y
      --     aparecía como ingreso del piloto — era lo que más inflaba la bolsa.
      -- Se filtran acá (y no en el NOT IN de arriba) para que la clasificación
      -- siga viéndose completa y volver a incluir alguno sea cambiar una línea.
      --
      -- REFERENCIA para verificar el módulo: ventana 01→09 jul-2026 (COP,
      -- status 0/1/2) = $538.424.658 en 18.104 movimientos. De ahí, $481.9M son
      -- pagos al piloto por viaje y $59.8M dispersiones a empleados.
      AND Tipo_de_Desglosado NOT IN (
        'Recarga', 'Recarga TC', 'Recarga Refacilpay', 'Envío', 'Crédito Pibank',
        'Pago contraentrega Pibox'
      )
    ORDER BY _ts_bog DESC
    SETTINGS join_use_nulls = 0
  SQL

  # ═══════════════════════════════════════════════════════════════════════════
  # Revisión Cash Out — QUERY MAESTRA del módulo cash_out.
  # Por cada retiro (DaviplataCashOut) de la jornada: tipo + antigüedad del
  # usuario + 7 reglas de detección → decisión priorizada por riesgo.
  # Placeholders: %{desde} %{hasta}  ('YYYY-MM-DD HH:MM:SS', America/Bogota).
  # Incluye passenger_id (id del piloto/usuario) para revisión manual.
  # ═══════════════════════════════════════════════════════════════════════════
  Q_CASH_OUT = <<~'SQL'
    WITH retiros AS (
      -- La bolsa de la jornada = toda SOLICITUD de retiro creada en la ventana.
      -- NO se filtra por avance de la dispersión: status_cd es un estado VIVO, y
      -- filtrar status_cd=0 ("pendiente por enviar") hacía que el retiro
      -- desapareciera del tablero apenas Trump lo dispersaba, así que una ventana
      -- ya cerrada mostraba cada vez menos retiros según a qué hora se abriera — y
      -- lo que se perdía eran justo los que salieron más rápido, los que más
      -- conviene auditar. Verificado 31/07/2026 contra el conteo manual sobre
      -- Trump: consecutivos 755667→755704 = 38 retiros = $3.528.586, y ese total
      -- incluye retiros en estado 3, así que tampoco sirve un IN (0,1,2).
      -- Estados: -1 = rechazado, 0 = pendiente por enviar (= la cola de Trump),
      -- 1 = en curso, 2 y 3 = finales (ambos cuentan como plata que salió).
      --
      -- v3.3.125 — SÍ se descartan dos cosas que no son plata por revisar:
      --
      -- 1. REEMBOLSOS. Cuando un retiro se rechaza, la plata vuelve al Picash con
      --    una transacción del MISMO _type, con su propio consecutivo y con la
      --    fecha del reembolso — pero en sentido contrario: cents POSITIVO
      --    (crédito) contra el cents negativo (débito) de la solicitud real. El
      --    any(abs(...)) de abajo le borraba el signo, y el reembolso entraba a la
      --    bolsa como si el piloto hubiera vuelto a pedir plata (reportado por
      --    Monitoreo el 05/08/2026: retiros "que vuelven a salir" sin que nadie los
      --    pidiera). Medido ese día en la bolsa tarde: de 37 filas, 3 eran créditos
      --    (756852 +$28.000, 756853 +$20.000, 756865 +$45.000) y 34 débitos.
      --    ⚠️ NO sirve acá el criterio del Validador de Dispersiones (status_cd=2
      --    con daviplata_response vacío): en estas filas daviplata_response viene
      --    vacío SIEMPRE. El signo del monto es el único discriminador confiable.
      --
      -- 2. RECHAZADOS. -1 es terminal (después viene el reembolso), pero el dedup
      --    usaba max(status_cd) y -1 es el MENOR de los códigos, así que el rechazo
      --    quedaba tapado por cualquier versión anterior del documento: [0,-1] → 0
      --    → "Pendiente", [0,3,-1] → 3 → "Liberado", [1,-1] → 1 → "En proceso".
      --    Por eso los consecutivos 756657 y 756659, ya rechazados, seguían
      --    figurando como pendientes de revisar. Se detecta con min(status_cd) < 0,
      --    que ve el rechazo en cualquier versión.
      --
      -- 3. RE-COBROS SIN BATCH (v3.3.164). Un retiro real llega a 2/3 SOLO
      --    pasando por un batch de Daviplata (wallet_account_daviplata_cash_out_
      --    bach_id poblado y daviplata_response con la respuesta del banco). Un
      --    débito que NACE en estado final, sin batch y sin respuesta, no lo pidió
      --    nadie: es un ajuste manual de IT que vuelve a cobrar a la billetera
      --    (p. ej. para deshacer un reembolso). Pasó el 18/09/2026 a las 09:28:
      --    93 débitos creados por script en 20 s (consecutivos 768945→769037),
      --    uno por cada retiro que el 17/09 se rechazó por error con respuesta
      --    "Pago en curso". Entraban a la bolsa tarde como 93 retiros más:
      --    $10.114.609 / 153 en el tablero contra $6.172.789 / 60 en Trump —
      --    la diferencia era EXACTAMENTE esos 93 ($3.941.820). Medido sobre 60
      --    días, fuera de ese lote hay UN solo caso (21/08), así que el criterio
      --    no toca la bolsa normal. Se mira el batch con max() sobre todas las
      --    versiones del documento: si alguna lo tiene, el retiro fue real.
      --    ⚠️ Los pendientes (0) no tienen batch todavía y es normal: el
      --    criterio aplica sólo a los que ya están en estado final.
      --
      -- Dedup por _id: la tabla guarda una fila por versión del documento y
      -- created_at NO cambia entre versiones (verificado: n distintos = 1 en todos
      -- los _id con varias versiones), así que ni ROW_NUMBER ni
      -- argMax(status_cd, created_at) sirven para elegir la última — hay que
      -- razonar sobre el conjunto de estados, no sobre el orden temporal.
      SELECT _id                                                             AS id_tx,
             any(consecutive)                                                AS consecutivo,
             any(account_id)                                                 AS account_id,
             any(created_at)                                                 AS fecha,
             any(abs(toFloat64OrNull(JSONExtractString(amount,'cents'))/100)) AS monto,
             max(status_cd)                                                  AS estado_cd,
             ifNull(max(wallet_account_daviplata_cash_out_bach_id), '')      AS bach_id
      FROM picapmongoprod.wallet_account_transactions
      WHERE _type='WalletAccountDriverBalanceTransactionDaviplataCashOut'
        AND JSONExtractString(amount,'currency_iso')='COP'
        AND toFloat64OrZero(JSONExtractString(amount,'cents')) < 0
        AND created_at BETWEEN toDateTime('%{desde}','America/Bogota') AND toDateTime('%{hasta}','America/Bogota')
      GROUP BY _id
      HAVING min(status_cd) >= 0
         AND NOT (estado_cd IN (2, 3) AND bach_id = '')
    ),
    -- ANCLA por cuenta = último retiro ANTERIOR a la jornada (lookback cap 30d).
    -- Las señales de inflow se miran DESDE el ancla (plata acumulada desde el
    -- último cash-out ya revisado), no desde el inicio fijo de la jornada.
    -- Cap 30d (jun-2026: gap entre retiros p90=14d, p99=78d) cubre el 90%+ de los
    -- gaps completos; gaps mayores se revisan sobre los últimos 30d. AJUSTABLE.
    anclas AS (
      SELECT rw.account_id AS account_id,
             greatest(pr.ancla, toDateTime('%{desde}','America/Bogota') - INTERVAL 30 DAY) AS ancla
      FROM (SELECT DISTINCT account_id FROM retiros) rw
      LEFT JOIN (
        SELECT account_id, max(fecha) AS ancla FROM (
          SELECT account_id, created_at AS fecha,
                 ROW_NUMBER() OVER (PARTITION BY _id ORDER BY created_at DESC) AS rn
          FROM picapmongoprod.wallet_account_transactions
          WHERE _type='WalletAccountDriverBalanceTransactionDaviplataCashOut'
            AND JSONExtractString(amount,'currency_iso')='COP' AND status_cd IN (0,1,2)
            -- Solo débitos: un reembolso (crédito, mismo _type) no es un retiro
            -- anterior y si se tomaba como ancla corría la ventana de inflows
            -- hacia adelante, tapando señales legítimas.
            AND toFloat64OrZero(JSONExtractString(amount,'cents')) < 0
            AND created_at >= toDateTime('%{desde}','America/Bogota') - INTERVAL 30 DAY
            AND created_at <  toDateTime('%{desde}','America/Bogota')
        ) WHERE rn=1 GROUP BY account_id
      ) pr ON pr.account_id = rw.account_id
    ),
    -- Inflows relevantes (16 tipos) de las cuentas que retiran, dedup por _id,
    -- ENTRE su ancla y el fin de jornada. Un solo scan alimenta las señales.
    inflows AS (
      SELECT i.account_id AS account_id, i.tipo AS tipo, i.valor AS valor, i.descr AS descr
      FROM (
        SELECT account_id, _type AS tipo, description AS descr,
               toFloat64OrNull(JSONExtractString(amount,'cents'))/100 AS valor, created_at,
               ROW_NUMBER() OVER (PARTITION BY _id ORDER BY created_at DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions
        WHERE account_id IN (SELECT account_id FROM retiros)
          AND _type IN (
            'WalletAccountTransactionPocketConciliation','WalletAccountTransactionDirectPayment',
            'WalletAccountSendMoneyTransaction','WalletAccountTransactionDriverRecharge',
            'WalletAccountTransactionBookingHelpBonus','WalletAccountTransactionBookingDriverPayment',
            'WalletAccountTransactionPredictionDriverCredit','WalletAccountTransactionPredictionPassengerDiscount',
            'WalletAccountTransactionPenaltyCancelRefund','WalletAccountTransactionPenaltyCancelPayment',
            'WalletAccountTransactionPromoCodeMultipleUse','WalletAccountTransactionPromoCodeSingleUse',
            'WalletAccountTransactionDriverProPlanCheckout','WalletAccountTransactionBookingDriverIncentive',
            'WalletAccountTransactionBookingDriverRetention','WalletAccountTransactionBookingPassengerCharge',
            -- v3.3.145: pago de campaña (17º tipo). Entra por acá y no por un
            -- scan propio porque `inflows` ya hace exactamente la ventana que
            -- necesita: desde el ANCLA (el último cash out del piloto, tope 30
            -- días) hasta el fin de la jornada, con dedup por _id.
            'WalletAccountTransactionPromoCampaign'
          )
          AND JSONExtractString(amount,'currency_iso')='COP' AND status_cd IN (0,1,2)
          AND created_at >= toDateTime('%{desde}','America/Bogota') - INTERVAL 30 DAY
          AND created_at <= toDateTime('%{hasta}','America/Bogota')
      ) i
      INNER JOIN anclas a ON a.account_id = i.account_id
      WHERE i.rn=1 AND i.created_at > a.ancla
    ),
    alertas AS (
      SELECT account_id, 'BalanceDescuadrado' AS senal, abs(round(sum(valor))) AS monto
      FROM inflows
      WHERE tipo IN ('WalletAccountTransactionPocketConciliation','WalletAccountTransactionDirectPayment')
      GROUP BY account_id, tipo HAVING round(sum(valor)) != 0
      UNION ALL
      SELECT account_id, 'SendMoney>75k', valor FROM inflows WHERE tipo='WalletAccountSendMoneyTransaction' AND valor > 75000
      UNION ALL
      SELECT account_id, 'Recarga>100k', valor FROM inflows WHERE tipo='WalletAccountTransactionDriverRecharge' AND valor > 100000
      UNION ALL
      SELECT account_id, 'HelpBonus>300k', valor FROM inflows WHERE tipo='WalletAccountTransactionBookingHelpBonus' AND descr LIKE '%mensajer%' AND valor > 300000
      UNION ALL
      SELECT account_id, 'PagoServicio>500k', valor FROM inflows WHERE tipo='WalletAccountTransactionBookingDriverPayment' AND valor > 500000
      UNION ALL
      -- Tipos menores: umbrales-guardia + grupo "positivo=sospechoso" (aparicion
      -- en +). PenaltyCancelPayment va por umbral (2343 tx/1970 cuentas en + = comun).
      SELECT account_id, senal, monto FROM (
        SELECT account_id,
          multiIf(
            tipo IN ('WalletAccountTransactionDriverProPlanCheckout','WalletAccountTransactionBookingPassengerCharge','WalletAccountTransactionBookingDriverRetention'), 'PositivoSospechoso',
            tipo IN ('WalletAccountTransactionPenaltyCancelRefund','WalletAccountTransactionPenaltyCancelPayment') AND valor > 5000, 'PenaltyReversa>5k',
            tipo IN ('WalletAccountTransactionPredictionDriverCredit','WalletAccountTransactionPredictionPassengerDiscount') AND valor > 5000, 'Prediction>5k',
            tipo IN ('WalletAccountTransactionPromoCodeMultipleUse','WalletAccountTransactionPromoCodeSingleUse') AND valor > 60000, 'PromoCode>60k',
            tipo = 'WalletAccountTransactionBookingDriverIncentive' AND valor > 50000, 'Incentivo>50k',
            ''
          ) AS senal, valor AS monto
        FROM inflows WHERE valor > 0
      ) WHERE senal != ''
      UNION ALL
      -- v3.3.145 — REGLA NUEVA, pedida por Monitoreo: si el piloto recibió un
      -- pago de campaña desde su último cash out, el retiro va a revisión.
      --
      -- SIN UMBRAL a propósito: lo que interesa es el patrón "cobró campaña y
      -- retiró", no el monto. Medido sobre el 22/08/2026 marca 22 de 136
      -- retiros en la bolsa mañana (16,2%) y 10 de 30 en la tarde (33,3%).
      --
      -- ⚠️ La ventana es la del ANCLA, no la del rango consultado. Con el rango
      -- la regla era inaplicable en la bolsa mañana: esa ventana cierra a las
      -- 08:00:00 y el lote de campañas corre entre las 08:23 y las 08:35, así
      -- que medido sobre el 22 y el 23/08 daba 0 de 136 y 0 de 134. Con el
      -- ancla dispara en las dos bolsas, que es lo que se pidió.
      --
      -- Solo la pata POSITIVA: la reversión de un pago de campaña es una
      -- transacción del MISMO _type con cents negativo, y contarla dispararía
      -- la alerta por una plata que volvió. Un pago que se reversa DESPUÉS del
      -- retiro igual alerta, y está bien: al momento de retirar la tenía.
      --
      -- Una fila por pago, pero `n_reglas` cuenta señales DISTINTAS y `reglas`
      -- usa groupUniqArray, así que varios pagos del mismo piloto suman al
      -- monto y cuentan como UNA sola regla. Pasa seguido: las campañas
      -- escalonadas pagan varias veces en el mismo minuto.
      SELECT account_id, 'RevisarPagoCampañas', valor
      FROM inflows WHERE tipo = 'WalletAccountTransactionPromoCampaign' AND valor > 0
    ),
    alertas_agg AS (
      SELECT account_id, count(DISTINCT senal) AS n_reglas,
             arrayStringConcat(groupUniqArray(senal), ', ') AS reglas, round(sum(monto)) AS monto_alertas,
             -- v3.3.145: flag propio en vez de buscar el texto dentro de
             -- `reglas`, que es una cadena ya concatenada.
             max(senal = 'RevisarPagoCampañas') AS tiene_campana
      FROM alertas GROUP BY account_id
    ),
    empleados AS (
      SELECT DISTINCT account_id FROM picapmongoprod.wallet_account_transactions
      WHERE _type='WalletAccountTransactionBatchDispersion'
        AND created_at >= now() - INTERVAL 90 DAY
    ),
    usr AS (
      -- v3.3.118: wallet_accounts.company_id != '' → cuenta de CLIENTE B2B (compañía).
      -- Enlazamos a companies para nombre y usamos el company_id como id del titular.
      SELECT wa._id AS account_id,
             ifNull(toString(wa.company_id), '')  AS company_id,
             ifNull(toString(wa.company_id), '') != '' AS es_compania,
             p._id AS passenger_id,
             if(ifNull(toString(wa.company_id), '') != '', ifNull(c.name, ''), p.name) AS nombre,
             p.driver_enrollment_status_cd AS enr, p.created_at AS creado,
             parseDateTimeBestEffortOrNull(p.finished_enrollment_at) AS habilitado,
             (toString(p.expelled) IN ('true','1') OR toString(p.suspended) IN ('true','1')
              OR toString(p.is_deactivated) IN ('true','1')) AS bloqueado,
             wa._id IN (SELECT account_id FROM empleados) AS es_empleado
      FROM picapmongoprod.wallet_accounts wa FINAL
      LEFT JOIN picapmongoprod.passengers p FINAL ON p._id = wa.passenger_id
      LEFT JOIN (SELECT _id, name FROM picapmongoprod.companies FINAL) c ON c._id = wa.company_id
      WHERE wa._id IN (SELECT account_id FROM retiros)
    )
    SELECT * FROM (
      SELECT
        r.consecutivo                            AS consecutivo,
        r.id_tx                                  AS id_tx,
        formatDateTime(toTimeZone(r.fecha,'America/Bogota'),'%Y-%m-%d %H:%i:%S') AS fecha,
        r.account_id                             AS account_id,
        u.passenger_id                           AS passenger_id,
        u.company_id                             AS company_id,
        u.nombre                                 AS nombre,
        multiIf(u.es_compania, 'Compañía', u.es_empleado, 'Empleado', u.enr = 3, 'Piloto', 'Pasajero') AS tipo,
        dateDiff('day', if(u.enr = 3, ifNull(u.habilitado, u.creado), u.creado), now(), 'America/Bogota') AS dias_antiguedad,
        round(r.monto)                           AS monto_retiro,
        -- Estado de la dispersión al momento de consultar. 0 = pendiente por
        -- enviar (lo que Trump tiene en cola), 1 = en curso, 2 y 3 = finales.
        -- Un código desconocido se muestra tal cual ("Estado -1") en vez de
        -- etiquetarse mal: mejor que salte a la vista a que pase por otra cosa.
        r.estado_cd                              AS estado_cd,
        multiIf(r.estado_cd = 0,        'Pendiente',
                r.estado_cd = 1,        'En proceso',
                r.estado_cd IN (2, 3),  'Enviado',
                concat('Estado ', toString(r.estado_cd))) AS estado,
        -- RetiroGrande>1M: señal propia del retiro; NO aplica a empleados (nómina)
        -- NI a compañías (cliente B2B: retirar montos altos es su operación normal).
        ifNull(al.n_reglas, 0) + (round(r.monto) > 1000000 AND NOT u.es_empleado AND NOT u.es_compania) AS n_reglas,
        if(round(r.monto) > 1000000 AND NOT u.es_empleado AND NOT u.es_compania,
           if(empty(ifNull(al.reglas, '')), 'RetiroGrande>1M', concat(ifNull(al.reglas, ''), ', RetiroGrande>1M')),
           ifNull(al.reglas, ''))                AS reglas,
        multiIf(
          u.bloqueado,                                                                'ALERTA: bloqueado retirando',
          u.es_compania AND ifNull(al.n_reglas, 0) = 0,                               'OK: compañía (B2B)',
          u.es_compania,                                                              'REVISAR: compañía con alertas',
          u.es_empleado AND ifNull(al.n_reglas, 0) = 0,                               'OK: empleado (nomina)',
          u.es_empleado,                                                              'REVISAR: empleado con alertas',
          u.enr != 3 AND dateDiff('day', u.creado, now(), 'America/Bogota') < 30,      'BLOQUEAR: pasajero nuevo',
          u.enr != 3,                                                                 'REVISAR ORIGEN: pasajero',
          u.enr = 3 AND dateDiff('day', ifNull(u.habilitado, u.creado), now(), 'America/Bogota') < 30, 'MANUAL: piloto nuevo',
          -- v3.3.145: llegando acá ya quedaron afuera compañías, empleados,
          -- pasajeros y pilotos nuevos, así que esto SIEMPRE es un piloto
          -- establecido y la etiqueta dice la verdad. Va ANTES de la genérica
          -- para que el pago de campaña se vea en la decisión y no se pierda
          -- dentro de "con alertas"; el detalle completo igual sale en Reglas.
          -- Un piloto NUEVO con pago de campaña sigue cayendo en 'MANUAL:
          -- piloto nuevo' (más arriba): también amerita revisión, y ser cuenta
          -- nueva es la señal más fuerte de las dos.
          ifNull(al.tiene_campana, 0) = 1,                                            'REVISAR: piloto con pago de campañas',
          (ifNull(al.n_reglas, 0) + (round(r.monto) > 1000000)) > 0,                  'REVISAR: piloto con alertas',
                                                                                      'OK: piloto sin alertas'
        )                                        AS decision
      FROM retiros r
      LEFT JOIN usr u          ON u.account_id = r.account_id
      LEFT JOIN alertas_agg al ON al.account_id = r.account_id
      WHERE 1=1 %{filtro_ref} %{filtro_user}
    )
    WHERE 1=1 %{filtro_alertas}
    ORDER BY %{orden}
  SQL

  # Estadísticas de la bolsa Cash Out (NO afectadas por filtros de fila):
  # cantidad de pilotos/pasajeros/empleados que desean retirar + total de la bolsa.
  # Empleado = cuenta que recibió BatchDispersion en los últimos 90 días (nómina).
  # ═══════════════════════════════════════════════════════════════════════════
  # v3.3.146: Frescura de la réplica Mongo → ClickHouse.
  #
  # El portal lee una RÉPLICA, no la base viva. El pipeline (Singer/Stitch,
  # marca cada fila con `_sdc_batched_at`) corre **cada 30 minutos exactos**,
  # en punto y y media — verificado el 24/08/2026: 06:30, 07:00, 07:30 … 11:30.
  # O sea que incluso sano el tablero va entre 0 y ~40 minutos atrás de Trump,
  # que sí lee Mongo en vivo.
  #
  # Nada en el portal mostraba eso. La píldora "● En vivo · ClickHouse" sale de
  # /api/status, que es un `SELECT version()`: prueba que la API responda, no
  # que los datos estén frescos. El 24/08/2026 el pipeline se saltó las
  # corridas de las 12:00 y las 12:30 y el módulo siguió diciendo "en vivo" con
  # una bolsa de 78 minutos atrás — faltaban 4 retiros (consecutivos 761862 a
  # 761865) que Trump ya mostraba, y desde la pantalla no había forma de
  # saberlo: parecía que no existían.
  #
  # Ventana de 2 días y no "hoy": si el pipeline se cae de noche, filtrar por
  # hoy no devuelve ninguna fila y max() sale NULL — se perdería justamente el
  # aviso en el caso más grave.
  # ═══════════════════════════════════════════════════════════════════════════
  Q_FRESCURA_REPLICA = <<~'SQL'
    SELECT
      formatDateTime(toTimeZone(max(_sdc_batched_at), 'America/Bogota'), '%Y-%m-%d %H:%i:%S') AS ultimo_batch,
      formatDateTime(toTimeZone(now(), 'America/Bogota'), '%Y-%m-%d %H:%i:%S')                AS ahora_ch,
      dateDiff('minute', max(_sdc_batched_at), now())                                         AS atraso_min
    FROM picapmongoprod.wallet_account_transactions
    WHERE created_at >= now() - INTERVAL 2 DAY
  SQL

  Q_CASH_OUT_STATS = <<~'SQL'
    WITH empleados AS (
      SELECT DISTINCT account_id FROM picapmongoprod.wallet_account_transactions
      WHERE _type='WalletAccountTransactionBatchDispersion'
        AND created_at >= now() - INTERVAL 90 DAY
    ),
    retiros AS (
      -- MISMO universo que el CTE retiros de Q_CASH_OUT: si esto y el tablero no
      -- filtran igual, el "Total bolsa" no cuadra con la suma de las filas.
      -- Toda solicitud creada en la ventana, sin filtrar por avance de la
      -- dispersión, pero SIN reembolsos (créditos: cents > 0, no son un retiro
      -- nuevo) y SIN rechazados (min(status_cd) < 0; max() no los ve porque -1 es
      -- el menor de los códigos). Ver el comentario largo en Q_CASH_OUT.
      -- El estado se conserva para reportar aparte "pendiente por enviar"
      -- (status 0), que es lo que cuadra 1:1 con la cola de Trump.
      -- v3.3.164: tampoco entran los re-cobros manuales (estado final sin
      -- batch); ver el punto 3 del comentario de Q_CASH_OUT.
      SELECT any(account_id) AS account_id,
             any(abs(toFloat64OrNull(JSONExtractString(amount,'cents'))/100)) AS monto,
             max(status_cd)  AS estado_cd,
             ifNull(max(wallet_account_daviplata_cash_out_bach_id), '') AS bach_id
      FROM picapmongoprod.wallet_account_transactions
      WHERE _type='WalletAccountDriverBalanceTransactionDaviplataCashOut'
        AND JSONExtractString(amount,'currency_iso')='COP'
        AND toFloat64OrZero(JSONExtractString(amount,'cents')) < 0
        AND created_at BETWEEN toDateTime('%{desde}','America/Bogota') AND toDateTime('%{hasta}','America/Bogota')
      GROUP BY _id
      HAVING min(status_cd) >= 0
         AND NOT (estado_cd IN (2, 3) AND bach_id = '')
    ),
    clasificado AS (
      -- v3.3.118: company_id != '' → cliente B2B (Compañía). Se cuenta aparte para
      -- no colapsar todas las compañías en un solo 'Pasajero' con pid vacío.
      SELECT r.monto, r.estado_cd, p._id AS pid, ifNull(toString(wa.company_id), '') AS cid,
             multiIf(ifNull(toString(wa.company_id), '') != '',           'Compañía',
                     r.account_id IN (SELECT account_id FROM empleados),   'Empleado',
                     p.driver_enrollment_status_cd = 3,                    'Piloto',
                     'Pasajero') AS tipo
      FROM retiros r
      LEFT JOIN picapmongoprod.wallet_accounts wa FINAL ON wa._id = r.account_id
      LEFT JOIN picapmongoprod.passengers      p  FINAL ON p._id  = wa.passenger_id
    )
    SELECT
      countDistinctIf(pid, tipo = 'Piloto')   AS pilotos,
      countDistinctIf(pid, tipo = 'Pasajero') AS pasajeros,
      countDistinctIf(pid, tipo = 'Empleado') AS empleados,
      countDistinctIf(cid, tipo = 'Compañía') AS companias,
      round(sumIf(monto, tipo = 'Piloto'))    AS monto_pilotos,
      round(sumIf(monto, tipo = 'Pasajero'))  AS monto_pasajeros,
      round(sumIf(monto, tipo = 'Empleado'))  AS monto_empleados,
      round(sumIf(monto, tipo = 'Compañía'))  AS monto_companias,
      count()                                 AS n_retiros,
      round(sum(monto))                       AS total_bolsa,
      -- Subconjunto que Trump todavía tiene en "Pendiente por enviar".
      countIf(estado_cd = 0)                  AS n_pendientes,
      round(sumIf(monto, estado_cd = 0))      AS total_pendiente
    FROM clasificado
  SQL

  # ═══════════════════════════════════════════════════════════════════════════
  # v3.3.173: Rechazos del Cash Out — botón "Rechazos" del tablero Colombia.
  # Una fila por RETIRO rechazado (DaviplataCashOut en COP que en alguna versión
  # del documento quedó en status_cd = -1; ver punto 2 del comentario de
  # Q_CASH_OUT: max() no ve el -1, min() sí).
  #
  # Cómo se arma cada fecha (verificado sobre 60 días, 974 rechazos):
  #   · Fecha retiro   = created_at de la solicitud.
  #   · Fecha reembolso = created_at de la transacción de devolución, que se
  #     enlaza con reverted_to_id del retiro (la devolución tiene el mismo _type,
  #     cents POSITIVO y reverted_from_id apuntando de vuelta). El 100% de los
  #     rechazos de esos 60 días tiene su devolución, siempre en status 2.
  #   · Fecha rechazo  = primer updated_at visto con status -1, acotado por la
  #     fecha del reembolso. Trump rechaza y devuelve en la misma acción (en 445
  #     casos las dos marcas coinciden al segundo); en los otros 529 el
  #     updated_at se volvió a tocar días después (mediana ~7 días) sin que el
  #     rechazo cambiara, así que tomado solo daba una fecha falsa. El lote de
  #     Daviplata (wallet_account_daviplata_cash_out_baches) no guarda la hora
  #     de la respuesta del banco, así que no hay una marca mejor.
  #   · motivo = daviplata_response de la versión rechazada (lo que dijo el
  #     banco: "Cuenta no existe", "PROD DEST NO HABILITADO…").
  #
  # Placeholders: %{filtro} (fecha o id_tx/consecutivo, armado en el controller)
  # y %{filtro_final} (sobre las fechas calculadas, con RECHAZO_FECHA_SQL).
  # La tabla está ordenada por _id: buscar por id_tx es instantáneo y por
  # consecutivo sobre todo el histórico tarda ~1 s, así que esas búsquedas no
  # se acotan por fecha.
  # ═══════════════════════════════════════════════════════════════════════════
  # v3.3.174: la fecha de rechazo tal como la calcula Q_CASH_OUT_RECHAZOS, para
  # filtrar por ella en %{filtro_final} (modal "Rechazos" con "Fecha rechazo" y
  # hoja RECHAZOS del informe). Usa los alias r/rb de la query.
  RECHAZO_FECHA_SQL = "if(rb._id = '', r.upd_rechazo, least(r.upd_rechazo, rb.fecha_reembolso))".freeze

  Q_CASH_OUT_RECHAZOS = <<~'SQL'
    WITH rechazos AS (
      SELECT _id                                                                AS id_tx,
             any(consecutive)                                                   AS consecutivo,
             any(account_id)                                                    AS account_id,
             any(created_at)                                                    AS fecha_retiro,
             any(abs(toFloat64OrNull(JSONExtractString(amount,'cents'))/100))   AS monto,
             minIf(updated_at, status_cd < 0)                                   AS upd_rechazo,
             ifNull(anyIf(reverted_to_id, ifNull(reverted_to_id,'') != ''), '') AS reembolso_id,
             ifNull(anyIf(daviplata_response, status_cd < 0), '')               AS motivo
      FROM picapmongoprod.wallet_account_transactions
      WHERE _type='WalletAccountDriverBalanceTransactionDaviplataCashOut'
        AND JSONExtractString(amount,'currency_iso')='COP'
        AND toFloat64OrZero(JSONExtractString(amount,'cents')) < 0
        %{filtro}
      GROUP BY _id
      HAVING min(status_cd) < 0
    ),
    reembolsos AS (
      SELECT _id, min(created_at) AS fecha_reembolso
      FROM picapmongoprod.wallet_account_transactions
      WHERE _id IN (SELECT reembolso_id FROM rechazos WHERE reembolso_id != '')
      GROUP BY _id
    ),
    usr AS (
      SELECT wa._id AS account_id,
             ifNull(toString(wa.company_id), '') != '' AS es_compania,
             if(ifNull(toString(wa.company_id), '') != '', ifNull(c.name, ''), ifNull(p.name, '')) AS nombre,
             p.driver_enrollment_status_cd AS enr
      FROM picapmongoprod.wallet_accounts wa FINAL
      LEFT JOIN picapmongoprod.passengers p FINAL ON p._id = wa.passenger_id
      LEFT JOIN (SELECT _id, name FROM picapmongoprod.companies FINAL) c ON c._id = wa.company_id
      WHERE wa._id IN (SELECT account_id FROM rechazos)
    )
    SELECT
      r.id_tx                                                                   AS id_tx,
      r.consecutivo                                                             AS consecutivo,
      formatDateTime(toTimeZone(r.fecha_retiro,'America/Bogota'),'%Y-%m-%d %H:%i:%S') AS fecha_retiro,
      formatDateTime(toTimeZone(if(rb._id = '', r.upd_rechazo, least(r.upd_rechazo, rb.fecha_reembolso)),
                                'America/Bogota'),'%Y-%m-%d %H:%i:%S')          AS fecha_rechazo,
      if(rb._id = '', '',
         formatDateTime(toTimeZone(rb.fecha_reembolso,'America/Bogota'),'%Y-%m-%d %H:%i:%S')) AS fecha_reembolso,
      -- Compañía (cliente B2B, company_id) se deja aparte: su "nombre" es el de
      -- la empresa, no el de un usuario o piloto.
      multiIf(u.es_compania, 'Compañía', u.enr = 3, 'Piloto', 'Usuario')        AS tipo,
      u.nombre                                                                  AS nombre,
      round(r.monto)                                                            AS valor_tx,
      r.motivo                                                                  AS motivo
    FROM rechazos r
    LEFT JOIN reembolsos rb ON rb._id = r.reembolso_id
    LEFT JOIN usr u         ON u.account_id = r.account_id
    -- v3.3.174: %{filtro_final} filtra sobre las fechas ya calculadas (la hoja
    -- RECHAZOS del informe pide los rechazos OCURRIDOS en la jornada, no los
    -- retiros pedidos en ella). El modal lo pasa vacío.
    WHERE 1=1 %{filtro_final}
    ORDER BY r.fecha_retiro DESC
    LIMIT 2000
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # CASH OUT — VISIÓN GENERAL (por USUARIO no por retiro)
  # De los usuarios distintos que pidieron cash out en COP (rango %{filtro_fecha}
  # o histórico), cuántos retiran en AUTOMÁTICO vs REVISIÓN MANUAL, por tipo.
  # Excluye expulsados. Replica la lógica de decisión del motor (Q_CASH_OUT) a
  # nivel de usuario, SIN el eje de alertas por inflows (ese se evalúa retiro por
  # retiro en el tablero diario). Reglas:
  #   Manual   si: bloqueado (suspendido/desactivado) o en blacklist.
  #   Piloto   → automático si cuenta ≥30 días (piloto nuevo = manual).
  #   Pasajero → automático solo si ≥30 días Y en whitelist (base = REVISAR ORIGEN).
  #   Empleado / Compañía → automático (su base es 'OK' salvo alertas).
  # Devuelve: tipo, total, auto, manual (usuarios distintos).
  # ════════════════════════════════════════════════════════════════════════
  Q_CASH_OUT_VISION_GENERAL = <<~'SQL'
    WITH
    /* Empleados: cuentas que reciben dispersión por nómina (batch dispersion). */
    empleados AS (
        SELECT DISTINCT account_id
        FROM picapmongoprod.wallet_account_transactions
        WHERE _type = 'WalletAccountTransactionBatchDispersion'
          AND created_at >= now() - INTERVAL 365 DAY
    ),
    /* Cuentas que pidieron cash out en COP. Sin %{filtro_fecha} = histórico
       completo; con rango = solo las que retiraron dentro del período.
       v3.3.125: solo débitos (cents < 0). Un reembolso es del mismo _type pero en
       crédito, y hacía figurar como "usuario que pidió retiro" a alguien cuyo
       único movimiento del período fue la devolución de un retiro rechazado. */
    cuentas_retiro AS (
        SELECT DISTINCT account_id
        FROM picapmongoprod.wallet_account_transactions
        WHERE _type = 'WalletAccountDriverBalanceTransactionDaviplataCashOut'
          AND JSONExtractString(amount, 'currency_iso') = 'COP'
          AND toFloat64OrZero(JSONExtractString(amount, 'cents')) < 0
          %{filtro_fecha}
    ),
    /* Atributos por usuario (tipo, bloqueo, antigüedad) — igual que Q_CASH_OUT. */
    usuarios AS (
        SELECT
            ifNull(toString(wa.company_id), '')                        AS company,
            r.account_id IN (SELECT account_id FROM empleados)          AS es_emp,
            p._id                                                       AS pid,
            p.driver_enrollment_status_cd                               AS enr,
            (toString(p.expelled)       IN ('true','1')
             OR toString(p.suspended)   IN ('true','1')
             OR toString(p.is_deactivated) IN ('true','1'))            AS bloqueado,
            lower(ifNull(toString(p.expelled), ''))                     AS expelled_flag,
            dateDiff('day',
                     if(p.driver_enrollment_status_cd = 3,
                        ifNull(parseDateTimeBestEffortOrNull(p.finished_enrollment_at), p.created_at),
                        p.created_at),
                     now(), 'America/Bogota')                           AS dias_antiguedad
        FROM cuentas_retiro r
        LEFT JOIN picapmongoprod.wallet_accounts wa FINAL ON wa._id = r.account_id
        LEFT JOIN picapmongoprod.passengers      p  FINAL ON p._id  = wa.passenger_id
    ),
    /* Estado de lista por pasajero (whitelist/blacklist) desde las revisiones. */
    listas AS (
        SELECT passenger_id,
               if(countIf(decision = 'con_novedad') > 0, 'blacklist', 'whitelist') AS lista
        FROM picapmongoprod.cash_out_revisiones FINAL
        WHERE passenger_id != ''
        GROUP BY passenger_id
    ),
    /* Un registro por usuario, con su tipo y si retira automático (motor). */
    clasif AS (
        SELECT
            if(u.company != '', u.company, u.pid)                       AS uid,
            multiIf(u.company != '', 'Compañía',
                    u.es_emp,         'Empleado',
                    u.enr = 3,        'Piloto',
                    'Pasajero')                                         AS tipo,
            multiIf(
                u.bloqueado,                    0,
                l.lista = 'blacklist',          0,
                u.company != '',                1,   -- Compañía (B2B): OK salvo alertas
                u.es_emp,                       1,   -- Empleado (nómina): OK salvo alertas
                u.enr = 3,                      if(u.dias_antiguedad >= 30, 1, 0),         -- Piloto
                if(u.dias_antiguedad >= 30 AND l.lista = 'whitelist', 1, 0)                -- Pasajero
            )                                                           AS es_auto
        FROM usuarios u
        LEFT JOIN listas l ON l.passenger_id = u.pid
        WHERE u.expelled_flag != 'true'          -- excluye expulsados
    )
    SELECT
        tipo                             AS tipo,
        uniqExact(uid)                   AS total,
        uniqExactIf(uid, es_auto = 1)    AS auto,
        uniqExactIf(uid, es_auto = 0)    AS manual
    FROM clasif
    WHERE uid != ''
    GROUP BY tipo
  SQL

  Q_VALIDADOR_DISPERSIONES = <<~'SQL'
    SELECT * EXCEPT rn
    FROM (
      SELECT
        -- v3.3.120 FIX TZ: `wat.created_at` viene en UTC, y mostrarlo crudo
        -- dejaba la hora +5h adelantada (una tx de las 06:09 a. m. de Bogotá
        -- salía como 11:09 a. m., un horario que "todavía no pasó"). El filtro
        -- Desde/Hasta ya interpreta las fechas como Bogotá (ver el WHERE), así
        -- que la columna tenía que ir en la misma zona para ser coherente.
        -- Mismo patrón que Q_RECAUDOS sobre esta misma tabla.
        toTimeZone(wat.created_at, 'America/Bogota')                  AS creacion_tx,
        wat._id                                                       AS id_tx,
        wa.passenger_id                                               AS id_user,
        p.name                                                        AS name_user,
        JSONExtractString(wat.amount, 'currency_iso')                 AS moneda,
        toFloat64OrNull(JSONExtractString(wat.amount, 'cents')) / 100 AS valor,
        bk.name                                                       AS name_bank,
        -- Datos que registró el piloto/usuario para el retiro. Se enlazan por
        -- wat.bank_account_id (la cuenta EXACTA usada en la transacción), no por
        -- passenger_id, para evitar fan-out y traer siempre la cuenta correcta.
        -- Tipo de cuenta legible.
        --   ba.type_cd = 2  → depósito electrónico (Daviplata, 'DP' en la BD).
        --     Estas cuentas NO tienen bank_account_type_id, por eso el campo
        --     salía vacío. Se muestra 'Depósito'.
        --   ba.type_cd = 3  → cuenta bancaria; el subtipo (Cuenta de ahorros /
        --     corriente / Tarjeta de crédito) viene en bank_account_types.name.
        CASE
          WHEN ba.type_cd = 2 THEN 'Depósito'
          ELSE bat.name
        END                                                           AS tipo_cuenta,
        ba.number                                                     AS numero_cuenta,
        ba.fiscal_number                                              AS documento,
        wat.consecutive                                               AS consecutivo,
        wat.wallet_account_daviplata_cash_out_bach_id                 AS bach_id,
        -- Fecha Liberación: cuándo Financiera liberó/envió la bolsa al banco.
        -- NULL = el retiro todavía no salió en ninguna bolsa liberada.
        -- v3.3.120: va en Bogotá igual que creacion_tx, para que las dos fechas
        -- de la fila sigan siendo comparables entre sí y con el filtro.
        toTimeZone(bach.last_try_at, 'America/Bogota')                AS fecha_liberacion,
        wat.daviplata_response                                        AS daviplata_response,
        wat.status_cd                                                 AS status_cd,
        CASE
          WHEN wat.status_cd = -1 THEN 'Rechazado'
          WHEN (wat.daviplata_response = '' OR wat.daviplata_response IS NULL)
               AND wat.status_cd = 2 THEN 'Reembolso'
          WHEN wat.status_cd = 2 THEN 'Aprobado'
          WHEN wat.status_cd = 0 THEN 'Pendiente'
          WHEN wat.status_cd = 3 THEN 'Pendiente'
          WHEN wat.status_cd = 1 THEN 'Pago exitoso'
          ELSE 'Otro'
        END                                                           AS estado,
        -- Estado crudo del proveedor (enum de Picap derivado de status_cd).
        -- -1=failure (confirmado), 1/2=success, 0/3=pending.
        CASE
          WHEN wat.status_cd = -1      THEN 'failure'
          WHEN wat.status_cd IN (1, 2) THEN 'success'
          WHEN wat.status_cd IN (0, 3) THEN 'pending'
          ELSE concat('status_cd=', toString(wat.status_cd))
        END                                                           AS estado_proveedor,
        -- v3.3.121: el ORDER BY de la ventana tiene que usar la MISMA expresión
        -- que el SELECT. Con `GROUP BY ALL` las claves de agrupación son las
        -- expresiones del SELECT, y desde que creacion_tx pasó a ser
        -- `toTimeZone(wat.created_at, …)`, la columna cruda `wat.created_at` ya
        -- no es una de ellas: las ventanas se evalúan DESPUÉS de agrupar, así
        -- que referenciarla cruda revienta con NOT_AN_AGGREGATE. La conversión
        -- de zona es monótona, así que el orden (y por lo tanto qué fila gana
        -- el rn = 1) es exactamente el mismo.
        ROW_NUMBER() OVER (
          PARTITION BY wat._id
          ORDER BY toTimeZone(wat.created_at, 'America/Bogota') DESC
        )                                                             AS rn
      FROM picapmongoprod.wallet_account_transactions wat
      LEFT JOIN picapmongoprod.wallet_accounts wa  ON wat.account_id = wa._id
      LEFT JOIN picapmongoprod.passengers     p   ON wa.passenger_id = p._id
      LEFT JOIN picapmongoprod.bank_accounts  ba  ON wat.bank_account_id = ba._id
      LEFT JOIN picapmongoprod.bank_account_types bat ON ba.bank_account_type_id = bat._id
      LEFT JOIN picapmongoprod.banks          bk  ON ba.bank_id     = bk._id
      -- Batch de Daviplata CashOut → Fecha Liberación.
      -- FINAL es OBLIGATORIO: la tabla es ReplacingMergeTree ordenada por _id, y
      -- sin fusionar puede haber varias versiones del mismo batch. Sin FINAL, un
      -- batch reliberado duplica la fila o muestra un last_try_at viejo.
      -- Se proyecta sólo (_id, last_try_at) para no arrastrar los blobs de
      -- archivos (file_sent_*, file_received_*, file_registers_*).
      LEFT JOIN (
        SELECT _id, last_try_at
        FROM picapmongoprod.wallet_account_daviplata_cash_out_baches FINAL
      ) bach ON wat.wallet_account_daviplata_cash_out_bach_id = bach._id
      WHERE
        wat.created_at BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
                           AND toDateTime('%{fecha_hasta}', 'America/Bogota')
        AND notEmpty(wat.consecutive)
        AND wat.consecutive != ''
        %{filtro_extra}
      GROUP BY ALL
    )
    WHERE rn = 1
    ORDER BY creacion_tx DESC
  SQL

  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ Q_CAMPAIGN_VALIDATOR  v1.0                                               ║
  # ║ Endpoint: GET /api/campaign_validator/cargar_async?desde=&hasta=         ║
  # ║ NOTAS DE SCHEMA:                                                         ║
  # ║   • campaign_id: columna directa en wallet_account_transactions.         ║
  # ║     Si no existe usar: toString(JSONExtractString(metadata,'campaign_id'))║
  # ║   • picapmongoprod.campaigns: si no existe, reemplazar el CTE camp       ║
  # ║     con '' AS nombre_camp, '' AS tyc en el SELECT final.                 ║
  # ║   • monitoreo / trump / fraude: se añaden en v1.1 vía bookings+trump.   ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_CAMPAIGN_VALIDATOR = <<~'SQL'
    WITH
    /* 1. Transacciones de pago de campaña en el rango */
    wat_raw AS (
        SELECT
            _id,
            account_id,
            toTimeZone(created_at, 'America/Bogota')                         AS fecha_tx,
            toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100        AS valor,
            JSONExtractString(amount, 'currency_iso')                        AS moneda,
            toString(campaign_id)                                            AS campaign_id,
            confirmed_booking_cycle_campaign_cycle_id                        AS cycle_id,
            ROW_NUMBER() OVER (
                PARTITION BY _id
                ORDER BY ifNull(_sdc_batched_at, created_at) DESC
            ) AS rn
        FROM picapmongoprod.wallet_account_transactions
        WHERE lower(_type) = 'walletaccounttransactionpromocampaign'
          AND created_at BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
                             AND toDateTime('%{fecha_hasta}', 'America/Bogota')
    ),
    wat AS (SELECT * FROM wat_raw WHERE rn = 1),

    /* v3.3.140: servicios que respaldan cada pago. La columna "# Servicios" del
       Seguimiento venía con un 0 literal en el SELECT, así que la tabla mostraba
       0 servicios para TODOS los pagos. Los bookings del ciclo vienen como un
       string JSON ('["id","id",…]'): se limpia y se cuentan los elementos no
       vacíos — un ciclo sin bookings ('[]') tiene que dar 0, no 1. */
    cyc AS (
        SELECT
            cc._id AS cycle_id,
            length(arrayFilter(x -> x != '', splitByString(
                '","',
                replaceAll(replaceAll(assumeNotNull(ifNull(cc.booking_ids, '[]')), '["', ''), '"]', '')
            ))) AS n_servicios
        FROM picapmongoprod.confirmed_booking_cycle_campaign_cycles AS cc FINAL
        WHERE cc._id IN (SELECT DISTINCT cycle_id FROM wat WHERE notEmpty(toString(cycle_id)))
    ),

    /* 2. Wallet accounts → passenger_id del piloto */
    wa AS (
        SELECT _id,
               argMax(passenger_id, ifNull(_sdc_batched_at, created_at)) AS passenger_id
        FROM picapmongoprod.wallet_accounts
        WHERE _id IN (SELECT DISTINCT account_id FROM wat WHERE notEmpty(account_id))
        GROUP BY _id
    ),

    /* 3. Nombre, país y ciudad del piloto */
    drv AS (
        SELECT
            _id,
            argMax(
                trim(CONCAT(name,
                     if(notEmpty(ifNull(last_name, '')), CONCAT(' ', last_name), ''))),
                _sdc_batched_at
            )                                                        AS nombre,
            argMax(g_country,       _sdc_batched_at)                 AS pais,
            argMax(g_adm_area_lv_1, _sdc_batched_at)                 AS ciudad
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT DISTINCT passenger_id FROM wa WHERE notEmpty(passenger_id))
        GROUP BY _id
    ),

    /* 4. Nombre de la campaña. v3.3.62: terms_url no existe en picapmongoprod.campaigns.
       v3.3.67: campaigns.name suele ser string plano (no JSON). Defensivo:
       intentar JSON con clave 'es'; si no aplica, usar name crudo. */
    camp AS (
        SELECT
            _id,
            argMax(
                coalesce(
                    nullIf(JSONExtractString(name, 'es'), ''),
                    name
                ),
                updated_at
            ) AS nombre_camp,
            -- v3.3.140: el TyC también salía vacío ('' literal en el SELECT),
            -- así que la columna TyC del Seguimiento nunca tenía el enlace.
            argMax(ifNull(terms_conditions, ''), updated_at) AS tyc
        FROM picapmongoprod.campaigns
        WHERE notEmpty(_id)
          AND _id IN (SELECT DISTINCT campaign_id FROM wat WHERE notEmpty(campaign_id))
        GROUP BY _id
    )

    SELECT
        w._id                          AS id_tx,
        w.fecha_tx,
        wa.passenger_id                AS driver_id,
        ifNull(drv.nombre, '')         AS nombre,
        ifNull(drv.pais,   '')         AS pais,
        ifNull(drv.ciudad, '')         AS ciudad,
        w.campaign_id                  AS id_camp,
        ifNull(camp.nombre_camp, '')   AS nombre_camp,
        w.valor,
        w.moneda,
        ifNull(camp.tyc, '')           AS tyc,
        ifNull(cyc.n_servicios, 0)     AS servicios,
        -- monitoreo / trump / fraude se resuelven en el front cruzando por id_tx
        -- con el Detallado, que es quien tiene el dato por servicio. Acá quedan
        -- vacíos a propósito: duplicar ese cálculo en SQL haría que las dos
        -- pestañas puedan contradecirse.
        ''                             AS monitoreo,
        '(sin alerta)'                 AS trump,
        0                              AS fraud_suspect
    -- v3.3.63: INNER → LEFT en wa (no perder tx cuando wallet_account no está en CH).
    FROM wat w
    LEFT  JOIN wa   ON wa._id    = w.account_id
    LEFT  JOIN drv  ON drv._id   = wa.passenger_id
    LEFT  JOIN camp ON camp._id  = w.campaign_id
    LEFT  JOIN cyc  ON cyc.cycle_id = w.cycle_id
    ORDER BY w.fecha_tx DESC
    SETTINGS join_use_nulls = 1
  SQL

  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ Q_CAMPAIGN_VALIDATOR_DETALLE  v3.3.72                                    ║
  # ║ Query rica que pobla la tab "Detallado" con info por servicio:           ║
  # ║   id_booking, timestamps (aceptado/llegó/finalizado/fecha),              ║
  # ║   nombres conductor/pasajero, empresa/país/ciudad, IMEI driver+passenger,║
  # ║   status_carrera, valor_campana/tyc, revision_imei (mismo IMEI / multi), ║
  # ║   reason_text (Regla Trump), regla_distancia (Monitoreo: geoDistance     ║
  # ║   con umbral 450m COL / 280m MX,NI), service_type.                       ║
  # ║                                                                          ║
  # ║ NO afecta tab Estadística (esa usa Q_CAMPAIGN_VALIDATOR v1).             ║
  # ║ Filtros: PromoCampaign en rango + bookings status_cd=4 (finalizados).    ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_CAMPAIGN_VALIDATOR_DETALLE = <<~'SQL'
    WITH
    /* v3.3.75: PREWHERE en _type — PromoCampaign es solo una fracción de wat,
       permite a CH skip la mayoría de bloques antes de aplicar el FINAL. */
    q_wat AS (
        SELECT
            wat._id,
            toTimeZone(wat.created_at, 'America/Bogota')                         AS created_at,
            intDiv(toInt64OrZero(JSONExtractString(wat.amount, 'cents')), 100)   AS amount,
            wat.confirmed_booking_cycle_campaign_cycle_id                        AS cycle_id
        FROM picapmongoprod.wallet_account_transactions AS wat FINAL
        PREWHERE wat._type = 'WalletAccountTransactionPromoCampaign'
        WHERE toTimeZone(wat.created_at, 'America/Bogota')
              BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
              AND     toDateTime('%{fecha_hasta}', 'America/Bogota')
    ),
    q_cycles AS (
        SELECT cc._id, cc.confirmed_booking_cycle_campaign_id, cc.booking_ids
        FROM picapmongoprod.confirmed_booking_cycle_campaign_cycles AS cc FINAL
        INNER JOIN (SELECT DISTINCT cycle_id FROM q_wat WHERE notEmpty(toString(cycle_id))) cid
            ON cc._id = cid.cycle_id
    ),
    q_camp AS (
        SELECT
            c._id,
            coalesce(nullIf(JSONExtractString(c.name, 'es'), ''), c.name) AS campaign_name,
            c.terms_conditions                                            AS tyc
        FROM picapmongoprod.campaigns AS c FINAL
        INNER JOIN (
            SELECT DISTINCT confirmed_booking_cycle_campaign_id AS id
            FROM q_cycles WHERE notEmpty(toString(confirmed_booking_cycle_campaign_id))
        ) cid ON c._id = cid.id
    ),
    campaign_data_expanded AS (
        SELECT
            trimBoth(replaceAll(flattened, '"', '')) AS booking_id,
            cc._id                                   AS cycle_id,
            cc.confirmed_booking_cycle_campaign_id   AS campaign_id,
            w.created_at, w._id AS transaction_id, w.amount
        FROM q_cycles cc
        INNER JOIN q_wat w ON w.cycle_id = cc._id
        ARRAY JOIN assumeNotNull(splitByString(
            '","',
            replaceAll(replaceAll(assumeNotNull(ifNull(cc.booking_ids, '[]')), '["', ''), '"]', '')
        )) AS flattened
        WHERE flattened != ''
    ),
    /* v3.3.140: UNA fila por (servicio × campaña), no por (servicio × pago).
       Antes `transaction_id` y `amount` estaban en el GROUP BY, así que un ciclo
       con N pagos multiplicaba por N cada uno de sus bookings: un piloto con 138
       pagos sobre un ciclo de 44 servicios generaba 6.072 filas idénticas. Como
       el Detallado corta a las primeras filas, esas 6.072 tapaban al resto de
       los servicios y parecía que faltaban.
       El pago que se muestra es el MÁS RECIENTE del servicio (id_tx, valor y
       fecha_bono salen todos de él, para que la fila sea consistente), y
       `pagos_asociados` dice cuántos pagos lo incluyeron. */
    campaign_data AS (
        SELECT
            cde.booking_id,
            max(cde.created_at)                        AS dat_created,
            c.campaign_name,
            c._id AS campaign_id,
            c.tyc,
            argMax(cde.transaction_id, cde.created_at) AS transaction_id,
            argMax(cde.amount, cde.created_at)         AS valor_bono,
            countDistinct(cde.transaction_id)          AS pagos_asociados
        FROM campaign_data_expanded cde
        LEFT JOIN q_camp c ON c._id = cde.campaign_id
        GROUP BY cde.booking_id, c.campaign_name, c._id, c.tyc
    ),
    /* v3.3.75: PREWHERE permite a CH skip bloques antes de leer todas las
       columnas. Mucho más rápido que el patrón (SELECT * FROM x FINAL) JOIN. */
    q_booking_ids AS (
        SELECT DISTINCT booking_id FROM campaign_data_expanded WHERE notEmpty(booking_id)
    ),
    q_bookings AS (
        SELECT
            b._id, b.driver_id, b.passenger_id, b.passenger_session_id, b.driver_session_id,
            b.status_cd, b.requested_service_type_id, b.company_id, b.country_id, b.city_id,
            intDiv(toInt64OrZero(JSONExtractString(b.final_cost, 'cents')), 100) AS final_cost,
            b.is_campaign_fraud_suspect,
            b.reasons_to_verify,
            /* v3.3.85: regex previo (.?) solo permitía 0-1 chars entre 24 y coordinates,
               así que casi nunca matcheaba → todos los servicios salían SIN_COORDENADAS.
               Ahora .*? (non-greedy) salta cualquier número de chars hasta coordinates.
               También \s* (cero o más espacios) en vez de \s (exactamente uno). */
            toFloat64OrNull(extract(ifNull(b.events, ''), 'event_cd":24.*?coordinates":\s*\[\s*([+-]?\d+\.\d+)')) AS drop_lon,
            toFloat64OrNull(extract(ifNull(b.events, ''), 'event_cd":24.*?coordinates":\s*\[\s*[+-]?\d+\.\d+\s*,\s*([+-]?\d+\.\d+)')) AS drop_lat,
            /* JSONExtractFloat devuelve Float64 directo. nullIf(.,0) trata coords
               faltantes (0.0 default) como NULL para el check multiIf más abajo. */
            nullIf(JSONExtractFloat(b.end_geojson, 'coordinates', 1), 0) AS end_lon,
            nullIf(JSONExtractFloat(b.end_geojson, 'coordinates', 2), 0) AS end_lat,
            JSONExtractString(b.final_cost, 'currency_iso') AS currency_iso
        FROM picapmongoprod.bookings AS b FINAL
        PREWHERE b._id IN (SELECT booking_id FROM q_booking_ids)
        WHERE b.status_cd = 4
    ),
    q_user_ids AS (
        SELECT DISTINCT id FROM (
            SELECT driver_id    AS id FROM q_bookings WHERE notEmpty(toString(driver_id))
            UNION ALL
            SELECT passenger_id AS id FROM q_bookings WHERE notEmpty(toString(passenger_id))
        )
    ),
    q_passengers AS (
        SELECT p._id, p.name
        FROM picapmongoprod.passengers AS p FINAL
        PREWHERE p._id IN (SELECT id FROM q_user_ids)
    ),
    q_session_ids AS (
        SELECT DISTINCT id FROM (
            SELECT passenger_session_id AS id FROM q_bookings WHERE notEmpty(toString(passenger_session_id))
            UNION ALL
            SELECT driver_session_id    AS id FROM q_bookings WHERE notEmpty(toString(driver_session_id))
        )
    ),
    q_sessions AS (
        SELECT s._id, s.imei
        FROM picapmongoprod.sessions AS s FINAL
        PREWHERE s._id IN (SELECT id FROM q_session_ids)
    ),
    q_events AS (
        SELECT
            booking_id,
            max(tms_accepted)        AS tms_accepted,
            max(tms_arrived)         AS tms_arrived,
            max(tms_dropped_off)     AS tms_dropped_off,
            max(tms_created_parent)  AS tms_created_parent
        FROM picapmongoprod.dm_processed_events FINAL
        PREWHERE booking_id IN (SELECT _id FROM q_bookings)
        GROUP BY booking_id
    ),
    imei_counts AS (
        SELECT sp.imei AS imei_user, uniqExact(b.passenger_id) AS user_count
        FROM q_bookings b
        LEFT JOIN q_sessions sp ON sp._id = b.passenger_session_id
        GROUP BY sp.imei
    ),
    q_revision_imei AS (
        SELECT
            b._id AS id_booking,
            multiIf(
                sd.imei = sp.imei,     'Mismo IMEI entre usuarios',
                ic.user_count >= 2,    'IMEI con dos o más cuentas',
                'OK'
            ) AS revision_imei
        FROM q_bookings b
        LEFT JOIN q_sessions sd ON sd._id = b.driver_session_id
        LEFT JOIN q_sessions sp ON sp._id = b.passenger_session_id
        LEFT JOIN imei_counts ic ON sp.imei = ic.imei_user
    )

    SELECT
        cd.booking_id                                  AS id_booking,
        be.tms_accepted                                AS aceptado,
        be.tms_arrived                                 AS conductor_llego,
        be.tms_dropped_off                             AS finalizado,
        be.tms_created_parent                          AS fecha,
        ifNull(d.name, '')                             AS driver_name,
        ifNull(p.name, '')                             AS passenger_name,
        sn.driver_id                                   AS driver_id,
        sn.passenger_id                                AS passenger_id,
        JSONExtractString(comp.name, 'en')             AS company_name,
        JSONExtractString(coun.name, 'en')             AS country_name,
        JSONExtractString(cit.name, 'en')              AS city_name,
        ifNull(sed.imei, '')                           AS imei_driver,
        ifNull(sep.imei, '')                           AS imei_passenger,
        caseWithExpression(
            sn.status_cd,
            102, 'Cancelado Por Pasajero',
            4,   'Finalizado Por Conductor',
            1,   'Conductor En Ruta',
            3,   'Pasajero A Bordo',
            101, 'Expirado',
            100, 'Cancelado Por Conductor',
            0,   'Esperando Pasajero',
            2,   'Cancelado Por Pasajero',
            ''
        )                                              AS status_carrera,
        cd.campaign_id                                 AS id_campana,
        cd.campaign_name                               AS nombre_campana,
        cd.dat_created                                 AS fecha_bono,
        cd.valor_bono                                  AS valor_campana,
        ifNull(cd.tyc, '')                             AS tyc,
        ifNull(ri.revision_imei, 'OK')                 AS revision_imei,
        cd.transaction_id                              AS id_tx,
        cd.pagos_asociados                             AS pagos_asociados,
        sn.final_cost                                  AS valor,
        sn.is_campaign_fraud_suspect                   AS fraud_suspect,
        if(
            sn.reasons_to_verify IS NOT NULL
            AND length(JSONExtractArrayRaw(assumeNotNull(sn.reasons_to_verify))) > 0,
            arrayElement(JSONExtractArrayRaw(assumeNotNull(sn.reasons_to_verify)), 1),
            ''
        )                                              AS reason_text,
        multiIf(
            sn.drop_lon IS NULL OR sn.drop_lat IS NULL OR sn.end_lon IS NULL OR sn.end_lat IS NULL,
            'SIN_COORDENADAS',
            geoDistance(
                assumeNotNull(sn.drop_lon), assumeNotNull(sn.drop_lat),
                assumeNotNull(sn.end_lon),  assumeNotNull(sn.end_lat)
            ) <= if(sn.currency_iso = 'COP', 450, 280),
            'LLEGO_AL_DESTINO',
            'NO_LLEGO_AL_DESTINO'
        )                                              AS regla_distancia,
        ifNull(st.svc_name, '')                        AS service_type,
        sn.currency_iso                                AS currency_iso
    FROM campaign_data cd
    LEFT JOIN q_bookings sn   ON sn._id  = cd.booking_id
    LEFT JOIN q_events    be  ON be.booking_id = sn._id
    LEFT JOIN q_passengers d  ON d._id   = sn.driver_id
    LEFT JOIN q_passengers p  ON p._id   = sn.passenger_id
    LEFT JOIN (SELECT _id, name FROM picapmongoprod.companies FINAL) comp ON comp._id = sn.company_id
    LEFT JOIN (SELECT _id, name FROM picapmongoprod.countries FINAL) coun ON coun._id = sn.country_id
    LEFT JOIN (SELECT _id, name FROM picapmongoprod.cities    FINAL) cit  ON cit._id  = sn.city_id
    LEFT JOIN q_sessions sed  ON sed._id = sn.driver_session_id
    LEFT JOIN q_sessions sep  ON sep._id = sn.passenger_session_id
    LEFT JOIN (SELECT _id, JSONExtractString(name, 'en') AS svc_name FROM picapmongoprod.service_types FINAL) st
           ON st._id = sn.requested_service_type_id
    LEFT JOIN q_revision_imei ri ON ri.id_booking = sn._id
    WHERE sn._id IS NOT NULL
    ORDER BY be.tms_created_parent DESC
    /* v3.3.74: SETTINGS minimos. join_use_nulls=1 (preserva NULL en LEFT JOINs);
       grace_hash spill a disco para joins grandes sin OOM. */
    SETTINGS
        join_use_nulls    = 1,
        join_algorithm    = 'grace_hash',
        max_bytes_in_join = 5000000000
  SQL

  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ Q_CV_SERVICIOS_PILOTO  v3.3.114                                          ║
  # ║ Endpoint: GET /api/campaign_validator/servicios_piloto                   ║
  # ║ Consulta de servicios finalizados (status_cd=4) de un piloto en un rango ║
  # ║ con regla_trump (de reasons_to_verify) y regla_monitoreo (geoDistance).  ║
  # ║ Filtro opcional por driver_id vía %{filtro_driver}.                       ║
  # ║ v3.3.114: + nombre_contraparte (pasajero o cliente corporativo),         ║
  # ║   tipo_contraparte e imei (dispositivo del pasajero). Dimensiones         ║
  # ║   (passengers/sessions/companies) PREFILTRADAS a los IDs del set + FINAL. ║
  # ║ v3.3.141: el LIMIT sale por %{limite} — la pantalla pide un piloto (5000  ║
  # ║   alcanza de sobra) y el export de Pilotos Ganadores pide TODOS los       ║
  # ║   ganadores del rango en una sola pasada, donde 5000 truncaría. Es un     ║
  # ║   placeholder y NO tiene default: si no se pasa, queda 'LIMIT %{limite}'  ║
  # ║   literal y CH lo rechaza (falla ruidoso, no silencioso).                 ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_CV_SERVICIOS_PILOTO = <<~'SQL'
    WITH
    /* v3.3.114: 1) acotamos bookings finalizados del rango (+ opcional 1 piloto)
       ANTES de tocar tablas grandes. Guardamos también passenger_id/company_id/
       passenger_session_id para enriquecer después con pasajero/cliente/IMEI. */
    base AS (
        SELECT
            b._id                                                                AS id_booking,
            b.created_at                                                         AS fecha,
            b.driver_id                                                          AS id_driver,
            ifNull(toString(b.passenger_id), '')                                 AS id_passenger,
            ifNull(toString(b.company_id), '')                                   AS id_company,
            ifNull(toString(b.passenger_session_id), '')                         AS id_sess_pax,
            ifNull(toString(b.requested_service_type_id), '')                    AS id_service_type,
            b.status_cd                                                          AS cd_servicio,
            if(
                b.reasons_to_verify IS NULL
                OR length(JSONExtractArrayRaw(assumeNotNull(b.reasons_to_verify))) = 0,
                'Sin Novedad',
                arrayStringConcat(
                    arrayMap(x -> trim(BOTH '"' FROM x), JSONExtractArrayRaw(assumeNotNull(b.reasons_to_verify))),
                    ', '
                )
            )                                                                    AS regla_trump,
            toFloat64OrNull(extract(ifNull(b.events, ''), 'event_cd":24.*?"coordinates":\[\s*([+-]?\d+\.\d+)'))  AS drop_lon,
            toFloat64OrNull(extract(ifNull(b.events, ''), 'event_cd":24.*?"coordinates":\[[^,]+,\s*([+-]?\d+\.\d+)')) AS drop_lat,
            nullIf(JSONExtractFloat(b.end_geojson, 'coordinates', 1), 0)         AS end_lon,
            nullIf(JSONExtractFloat(b.end_geojson, 'coordinates', 2), 0)         AS end_lat,
            JSONExtractString(b.final_cost, 'currency_iso')                      AS currency_iso,
            ROW_NUMBER() OVER (PARTITION BY b._id ORDER BY b.created_at DESC)    AS rn
        FROM picapmongoprod.bookings AS b
        WHERE b.status_cd = 4
          AND toTimeZone(b.created_at, 'America/Bogota')
              BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
              AND     toDateTime('%{fecha_hasta}', 'America/Bogota')
          %{filtro_driver}
    ),
    /* v3.3.93: dedup primero (rn=1), DESPUÉS contar servicios únicos por driver.
       Antes count() OVER (PARTITION BY driver_id) se calculaba sobre filas raw
       (incluyendo duplicados de _sdc_batched_at) → daba 116 cuando los servicios
       reales eran 29. */
    dedup AS (
        SELECT * FROM base WHERE rn = 1
    ),
    /* 2) Dimensiones PREFILTRADAS a los IDs del set (mismo patrón que el Detallado):
       nunca escaneamos passengers/sessions/companies completas → sin OOM/timeout.
       FINAL colapsa los duplicados CDC (_sdc_batched_at) de cada tabla. */
    usr AS (
        SELECT p._id AS uid, p.name AS name
        FROM picapmongoprod.passengers AS p FINAL
        WHERE p._id IN (
            SELECT id_driver FROM dedup
            UNION ALL
            SELECT id_passenger FROM dedup WHERE id_passenger NOT IN ('', 'null')
        )
    ),
    sess AS (
        SELECT s._id AS sid, s.imei AS imei
        FROM picapmongoprod.sessions AS s FINAL
        WHERE s._id IN (SELECT id_sess_pax FROM dedup WHERE id_sess_pax NOT IN ('', 'null'))
    ),
    comp AS (
        SELECT c._id AS cid,
               coalesce(nullIf(JSONExtractString(c.name, 'es'), ''),
                        nullIf(JSONExtractString(c.name, 'en'), '')) AS nombre_cliente
        FROM picapmongoprod.companies AS c FINAL
        WHERE c._id IN (SELECT id_company FROM dedup WHERE id_company NOT IN ('', 'null', '0'))
    ),
    /* v3.3.140: modalidad del servicio — "qué servicios hizo el piloto" no se
       responde con el id del booking. Prefiltrada a los tipos del set, como el
       resto de las dimensiones. */
    svc AS (
        SELECT s._id AS sid,
               coalesce(nullIf(JSONExtractString(s.name, 'es'), ''),
                        nullIf(JSONExtractString(s.name, 'en'), ''),
                        '') AS nombre_servicio
        FROM picapmongoprod.service_types AS s FINAL
        WHERE s._id IN (SELECT id_service_type FROM dedup WHERE id_service_type NOT IN ('', 'null'))
    )
    SELECT
        d.id_booking                                                            AS id_booking,
        /* v3.3.93: formato fecha con UN solo % (QueriesService.format usa gsub,
           no String#%, así que '%%' quedaba literal y CH mostraba '%Y-%m-%d...'). */
        formatDateTime(toTimeZone(d.fecha, 'America/Bogota'), '%Y-%m-%d %H:%i:%s') AS fecha,
        d.id_driver                                                             AS id_driver,
        ifNull(pdrv.name, '')                                                   AS nombre_piloto,
        /* v3.3.114: corporativo (tiene cliente/company_id) → nombre del CLIENTE;
           si no → nombre del PASAJERO. tipo_contraparte lo etiqueta en el front. */
        if(ifNull(cli.nombre_cliente, '') != '' OR d.id_company NOT IN ('', 'null', '0'),
           'Cliente', 'Pasajero')                                               AS tipo_contraparte,
        multiIf(
            ifNull(cli.nombre_cliente, '') != '', cli.nombre_cliente,
            ifNull(ppax.name, '')          != '', ppax.name,
            '—'
        )                                                                       AS nombre_contraparte,
        ifNull(sess.imei, '')                                                   AS imei,
        d.id_passenger                                                          AS id_pasajero,
        ifNull(svc.nombre_servicio, '')                                         AS tipo_servicio,
        d.cd_servicio                                                           AS cd_servicio,
        d.regla_trump                                                           AS regla_trump,
        count() OVER (PARTITION BY d.id_driver)                                 AS numero_de_servicios,
        /* v3.3.140: ¿el piloto repitió pasajero en el MISMO día? Se cuenta por
           las dos vías que pidió Monitoreo, porque ninguna alcanza sola: el
           id del pasajero (cuentas distintas pueden compartir dispositivo) y el
           IMEI (un mismo pasajero puede cambiar de teléfono). Los servicios
           corporativos no tienen pasajero y los IMEI vacíos no son "el mismo
           dispositivo", así que esos casos se neutralizan con 1. */
        if(d.id_passenger NOT IN ('', 'null'),
           count() OVER (PARTITION BY d.id_driver,
                                      toDate(toTimeZone(d.fecha, 'America/Bogota')),
                                      d.id_passenger),
           1)                                                                   AS servicios_mismo_pasajero_dia,
        if(ifNull(sess.imei, '') != '',
           count() OVER (PARTITION BY d.id_driver,
                                      toDate(toTimeZone(d.fecha, 'America/Bogota')),
                                      ifNull(sess.imei, '')),
           1)                                                                   AS servicios_mismo_imei_dia,
        multiIf(
            d.drop_lon IS NULL OR d.drop_lat IS NULL OR d.end_lon IS NULL OR d.end_lat IS NULL,
            'SIN_COORDENADAS',
            geoDistance(
                assumeNotNull(d.drop_lon), assumeNotNull(d.drop_lat),
                assumeNotNull(d.end_lon),  assumeNotNull(d.end_lat)
            ) <= if(d.currency_iso = 'COP', 450, 280),
            'LLEGO_AL_DESTINO',
            'NO_LLEGO_AL_DESTINO'
        )                                                                       AS regla_monitoreo
    FROM dedup d
    LEFT JOIN usr  pdrv ON pdrv.uid = d.id_driver
    LEFT JOIN usr  ppax ON ppax.uid = d.id_passenger
    LEFT JOIN comp cli  ON cli.cid  = d.id_company
    LEFT JOIN sess      ON sess.sid = d.id_sess_pax
    LEFT JOIN svc       ON svc.sid  = d.id_service_type
    ORDER BY fecha DESC
    LIMIT %{limite}
  SQL

  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ Q_CAMPANAS_ACTIVAS  v1.1                                                  ║
  # ║ Módulo "Campañas Activas". Endpoint: GET /api/campanas_activas/cargar     ║
  # ║ Devuelve TODAS las campañas (dedup por _id) con sus fechas crudas para    ║
  # ║ que el frontend clasifique Activa/Vencida vs una fecha de referencia.     ║
  # ║ NOTAS DE SCHEMA (validadas en vivo contra picapmongoprod, jun-2026):      ║
  # ║   • campaigns tiene CDC duplicado por _id → argMax(col,_sdc_batched_at).  ║
  # ║   • Activa/Vencida se decide con end_date_time (DateTime, ~99.7% poblado);║
  # ║     end_date (otra col) está casi vacío → NO usar. ini_date_time = String.║
  # ║   • v1.1: PAÍS y MONEDA se derivan de country_id → countries (AUTORITATIVO)║
  # ║     porque la col campaigns.currency está MAL (a veces null o moneda de    ║
  # ║     otro país). countries da name(es) + currency_iso 1:1 por país. Si no   ║
  # ║     hay country_id (campañas viejas) → pais='' (Sin país), moneda=''.      ║
  # ║     La col campaigns.country está corrupta → NO usar.                      ║
  # ║   • Valor = cents_prize (premio del bono).                                ║
  # ║   • city_ids = array JSON de ObjectIds → nombres vía cities (name JSON     ║
  # ║     {"es":...}); se limpia espacios y se deduplican (arrayDistinct). Las   ║
  # ║     variantes de escritura se consolidan además en el frontend. Vacío →    ║
  # ║     'Nacional'.                                                            ║
  # ║ Sin placeholders %{}: se ejecuta tal cual con ch.query.                   ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_CAMPANAS_ACTIVAS = <<~'SQL'
    WITH
    /* 1. Campañas deduplicadas por _id (CDC) */
    camp AS (
        SELECT _id,
            argMax(name,            _sdc_batched_at) AS nombre,
            argMax(created_at,      _sdc_batched_at) AS creado,
            argMax(ini_date_time,   _sdc_batched_at) AS ini,        -- String ISO
            argMax(end_date_time,   _sdc_batched_at) AS fin,        -- DateTime
            argMax(cents_prize,     _sdc_batched_at) AS valor,
            argMax(campaign_status, _sdc_batched_at) AS status_raw,
            argMax(country_id,      _sdc_batched_at) AS country_id,
            argMax(city_ids,        _sdc_batched_at) AS city_ids
        FROM picapmongoprod.campaigns
        GROUP BY _id
    ),
    /* 2. País + moneda AUTORITATIVOS desde countries (1:1 por país) */
    ctry AS (
        SELECT _id AS coid,
            argMax(JSONExtractString(assumeNotNull(name), 'es'),               _sdc_batched_at) AS pais,
            argMax(JSONExtractString(assumeNotNull(currency), 'currency_iso'), _sdc_batched_at) AS cur_iso
        FROM picapmongoprod.countries
        GROUP BY _id
    ),
    /* 3. Diccionario id→nombre limpio de ciudad (cities.name es JSON {"es":...}) */
    cit AS (
        SELECT _id AS cid,
            argMax(
                trimBoth(replaceRegexpAll(
                    coalesce(nullIf(JSONExtractString(assumeNotNull(name), 'es'), ''),
                             assumeNotNull(name)),
                    '\s+', ' ')),
                _sdc_batched_at
            ) AS cname
        FROM picapmongoprod.cities
        GROUP BY _id
    ),
    /* 4. Expandir el array de city_ids (Nullable → assumeNotNull) a filas */
    cc AS (
        SELECT _id AS camp_id,
               arrayJoin(JSONExtract(assumeNotNull(city_ids), 'Array(String)')) AS cid
        FROM camp
        WHERE city_ids != '[]' AND notEmpty(city_ids)
    ),
    /* 5. Nombres de ciudad únicos concatenados por campaña */
    ccn AS (
        SELECT cc.camp_id,
               arrayStringConcat(arrayDistinct(arrayFilter(x -> notEmpty(x), groupArray(cit.cname))), ', ') AS ciudades
        FROM cc
        LEFT JOIN cit ON cit.cid = cc.cid
        GROUP BY cc.camp_id
    )
    SELECT
        c._id                                       AS id_camp,
        c.nombre                                     AS nombre,
        toString(c.creado)                           AS creado,
        c.ini                                        AS ini,
        toString(c.fin)                              AS fin,
        ifNull(ct.pais,    '')                       AS pais,      -- v1.1: autoritativo (countries)
        ifNull(ct.cur_iso, '')                       AS moneda,    -- v1.1: moneda real del país
        toFloat64OrNull(toString(c.valor))           AS valor,
        c.status_raw                                 AS status_raw,
        if(empty(ccn.ciudades) OR ccn.ciudades IS NULL, 'Nacional', ccn.ciudades) AS ciudades
    FROM camp c
    LEFT JOIN ctry ct ON ct.coid    = c.country_id
    LEFT JOIN ccn      ON ccn.camp_id = c._id
    ORDER BY c.creado DESC
    SETTINGS join_use_nulls = 1
  SQL

  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ Q_CAMPANAS_GANADORES  v2.0                                                ║
  # ║ Submódulo "Pilotos Ganadores" de Campañas Activas.                        ║
  # ║ Endpoint: GET /api/campanas_activas/ganadores?desde=&hasta=               ║
  # ║ Agrega los PAGOS de campaña (WalletAccountTransactionPromoCampaign) en el  ║
  # ║ rango por (campaña × piloto), y les DESCUENTA sus reversiones.            ║
  # ║ El frontend agrupa por campaña (# pilotos ganadores) y permite drill-down ║
  # ║ a los pilotos. Mismo patrón probado que Q_CAMPAIGN_VALIDATOR (dedup de tx,║
  # ║ wallet_accounts→passengers→campaigns). Placeholders %{fecha_desde/hasta}. ║
  # ║                                                                          ║
  # ║ v2.0 — REVERSIONES. La reversión de un pago de campaña es una tx del      ║
  # ║ MISMO `_type` con `cents` NEGATIVO y SIN `campaign_id`, así que no se     ║
  # ║ puede agrupar por campaña por sí sola: hay que colgarla del pago original.║
  # ║ Se enlaza por DOS vías, y basta con que responda una:                     ║
  # ║   · reversión.reverted_from_id = pago._id   (de la reversión al pago)     ║
  # ║   · pago.reverted_to_id        = reversión._id (del pago a la reversión)  ║
  # ║ Criterio de rango (decisión de producto): se toman los PAGOS del rango y  ║
  # ║ se les resta su reversión ocurra cuando ocurra (de fecha_desde a hoy),    ║
  # ║ porque el reverso suele caer días después. Así "diferencia" es lo que     ║
  # ║ REALMENTE quedó pagado de esos pagos y nunca sale negativa.               ║
  # ║ Si un pago viene marcado como revertido (reverted_to_id) pero no se       ║
  # ║ encuentra la fila de la reversión, se descuenta por el valor completo del ║
  # ║ pago (`rev_sin_fila` lo reporta) — no se le pagó al piloto igual.         ║
  # ║ ⚠️ Nunca abs() sobre el monto: el signo es lo único que separa el pago de  ║
  # ║ su reversión. La magnitud se saca con (-1) * valor sobre los negativos.   ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_CAMPANAS_GANADORES = <<~'SQL'
    WITH
    /* 1. Pagos de campaña en el rango (dedup por _id).
          Solo pagos REALES (cents > 0): los bonos de valor 0 no son "ganadores"
          y no deben aparecer ni sumar en pilotos/campañas/KPIs. Los negativos
          son reversiones y entran por el CTE `rev`, no por acá. */
    wat_raw AS (
        SELECT
            _id,
            account_id,
            toString(campaign_id)                                       AS campaign_id,
            toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100   AS valor,
            JSONExtractString(amount, 'currency_iso')                   AS moneda,
            ifNull(toString(reverted_to_id), '')                        AS reverted_to_id,
            ROW_NUMBER() OVER (PARTITION BY _id ORDER BY ifNull(_sdc_batched_at, created_at) DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions
        WHERE lower(_type) = 'walletaccounttransactionpromocampaign'
          AND created_at BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
                             AND toDateTime('%{fecha_hasta}', 'America/Bogota')
          AND toFloat64OrZero(JSONExtractString(amount, 'cents')) > 0
    ),
    wat AS (SELECT * FROM wat_raw WHERE rn = 1),

    /* 1b. Reversiones de ESOS pagos (cents < 0). La ventana arranca en
           fecha_desde y llega hasta hoy: una reversión nunca es anterior a su
           pago, pero sí puede ser MUY posterior al rango consultado. */
    rev_raw AS (
        SELECT
            _id                                                         AS id_reversion,
            ifNull(toString(reverted_from_id), '')                      AS id_pago_ref,
            toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100   AS valor,
            ROW_NUMBER() OVER (PARTITION BY _id ORDER BY ifNull(_sdc_batched_at, created_at) DESC) AS rn
        FROM picapmongoprod.wallet_account_transactions
        WHERE lower(_type) = 'walletaccounttransactionpromocampaign'
          AND toFloat64OrZero(JSONExtractString(amount, 'cents')) < 0
          AND created_at >= toDateTime('%{fecha_desde}', 'America/Bogota')
          AND (    ifNull(toString(reverted_from_id), '') IN (SELECT _id FROM wat)
                OR _id IN (SELECT reverted_to_id FROM wat WHERE notEmpty(reverted_to_id)) )
    ),
    rev AS (SELECT * FROM rev_raw WHERE rn = 1),

    /* 1c. Reversión → pago por las dos vías. Se unen con UNION ALL y se
           deduplica con DISTINCT: si el par sale por ambas, cuenta una vez.
           (Un OR dentro del ON del JOIN no es confiable en ClickHouse.) */
    rev_map AS (
        SELECT DISTINCT id_pago, id_reversion, valor FROM (
            SELECT r.id_pago_ref AS id_pago, r.id_reversion AS id_reversion, r.valor AS valor
            FROM rev r
            WHERE notEmpty(r.id_pago_ref) AND r.id_pago_ref IN (SELECT _id FROM wat)
            UNION ALL
            SELECT w._id AS id_pago, r.id_reversion AS id_reversion, r.valor AS valor
            FROM wat w
            INNER JOIN rev r ON r.id_reversion = w.reverted_to_id
            WHERE notEmpty(w.reverted_to_id)
        )
    ),
    rev_por_pago AS (
        SELECT id_pago,
               count()                AS n_rev,
               sum((-1) * valor)      AS valor_rev   -- valor < 0 → magnitud positiva, SIN abs()
        FROM rev_map
        GROUP BY id_pago
    ),

    /* 1d. Cada pago con su estado de reversión ya resuelto. */
    pagos AS (
        SELECT
            w._id                                     AS id_pago,
            w.account_id                              AS account_id,
            w.campaign_id                             AS campaign_id,
            w.moneda                                  AS moneda,
            w.valor                                   AS valor,
            if(ifNull(rp.n_rev, 0) > 0 OR notEmpty(w.reverted_to_id), 1, 0) AS reversado,
            -- marcado como revertido pero sin fila de reversión → se descuenta
            -- el pago completo, que es lo que el piloto no terminó recibiendo.
            if(ifNull(rp.n_rev, 0) > 0,
               ifNull(rp.valor_rev, 0),
               if(notEmpty(w.reverted_to_id), w.valor, 0))                 AS valor_rev,
            if(ifNull(rp.n_rev, 0) = 0 AND notEmpty(w.reverted_to_id), 1, 0) AS rev_sin_fila
        FROM wat w
        LEFT JOIN rev_por_pago rp ON rp.id_pago = w._id
    ),

    /* 2. Wallet account → passenger_id del piloto */
    wa AS (
        SELECT _id, argMax(passenger_id, ifNull(_sdc_batched_at, created_at)) AS passenger_id
        FROM picapmongoprod.wallet_accounts
        WHERE _id IN (SELECT DISTINCT account_id FROM wat WHERE notEmpty(account_id))
        GROUP BY _id
    ),

    /* 3. Nombre y país del piloto */
    drv AS (
        SELECT _id,
            argMax(trim(CONCAT(name, if(notEmpty(ifNull(last_name, '')), CONCAT(' ', last_name), ''))), _sdc_batched_at) AS nombre,
            argMax(g_country, _sdc_batched_at) AS pais
        FROM picapmongoprod.passengers
        WHERE _id IN (SELECT DISTINCT passenger_id FROM wa WHERE notEmpty(passenger_id))
        GROUP BY _id
    ),

    /* 4. Nombre de la campaña */
    camp AS (
        SELECT _id,
            argMax(coalesce(nullIf(JSONExtractString(name, 'es'), ''), name), updated_at) AS nombre_camp
        FROM picapmongoprod.campaigns
        WHERE notEmpty(_id) AND _id IN (SELECT DISTINCT campaign_id FROM wat WHERE notEmpty(campaign_id))
        GROUP BY _id
    )

    SELECT
        p.campaign_id                  AS id_camp,
        ifNull(camp.nombre_camp, '')   AS nombre_camp,
        wa.passenger_id                AS driver_id,
        ifNull(drv.nombre, '')         AS nombre,
        ifNull(drv.pais,   '')         AS pais,
        p.moneda                       AS moneda,
        count()                        AS pagos,             -- cantidad de pagos realizados
        round(sum(p.valor), 2)         AS valor_pagado,      -- valor pagado (bruto)
        countIf(p.reversado = 1)       AS pagos_reversados,  -- cantidad de pagos reversados
        round(sum(p.valor_rev), 2)     AS valor_reversado,   -- valor reversado
        count() - countIf(p.reversado = 1)          AS pagos_netos,  -- diferencia de cantidades
        round(sum(p.valor) - sum(p.valor_rev), 2)   AS valor_neto,   -- REAL pagado al piloto
        countIf(p.rev_sin_fila = 1)    AS rev_sin_fila       -- diagnóstico: revertidos sin fila
    FROM pagos p
    LEFT JOIN wa   ON wa._id   = p.account_id
    LEFT JOIN drv  ON drv._id  = wa.passenger_id
    LEFT JOIN camp ON camp._id = p.campaign_id
    GROUP BY id_camp, nombre_camp, driver_id, nombre, pais, moneda
    ORDER BY id_camp, valor_neto DESC
    SETTINGS join_use_nulls = 1
  SQL

  # Pilotos Ganadores › Novedades: total de pagos de campaña por MES y moneda,
  # para la tendencia "pagado bien vs no debió pagarse". Mismo universo que
  # Q_CAMPANAS_GANADORES (WalletAccountTransactionPromoCampaign, dedup por _id):
  #   pagado    = pagos (cents > 0) hechos en el mes
  #   reversado = reversiones (cents < 0) hechas en el mes, en magnitud
  #   neto      = pagado - reversado → lo que quedó pagado
  # Por signo, nunca abs(): el signo es lo único que separa el pago de su
  # reversión. Los alias no repiten nombres de columna (created_at, amount)
  # porque en ClickHouse un alias igual a la columna dentro de un agregado
  # tumba la query con ILLEGAL_AGGREGATION.
  Q_CAMPANAS_PAGADO_MENSUAL = <<~'SQL'
    SELECT
        formatDateTime(toStartOfMonth(toTimeZone(ts, 'America/Bogota')), '%Y-%m') AS mes,
        mon                                             AS moneda,
        countIf(v > 0)                                  AS pagos,
        round(sumIf(v, v > 0), 2)                       AS pagado,
        round((-1) * sumIf(v, v < 0), 2)                AS reversado,
        round(sum(v), 2)                                AS neto
    FROM (
        SELECT
            _id,
            argMax(created_at, ifNull(_sdc_batched_at, created_at))                                   AS ts,
            argMax(JSONExtractString(amount, 'currency_iso'), ifNull(_sdc_batched_at, created_at))     AS mon,
            argMax(toFloat64OrZero(JSONExtractString(amount, 'cents')) / 100, ifNull(_sdc_batched_at, created_at)) AS v
        FROM picapmongoprod.wallet_account_transactions
        WHERE lower(_type) = 'walletaccounttransactionpromocampaign'
          AND created_at BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
                             AND toDateTime('%{fecha_hasta}', 'America/Bogota')
        GROUP BY _id
    )
    WHERE v != 0
    GROUP BY mes, moneda
    ORDER BY mes, moneda
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.148 — Fechas y horas de CADA pago de campaña, por (campaña × piloto).
  #
  # Q_CAMPANAS_GANADORES agrupa por (campaña × piloto) y en el camino pierde el
  # `created_at`: la pantalla y el export saben CUÁNTOS pagos hubo y por cuánto,
  # pero no cuándo. Con una campaña escalonada —que le paga al mismo piloto
  # varias veces, día tras día— esa es justo la pregunta que queda sin respuesta.
  # Pedido por Monitoreo el 27/08/2026 para las hojas "Top 10 pilotos" y
  # "Detalle pilotos" del export.
  #
  # Va como query aparte y NO como columnas de Q_CAMPANAS_GANADORES a propósito:
  # esa la corre la PANTALLA en cada consulta y su resultado viaja al navegador,
  # donde no se usan las fechas. Sumarle ~1 KB por fila engordaría el request de
  # todos los usuarios para que lo aproveche sólo quien exporta. Acá la corre el
  # export, una sola vez, del lado del servidor.
  #
  # Mismo universo que Q_CAMPANAS_GANADORES: dedup por `_id`, sólo pagos REALES
  # (cents > 0; los negativos son reversiones y los de 0 no son ganadores) y la
  # misma ventana. Por eso vale como invariante que la cantidad de fechas de una
  # fila sea igual a su "Cant. pagos (campaña)".
  #
  # ⚠️ Incluye los pagos que después se reversaron, igual que las columnas
  # "Cant. pagos" y "Valor pagado", que también son BRUTAS. La fila ya trae
  # aparte "Cant. reversados" y "Valor reversado" para leer lo neto.
  #
  # El orden es cronológico ASCENDENTE, y se ordena por el DateTime antes de
  # formatear: ordenar 'dd/mm/YYYY' como texto pondría el 01/09 antes que el
  # 02/08. Las fechas salen en horario de Bogotá y separadas por ' · '.
  #
  # Placeholders: %{fecha_desde} %{fecha_hasta}
  # Devuelve: driver_id, id_camp, pagos, fechas.
  # ════════════════════════════════════════════════════════════════════════
  Q_CAMPANAS_GANADORES_FECHAS = <<~'SQL'
    WITH
    wat AS (
        SELECT * EXCEPT _rn FROM (
            SELECT
                _id,
                account_id,
                toString(campaign_id) AS campaign_id,
                created_at,
                ROW_NUMBER() OVER (PARTITION BY _id ORDER BY ifNull(_sdc_batched_at, created_at) DESC) AS _rn
            FROM picapmongoprod.wallet_account_transactions
            WHERE lower(_type) = 'walletaccounttransactionpromocampaign'
              AND created_at BETWEEN toDateTime('%{fecha_desde}', 'America/Bogota')
                                 AND toDateTime('%{fecha_hasta}', 'America/Bogota')
              AND toFloat64OrZero(JSONExtractString(amount, 'cents')) > 0
        ) WHERE _rn = 1
    ),
    wa AS (
        SELECT _id, argMax(passenger_id, ifNull(_sdc_batched_at, created_at)) AS passenger_id
        FROM picapmongoprod.wallet_accounts
        WHERE _id IN (SELECT DISTINCT account_id FROM wat WHERE notEmpty(account_id))
        GROUP BY _id
    )
    SELECT
        wa.passenger_id AS driver_id,
        w.campaign_id   AS id_camp,
        count()         AS pagos,
        arrayStringConcat(
            arrayMap(t -> formatDateTime(t, '%d/%m/%Y %H:%i:%S'),
                     arraySort(groupArray(toTimeZone(w.created_at, 'America/Bogota')))),
            ' · ')      AS fechas
    FROM wat w
    INNER JOIN wa ON wa._id = w.account_id
    GROUP BY driver_id, id_camp
    SETTINGS join_use_nulls = 1
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # CONDUCTA INAPROPIADA (acoso / lenguaje abusivo en chats)
  # LEE la tabla de resultados que escribe el batch (fraud_bot/ch_writer.py).
  # El portal NO clasifica; solo muestra lo ya clasificado.
  # DDL: db/clickhouse/dashboard_conducta_inapropiada.sql
  # Tokens: %{fecha_desde} %{fecha_hasta} %{filtros_adicionales}
  # ════════════════════════════════════════════════════════════════════════
  Q_CONDUCTA_INAPROPIADA = <<~'SQL'
    SELECT
        run_date,
        subject_type,
        subject_id,
        subject_name,
        classification,
        round(confidence, 3)            AS confidence,
        reason,
        qa_tag,
        qa_suggested,
        round(qa_confidence, 3)         AS qa_confidence,
        qa_reason,
        qa_evidence_messages,
        total_messages,
        requests,
        servicios,
        revenue,
        suspicious_messages,
        suspicious_booking_ids,
        pais,
        ciudad,
        model
    FROM picapmongoprod.dashboard_conducta_inapropiada FINAL
    WHERE run_date BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
      %{filtros_adicionales}
    ORDER BY (classification != 'SAFE_USER') DESC, confidence DESC, run_date DESC
    LIMIT 5000
  SQL

  # Estadísticas del módulo: conteo por clasificación y por tipo de sujeto,
  # más top ciudades marcadas. Una sola query con UNION ALL (grupo/etiqueta/valor).
  Q_CONDUCTA_STATS = <<~'SQL'
    WITH base AS (
        SELECT subject_type, classification, ciudad
        FROM picapmongoprod.dashboard_conducta_inapropiada FINAL
        WHERE run_date BETWEEN '%{fecha_desde}' AND '%{fecha_hasta}'
          %{filtros_adicionales}
    )
    SELECT * FROM (
        SELECT 'por_clasificacion' AS grupo, classification AS etiqueta, '' AS detalle, count() AS valor
        FROM base GROUP BY classification ORDER BY valor DESC
    )
    UNION ALL SELECT * FROM (
        SELECT 'por_tipo', subject_type, '', count()
        FROM base GROUP BY subject_type ORDER BY 4 DESC
    )
    UNION ALL SELECT * FROM (
        SELECT 'top_ciudades', if(ciudad = '', 'Sin ciudad', ciudad), '', count()
        FROM base WHERE classification != 'SAFE_USER'
        GROUP BY ciudad ORDER BY 4 DESC LIMIT 15
    )
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # Informe Cash Out (Daviplata CO) — el libro que se envía a gerencia.
  # Ver InformeCashOutService / InformeCashOutExcelBuilder.
  # ════════════════════════════════════════════════════════════════════════

  # Retiros de la ventana, ya clasificados como los espera el informe.
  #   · Empleado = cuenta que recibió BatchDispersion en los últimos 90 días
  #     (misma definición que usa el tablero de Revisión Cash Out, para que el
  #     informe y el tablero no se contradigan sobre quién es empleado).
  #   · Piloto_Pibox / Piloto_Rent = perfil del piloto según qué servicios
  #     completó históricamente (mayoría Pibox vs mayoría Rent).
  #   · Sin historia de servicios: pasajero → 'Pasajero'; piloto → por monto
  #     (<40.000 = Rent), que es la regla que se venía usando a mano.
  # Mismo universo que el tablero (toda solicitud creada en la ventana, en COP,
  # sin importar el estado) MENOS los rechazados: el informe es de la plata que
  # salió en la jornada. Un retiro ya dispersado sigue siendo parte de la bolsa.
  Q_INFORME_CASH_OUT_RETIROS = <<~'SQL'
    WITH
      empleados AS (
        SELECT DISTINCT account_id FROM picapmongoprod.wallet_account_transactions
        WHERE _type = 'WalletAccountTransactionBatchDispersion'
          AND created_at >= now() - INTERVAL 90 DAY
      ),
      retiros AS (
        SELECT _id                                   AS id_tx,
               any(consecutive)                      AS consecutivo,
               any(account_id)                       AS account_id,
               -- ⚠️ NO llamar `created_at` a este alias. ClickHouse sustituye el
               -- alias dentro del WHERE de la misma consulta, y como el WHERE
               -- filtra por created_at terminaba con un agregado ahí:
               -- "Code: 184 … any(created_at) AS created_at is found in WHERE
               -- (ILLEGAL_AGGREGATION)". Un alias que le pisa el nombre a una
               -- columna usada en el WHERE rompe la query.
               any(created_at)                       AS fecha_creacion,
               any(abs(toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100)) AS valor,
               max(status_cd)                        AS estado_cd,
               ifNull(max(wallet_account_daviplata_cash_out_bach_id), '') AS bach_id
        FROM picapmongoprod.wallet_account_transactions
        WHERE _type = 'WalletAccountDriverBalanceTransactionDaviplataCashOut'
          AND JSONExtractString(amount, 'currency_iso') = 'COP'
          -- v3.3.125: solo débitos. Un reembolso es una transacción del mismo
          -- _type pero en crédito (cents > 0), y el abs() de arriba lo hacía
          -- entrar al informe como si fuera un retiro más. Ver Q_CASH_OUT.
          AND toFloat64OrZero(JSONExtractString(amount, 'cents')) < 0
          AND created_at BETWEEN toDateTime('%{desde}', 'America/Bogota')
                             AND toDateTime('%{hasta}', 'America/Bogota')
        GROUP BY _id
        -- El informe es de plata que SALIÓ, así que se descartan los rechazados.
        -- Pendiente (0), en curso (1) y finales (2,3) sí entran.
        -- ⚠️ v3.3.125: era max(status_cd) >= 0 y NO servía — -1 es el MENOR de los
        -- códigos, así que un documento con versiones [0,-1] daba max = 0 y el
        -- retiro rechazado se colaba igual. Con min() el rechazo se ve en
        -- cualquier versión.
        -- v3.3.164: MISMO universo que Q_CASH_OUT — tampoco entran los re-cobros
        -- manuales (estado final sin batch). El 18/09/2026 el informe de la bolsa
        -- tarde decía $10.114.609 / 153 retiros y eran $6.172.789 / 60: los otros
        -- 93 eran débitos creados por script para deshacer un reembolso, no
        -- retiros de la jornada. Detalle en el punto 3 del comentario de Q_CASH_OUT.
        HAVING min(status_cd) >= 0
           AND NOT (estado_cd IN (2, 3) AND bach_id = '')
      ),
      usr AS (
        SELECT wa._id                                        AS account_id,
               ifNull(toString(wa.company_id), '')           AS id_company,
               ifNull(toString(wa.passenger_id), '')         AS id_passenger,
               if(ifNull(toString(wa.company_id), '') != '', ifNull(c.name, ''), ifNull(p.name, '')) AS name_user,
               ifNull(c.name, '')                            AS name_company,
               ifNull(p.driver_enrollment_status_cd, 0)      AS enr,
               wa._id IN (SELECT account_id FROM empleados)  AS es_empleado
        FROM picapmongoprod.wallet_accounts wa FINAL
        LEFT JOIN picapmongoprod.passengers p FINAL ON p._id = wa.passenger_id
        LEFT JOIN (SELECT _id, name FROM picapmongoprod.companies FINAL) c ON c._id = wa.company_id
        WHERE wa._id IN (SELECT account_id FROM retiros)
      ),
      score AS (
        SELECT driver_id,
               max(greatest(
                 least(greatest(ifNull(new_final_score_pibox, 0), 0), 5),
                 least(greatest(ifNull(new_final_score_rent,  0), 0), 5)
               )) AS max_score
        FROM picapmongoprod.vw_atr_driver_scoring_with_frauds
        WHERE driver_id IN (SELECT id_passenger FROM usr)
        GROUP BY driver_id
      ),
      perfil AS (
        SELECT b.driver_id AS driver_id,
               count() AS total_services,
               countIf(JSONExtractString(st.name, 'es') IN (
                 'Mensajería', 'Mensajería en bicicleta', 'Moto favor', 'Carga', 'Carga Carry',
                 'Carga Moto-Vagón', 'Carga NHR', 'Carga NPR', 'Carga NKR', 'Carro Mensajeria',
                 'Carga Trailer', 'NHR Refrigerada'
               )) AS pibox_count,
               if(pibox_count >= (total_services - pibox_count), 'Piloto_Pibox', 'Piloto_Rent') AS perfil_piloto
        FROM picapmongoprod.bookings b
        LEFT JOIN picapmongoprod.service_types st ON b.requested_service_type_id = st._id
        WHERE b.status_cd = 4
          AND b.driver_id IN (SELECT id_passenger FROM usr)
        GROUP BY b.driver_id
      )
    SELECT
      r.id_tx                                  AS id_tx,
      u.name_user                              AS name_user,
      u.id_passenger                           AS id_passenger,
      u.name_company                           AS name_company,
      u.id_company                             AS id_company,
      toString(r.consecutivo)                  AS consecutivo,
      formatDateTime(toTimeZone(r.fecha_creacion, 'America/Bogota'), '%d/%m/%Y %H:%i:%S') AS fecha,
      round(r.valor)                           AS valor,
      if(u.enr = 3, 'piloto', 'usuario')       AS tipo_de_usuario,
      multiIf(
        u.es_empleado,                            'Empleado',
        u.id_company != '',                       'Compañía',
        notEmpty(ifNull(pf.perfil_piloto, '')),   pf.perfil_piloto,
        u.enr != 3,                               'Pasajero',
        r.valor < 40000,                          'Piloto_Rent',
                                                  'Piloto_Pibox'
      )                                        AS type_service,
      round(ifNull(sc.max_score, 0), 1)        AS max_score
    FROM retiros r
    LEFT JOIN usr    u  ON u.account_id = r.account_id
    LEFT JOIN perfil pf ON pf.driver_id = u.id_passenger
    LEFT JOIN score  sc ON sc.driver_id = u.id_passenger
    ORDER BY toUInt64OrZero(toString(r.consecutivo))
  SQL

  # Origen de dinero: de dónde entró la plata de los usuarios que retiraron.
  # %{ids} = lista de passenger_id entre comillas (la arma InformeCashOutService,
  # solo hex de 24 chars). La columna Categoria es la que consume el informe.
  Q_INFORME_CASH_OUT_ORIGEN = <<~'SQL'
    WITH
      toDateTime('%{desde}', 'America/Bogota') AS f_ini,
      toDateTime('%{hasta}', 'America/Bogota') AS f_fin,
      booked_data AS (
        SELECT _id, requested_service_type_id
        FROM picapmongoprod.bookings
        /* 7 días hacia atrás: hay tx dentro del rango cuyo booking se creó antes */
        WHERE created_at BETWEEN f_ini - INTERVAL 7 DAY AND f_fin
      )
    SELECT
      id_passenger,
      valor,
      tipo_servicios,
      multiIf(
        multiSearchAnyCaseInsensitiveUTF8(clave, ['envio', 'envío']),                   'Envío',
        multiSearchAnyCaseInsensitiveUTF8(clave, ['recarga']),                          'Recarga',
        multiSearchAnyCaseInsensitiveUTF8(clave, ['inmovilizacion', 'inmovilización']), 'Inmovilizaciones',
        multiSearchAnyCaseInsensitiveUTF8(clave, ['campaña', 'campana']),               'Pago de Campañas',
        multiSearchAnyCaseInsensitiveUTF8(clave, ['propina vip']),                      'Rent',
        multiSearchAnyCaseInsensitiveUTF8(clave, ['carga nhr', 'carga carry', 'carga moto-vagón',
                                                  'mensajer', 'delivery', 'pago contraentrega',
                                                  'bono pibox', 'incentivo', 'pibox']),  'Pibox',
        multiSearchAnyCaseInsensitiveUTF8(clave, ['espero tranqui', 'queen', 'picap moto',
                                                  'picap carro', 'rapidin', 'rapidín',
                                                  'rent', 'moto vip', 'carro']),         'Rent',
        'Otros'
      ) AS Categoria
    FROM (
      SELECT *,
        multiIf(
          tipo != '' AND servicios != '', concat(tipo, '/', servicios),
          tipo != '',                     tipo,
          servicios != '',                servicios,
          /* ambas vacías pero es pago de servicio -> Mensajería */
          lower(type) = 'walletaccounttransactionbookingdriverpayment', 'Mensajería',
          ''
        ) AS tipo_servicios,
        lowerUTF8(tipo_servicios) AS clave
      FROM (
        SELECT DISTINCT
          toString(p._id)                                               AS id_passenger,
          toFloat64OrNull(JSONExtractString(wat.amount, 'cents')) / 100 AS valor,
          toString(wat._type)                                           AS type,
          trimBoth(ifNull(JSONExtractString(st.name, 'es'), ''))        AS tipo,
          ifNull(
            multiIf(
              wat._type = 'WalletAccountTransactionBookingDriverPayment' AND JSONExtractString(st.name, 'es') IN ('mensajería', 'delivery'), 'pibox moto',
              wat._type = 'WalletAccountTransactionBookingDriverPayment' AND JSONExtractString(st.name, 'es') = 'moto', 'rent',
              wat._type = 'WalletAccountTransactionBookingDriverPayment' AND JSONExtractString(st.name, 'es') IN ('carga carry', 'carga nhr', 'carga moto-vagón'), 'pibox carry',
              wat._type = 'WalletAccountTransactionBookingDriverPayment' AND JSONExtractString(st.name, 'es') IN ('moto vip', 'carro'), 'rent',
              wat._type = 'WalletAccountTransactionDriverRecharge', 'recarga',
              lower(wat._type) = 'walletaccountcounterdeliverytransaction', 'pago contraentrega pibox',
              wat._type = 'WalletAccountSendMoneyTransaction', 'envio',
              wat._type = 'WalletAccountTransactionBookingDriverIncentive', 'Pago de Incentivo',
              wat._type = 'walletaccounttransactionbatchdispersion', 'bono pibox',
              wat._type = 'walletaccounttransactionpromocampaign', 'campaña',
              lower(wat._type) = 'walletaccounttransactionbookinghelpbonus', 'inmovilizaciones',
              wat._type = 'walletaccounttransactionbookingdriverincentive', 'propina vip',
              wat._type = 'WalletAccountTransactionPromoCampaign', 'Pago de Campaña',
              NULL
            ),
          '')                                                           AS servicios
        FROM picapmongoprod.wallet_account_transactions AS wat
        INNER JOIN picapmongoprod.wallet_accounts AS wa ON wa._id = wat.account_id
        LEFT  JOIN picapmongoprod.passengers      AS p  ON p._id  = wa.passenger_id
        LEFT  JOIN booked_data                    AS b  ON wat.booking_id = b._id
        LEFT  JOIN picapmongoprod.service_types   AS st ON b.requested_service_type_id = st._id
        WHERE wat._type NOT IN (
                'WalletAccountTransactionPocketConciliation',
                'WalletAccountTransactionPenaltyCancelPayment',
                'WalletAccountTransactionCommissionDriverPayment',
                'walletaccounttransactiondirectpayment',
                'walletaccounttransactionexpirepromobalance',
                'walletaccounttransactionpromocodemultipleuse',
                'walletaccounttransactionpenaltycancelrefund',
                'WalletAccountDriverBalanceTransactionDaviplataCashOut'
              )
          /* productos descontinuados: quedan históricos en la BD, no entran al informe */
          AND lower(wat._type) NOT IN (
                'walletaccounttransactionbookingpssgretentiondiscount',
                'walletaccounttransactioncreditinstalmentpayment',
                'walletaccounttransactiondriverstreak',
                'walletaccounttransactionchargemoney',
                'walletaccounttransactionrefacilnequipayment'
              )
          AND wat.created_at BETWEEN f_ini AND f_fin
          AND toFloat64OrNull(JSONExtractString(wat.amount, 'cents')) > 0
          AND toString(p._id) IN (%{ids})
      )
    )
    WHERE tipo_servicios != ''
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.146: Pagos de CAMPAÑA de los usuarios que retiraron, contados DESDE EL
  # ANCLA de cada cuenta (su último cash out, tope 30 días) y no dentro de la
  # ventana de la jornada.
  #
  # Es la MISMA ventana que usa la regla 'RevisarPagoCampañas' de Q_CASH_OUT
  # (v3.3.145), y por la misma razón: el lote de campañas corre por la mañana
  # —MEDIDO 24→26/08/2026: 08:27-08:29, 08:39-08:43 y 08:28-08:30— y la ventana
  # de la Bolsa Mañana va de las 12:01 del día anterior a las 08:00, así que
  # cae JUSTO ENTRE dos lotes y no ve ninguno.
  #
  # Sin esto el informe se contradecía con su propio tablero: el 27/08/2026 el
  # portal marcaba 21 retiros con "REVISAR: piloto con pago de campañas" y la
  # hoja TD del Excel no traía la columna CAMPAÑAS, porque valía 0 y
  # `columnas_seccion` descarta las columnas en cero. Medido sobre esa misma
  # ventana (2026-08-26 12:01:00 → 2026-08-27 08:00:00):
  #   · dentro de la ventana        → 0 transacciones, $0
  #   · desde el ancla              → 20 cuentas, 123 transacciones, $1.388.000
  # Las 20 cuentas son las que hicieron esos 21 retiros (una retiró dos veces).
  #
  # Sólo la pata POSITIVA: la reversión de un pago de campaña es una transacción
  # del MISMO _type con cents negativo, y restarla acá contaría como origen una
  # plata que volvió. Mismo criterio que la alerta.
  #
  # ⚠️ NO usar `SELECT DISTINCT` sobre (piloto, monto) para deduplicar: las
  # campañas escalonadas pagan varias veces el mismo monto al mismo piloto en el
  # mismo minuto. En la ventana medida eso colapsaba 123 transacciones reales en
  # 68 pares distintos — un 45% de la plata perdido. El dedup va por `wat._id`.
  #
  # %{desde} %{hasta} = ventana de la jornada ('YYYY-MM-DD HH:MM:SS', Bogotá).
  # %{ids} = passenger_id entre comillas (los arma InformeCashOutService, sólo
  #          hex de 24 chars), los mismos que Q_INFORME_CASH_OUT_ORIGEN.
  # Devuelve una fila por MOVIMIENTO: id_passenger, fecha, campana, valor.
  # ════════════════════════════════════════════════════════════════════════
  Q_INFORME_CASH_OUT_CAMPANAS = <<~'SQL'
    WITH
      toDateTime('%{desde}', 'America/Bogota') AS f_ini,
      toDateTime('%{hasta}', 'America/Bogota') AS f_fin,
      cuentas AS (
        SELECT wa._id                        AS account_id,
               toString(wa.passenger_id)     AS id_passenger
        FROM picapmongoprod.wallet_accounts wa FINAL
        WHERE toString(wa.passenger_id) IN (%{ids})
      ),
      -- Ancla por cuenta = último cash out ANTERIOR a la jornada, con tope de
      -- 30 días. Idéntica a la de Q_CASH_OUT para que el informe y la alerta no
      -- puedan mirar ventanas distintas. Sólo débitos: un reembolso es una
      -- transacción del mismo _type en crédito y tomarlo como ancla correría la
      -- ventana hacia adelante, tapando pagos legítimos.
      anclas AS (
        SELECT c.account_id AS account_id,
               greatest(pr.ancla, f_ini - INTERVAL 30 DAY) AS ancla
        FROM (SELECT DISTINCT account_id FROM cuentas) c
        LEFT JOIN (
          SELECT account_id, max(fecha) AS ancla FROM (
            SELECT account_id, created_at AS fecha,
                   ROW_NUMBER() OVER (PARTITION BY _id ORDER BY created_at DESC) AS rn
            FROM picapmongoprod.wallet_account_transactions
            WHERE _type = 'WalletAccountDriverBalanceTransactionDaviplataCashOut'
              AND JSONExtractString(amount, 'currency_iso') = 'COP'
              AND status_cd IN (0, 1, 2)
              AND toFloat64OrZero(JSONExtractString(amount, 'cents')) < 0
              AND created_at >= f_ini - INTERVAL 30 DAY
              AND created_at <  f_ini
          ) WHERE rn = 1 GROUP BY account_id
        ) pr ON pr.account_id = c.account_id
      ),
      pagos AS (
        SELECT i.account_id  AS account_id,
               i.valor       AS valor,
               i.created_at  AS created_at,
               i.campaign_id AS campaign_id
        FROM (
          SELECT account_id, created_at, campaign_id,
                 toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100 AS valor,
                 ROW_NUMBER() OVER (PARTITION BY _id ORDER BY created_at DESC) AS rn
          FROM picapmongoprod.wallet_account_transactions
          WHERE account_id IN (SELECT account_id FROM cuentas)
            AND _type = 'WalletAccountTransactionPromoCampaign'
            AND JSONExtractString(amount, 'currency_iso') = 'COP'
            AND status_cd IN (0, 1, 2)
            AND created_at >= f_ini - INTERVAL 30 DAY
            AND created_at <= f_fin
        ) i
        INNER JOIN anclas a ON a.account_id = i.account_id
        WHERE i.rn = 1 AND i.created_at > a.ancla AND i.valor > 0
      )
    -- Una fila por MOVIMIENTO (no agregada por piloto): la hoja "Origen del
    -- Dinero" arma con esto sus desgloses por campaña, por día y por piloto, y
    -- la columna CAMPAÑAS de la hoja TD es la suma de `valor`.
    --
    -- ⚠️ El join con campaigns va contra una subconsulta con FINAL y NO contra
    -- la tabla con FINAL colgado del JOIN: acá el dedup por `wat._id` ya ocurrió
    -- arriba, así que una versión vieja del documento de la campaña metería una
    -- fila de más y esa fila inflaría el total. Con `(SELECT _id, name FROM
    -- campaigns FINAL)` el lado derecho es 1:1 por construcción. Es el mismo
    -- patrón con el que Q_CASH_OUT engancha `companies`.
    SELECT c.id_passenger                                                                AS id_passenger,
           formatDateTime(toTimeZone(p.created_at, 'America/Bogota'), '%d/%m/%Y %H:%i:%S') AS fecha,
           ifNull(coalesce(nullIf(JSONExtractString(cmp.name, 'es'), ''), cmp.name), '')  AS campana,
           round(p.valor)                                                                AS valor
    FROM pagos p
    INNER JOIN cuentas c ON c.account_id = p.account_id
    LEFT  JOIN (SELECT _id, name FROM picapmongoprod.campaigns FINAL) cmp ON cmp._id = p.campaign_id
    ORDER BY p.created_at DESC
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # CONSULTA DE DATOS (admin / monitoreo)
  # Ficha 360° de una cuenta a partir de cualquiera de sus identificadores:
  # id de usuario, documento, placa, celular, correo o IMEI.
  #
  # Es la query que el equipo venía corriendo a mano contra ClickHouse; lo único
  # que cambia entre búsquedas es el WHERE, así que la condición entra por token.
  # El ROW_NUMBER + `WHERE rn = 1` deduplica las N filas que devuelve el join con
  # `sessions` (una por sesión del usuario), igual que la query original.
  #
  # concat() va sobre toString(): ip_lat/ip_lon llegan replicados desde Mongo y
  # según la cuenta pueden venir como String o como número.
  # Tokens: %{condicion} %{limite}
  # ════════════════════════════════════════════════════════════════════════
  Q_CONSULTA_DATOS = <<~'SQL'
    SELECT *
    FROM (
        SELECT
            p.created_at                        AS creacion_cuenta,
            toString(p._id)                     AS id_user,
            p.name                              AS name_user,
            pwd.birth_date                      AS birth_date,
            pwd.cod_identification              AS cod_identification,
            pwd.txt_email                       AS txt_email,
            pwd.txt_phone                       AS txt_phone,
            p.driver_enrollment_status_cd       AS status_enrollment,
            -- v3.3.155: vinculación del piloto. Llegan con tipos distintos
            -- según la réplica (UInt8 y String 'true'/'false'); el controller
            -- los normaliza con bool_ch, igual que las banderas de bloqueo.
            p.is_associated_driver              AS is_associated_driver,
            p.is_dedicated_driver               AS is_dedicated_driver,
            -- v3.3.160: comentarios de bloqueo a nivel de cuenta. Son el
            -- fallback del motivo cuando la última suspensión no trae `message`
            -- (mismo criterio que MotivoMapper.mapear_estricto en Bloqueos).
            ifNull(p.passenger_suspension_comment, '') AS comentario_user,
            ifNull(p.passenger_expulsion_comment, '')  AS comentario_expulsion_user,
            ifNull(p.driver_suspension_comment, '')    AS comentario_driver,
            s.imei                              AS imei,
            s.ip_lat                            AS ip_lat,
            s.ip_lon                            AS ip_lon,
            concat(toString(s.ip_lat), ', ', toString(s.ip_lon)) AS coordenadas,
            s.blocked_session                   AS blocked_session,
            p.is_deactivated                    AS is_deactivated,
            p.is_driver_suspended               AS is_driver_suspended,
            p.suspended                         AS suspended_user,
            p.expelled                          AS status_expelled,
            pwd.pssg_photo_url                  AS pssg_photo_url,
            ROW_NUMBER() OVER (PARTITION BY p._id ORDER BY p.created_at DESC) AS rn
        FROM picapmongoprod.passengers p
        LEFT JOIN picapmongoprod.sessions          s   ON p._id = s.passenger_id
        LEFT JOIN picapmongoprod.passengers_w_data pwd ON p._id = pwd._id
        WHERE %{condicion}
    )
    WHERE rn = 1
    ORDER BY creacion_cuenta ASC
    LIMIT %{limite}
  SQL

  # Sujetos que hoy tienen una placa dada. Se resuelve por
  # vehicles → driver_vehicle_enrollments → driver_id y se inyecta como
  # subconsulta del WHERE de Q_CONSULTA_DATOS.
  #
  # NO se filtra por enrollment_status_cd: para una consulta de datos interesa
  # también quién TUVO la placa, no solo el enrolamiento activo.
  # Tokens: %{col_placa} %{placa}
  Q_CONSULTA_DATOS_POR_PLACA = <<~'SQL'
    toString(p._id) IN (
        SELECT DISTINCT toString(dve.driver_id)
        FROM picapmongoprod.driver_vehicle_enrollments dve
        WHERE toString(dve.vehicle_id) IN (
            SELECT toString(_id)
            FROM picapmongoprod.vehicles
            WHERE upper(trim(toString(%{col_placa}))) = '%{placa}'
        )
    )
  SQL

  # ── Consulta de Datos: histórico de bloqueos ─────────────────────────────
  # Cuántas veces estuvo suspendida y cuántas expulsada cada cuenta. Solo los
  # conteos: el detalle de cada bloqueo ya lo da el módulo Bloqueos.
  #
  # Mismas dos tablas y el mismo criterio que Q_BLOQUEOS: `permanent` marca la
  # suspensión como permanente → expulsión, y el resto son temporales. El campo
  # llega como String en passenger_suspensions y como Bool en driver_suspensions
  # (así lo replicó Mongo), por eso cada rama lo normaliza distinto.
  #
  # NO se filtra por fecha: el punto es el histórico completo de la cuenta.
  #
  # El GROUP BY interno por suspension_id deduplica las versiones del documento
  # que ClickHouse todavía no compactó; sin eso un bloqueo reciente se cuenta 2
  # o 3 veces. Se agrupa con max(permanent_flag) para que una suspensión que fue
  # elevada a permanente cuente una sola vez, y como expulsión.
  # Tokens: %{ids}
  # v3.3.160: además de los conteos, trae la ÚLTIMA suspensión con su detalle
  # (mensaje, permanente, desde/hasta, de qué tabla salió) para que la ficha
  # diga POR QUÉ está bloqueada la cuenta. Se elige con argMax por fecha sobre
  # una tupla, así todos los campos vienen de la MISMA suspensión (argMax por
  # columna podía mezclar el mensaje de una con el `hasta` de otra cuando
  # alguna venía NULL). `message` es el texto largo; el motivo corto lo saca
  # MotivoMapper en el controller, igual que el módulo Bloqueos.
  Q_CONSULTA_DATOS_BLOQUEOS = <<~'SQL'
    SELECT
        user_id,
        countIf(permanente = 0)     AS suspensiones,
        countIf(permanente = 1)     AS expulsiones,
        count()                     AS total_bloqueos,
        formatDateTime(toTimeZone(max(fecha), 'America/Bogota'), '%Y-%m-%d %H:%i') AS ultimo_bloqueo,
        argMax(detalle, fecha).1    AS ultimo_mensaje,
        argMax(detalle, fecha).2    AS ultimo_permanente,
        argMax(detalle, fecha).3    AS ultimo_desde,
        argMax(detalle, fecha).4    AS ultimo_hasta,
        argMax(detalle, fecha).5    AS ultimo_origen,
        argMax(detalle, fecha).6    AS ultimo_vigente,
        argMax(detalle, fecha).7    AS ultimo_tipos
    FROM (
        SELECT
            user_id,
            suspension_id,
            -- ⚠️ alias distinto de la columna: en ClickHouse `max(x) AS x`
            -- pisa a `x` dentro del argMax de al lado (ILLEGAL_AGGREGATION).
            max(permanent_flag) AS permanente,
            max(created)        AS fecha,
            argMax((mensaje, permanent_flag, desde, hasta, origen, vigente, tipos), created) AS detalle
        FROM (
            SELECT
                toString(passenger_id) AS user_id,
                toString(_id)          AS suspension_id,
                created_at             AS created,
                multiIf(lower(ifNull(toString(permanent), '')) IN ('true', '1'), 1, 0) AS permanent_flag,
                ifNull(toString(message), '')                                          AS mensaje,
                parseDateTimeBestEffortOrNull(toString(starts_at))                     AS starts_dt,
                -- ends_at vacío llega como el centinela 2106-02-07: se trata como "sin fin".
                if(parseDateTimeBestEffortOrNull(toString(ends_at)) < toDateTime('2100-01-01'),
                   parseDateTimeBestEffortOrNull(toString(ends_at)), NULL)             AS ends_dt,
                parseDateTimeBestEffortOrNull(toString(updated_at))                    AS updated_dt,
                ifNull(formatDateTime(toTimeZone(starts_dt, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS desde,
                ifNull(formatDateTime(toTimeZone(ends_dt,   'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS hasta,
                -- Vigente = ya empezó, no terminó (o no tiene fin) y nadie la tocó
                -- después de arrancar (una reactivación actualiza updated_at; es el
                -- mismo criterio de Q_BLOQUEOS para "reactivado_en").
                toUInt8(ifNull(starts_dt IS NOT NULL AND starts_dt <= now()
                        AND (ends_dt IS NULL OR ends_dt >= now())
                        AND (updated_dt IS NULL OR updated_dt <= starts_dt + INTERVAL 5 MINUTE), 0)) AS vigente,
                ''                                                                     AS tipos,
                'USUARIO CONSUMIDOR'                                                   AS origen
            FROM picapmongoprod.passenger_suspensions
            WHERE passenger_id IN (%{ids})
            UNION ALL
            SELECT
                toString(driver_id) AS user_id,
                toString(_id)       AS suspension_id,
                created_at          AS created,
                multiIf(ifNull(permanent, false) = true, 1, 0) AS permanent_flag,
                ifNull(toString(message), '')                  AS mensaje,
                parseDateTimeBestEffortOrNull(toString(starts_at)) AS starts_dt,
                if(parseDateTimeBestEffortOrNull(toString(ends_at)) < toDateTime('2100-01-01'),
                   parseDateTimeBestEffortOrNull(toString(ends_at)), NULL) AS ends_dt,
                parseDateTimeBestEffortOrNull(toString(updated_at)) AS updated_dt,
                ifNull(formatDateTime(toTimeZone(starts_dt, 'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS desde,
                ifNull(formatDateTime(toTimeZone(ends_dt,   'America/Bogota'), '%Y-%m-%d %H:%i'), '') AS hasta,
                toUInt8(ifNull(starts_dt IS NOT NULL AND starts_dt <= now()
                        AND (ends_dt IS NULL OR ends_dt >= now())
                        AND (updated_dt IS NULL OR updated_dt <= starts_dt + INTERVAL 5 MINUTE), 0)) AS vigente,
                -- Qué servicio se le suspendió ('pibox', 'picap'…): una suspensión
                -- por tipo de servicio NO prende is_driver_suspended en la cuenta.
                ifNull(toString(suspended_service_types), '')   AS tipos,
                'USUARIO PRESTADOR'                            AS origen
            FROM picapmongoprod.driver_suspensions
            WHERE driver_id IN (%{ids})
        )
        GROUP BY user_id, suspension_id
    )
    GROUP BY user_id
  SQL

  # Nombres de service_type que son Pibox (mensajería y carga). Es la MISMA
  # lista que usan el Informe Cash Out (perfil_piloto) y el Reporte OPS CV:
  # si acá se agrega o se saca un nombre y allá no, dos módulos terminan
  # contando distinto el mismo servicio.
  TIPOS_SERVICIO_PIBOX = [
    "Pibox (Mensajería)", "Mensajería", "Mensajería en bicicleta",
    "Moto Favor", "Moto favor", "Carro Mensajeria", "Pidelo",
    "Carga", "Carga Carry", "Carga Moto-Vagón",
    "Carga NHR", "Carga NKR", "Carga NPR", "Carga Trailer", "NHR Refrigerada",
  ].freeze

  # La lista ya lista para pegar dentro de un IN (…). Ninguno de los nombres
  # lleva comilla simple, pero se escapan igual por si mañana alguno la lleva.
  LISTA_SQL_TIPOS_PIBOX = TIPOS_SERVICIO_PIBOX.map { |n| "'#{QueriesService.lit(n)}'" }.join(", ").freeze

  # ── Consulta de Datos: servicios por tipo y por estado ───────────────────
  # "Cuántos servicios hizo", partido en los tres tipos que mira Monitoreo:
  #   · Mensajería B2B → servicio Pibox CON company_id (corporativo)
  #   · Mensajería B2C → servicio Pibox SIN company_id (no corporativo)
  #   · Rent           → todo lo demás (moto, moto vip, carro, subasta…)
  #
  # v3.3.155: ya no solo los finalizados. Cada booking cae en UN estado:
  #   · finalizado           → status_cd IN (4, 107, 108), el mismo criterio con
  #                            el que el Reporte OPS CV rotula 'Finalizado'.
  #   · cancelado_piloto     → status_cd = 100 ("Cancelado por conductor"), o
  #                            canceled_by_id = driver_id.
  #   · cancelado_usuario    → status_cd = 102 ("Cancelado por pasajero"), o
  #                            canceled_by_id = passenger_id.
  #   · cancelado_plataforma → status_cd = 104, o canceled_by_id de alguien que
  #                            no es ni el piloto ni el pasajero (admin / web).
  #   · expirado             → status_cd = 101: nadie lo tomó y se venció solo.
  #   · en_curso             → los estados intermedios de la app (0-7, 14) y del
  #                            enrutado Pibox (109, 110, 120, 200-202).
  #   · otro                 → cualquier código que no esté arriba (300, 301…),
  #                            para que un estado nuevo del backend no
  #                            desaparezca en silencio.
  #
  # MEDIDO sobre 14 días de bookings (2026-09-10): el 100 tiene piloto asignado
  # en el 100% de los casos y el 101 en el 0%; el 102 tiene piloto solo en el
  # 29% — o sea que "le cancelaron al piloto" es el 102 CON driver_id, que es
  # justamente lo que filtra la rama `piloto` del UNION. `canceled_by_id` viene
  # vacío en el 99,8% de las cancelaciones, así que el código manda y el
  # cancelador solo desempata.
  #
  # Para la rama `piloto`, cancelado_usuario se lee "le canceló el usuario";
  # para la rama `usuario`, cancelado_piloto se lee "le canceló el piloto". El
  # front pone la etiqueta según la columna.
  #
  # Se cuenta con uniqExact sobre el _id, no con count(): bookings guarda una
  # fila por versión del documento y las recientes todavía no están compactadas.
  # ⚠️ Un booking cuyo estado cambió entre versiones (p. ej. 1 → 4) cuenta en
  # las dos: es el mismo margen de error que ya tenía la versión anterior de
  # esta consulta y se acepta a cambio de no traer `bookings FINAL`.
  #
  # Se parte por rol porque una cuenta puede haber PEDIDO servicios como usuario
  # y PRESTADO otros como piloto — sumarlos escondería de cuál se trata. Por eso
  # también son dos ramas del UNION y no un OR: un booking donde la cuenta es a
  # la vez pasajero y piloto tiene que contar en las dos filas.
  #
  # %{filtro_fecha} es '' (histórico completo) o el rango que eligió quien
  # consulta, ya renderizado por el controller sobre b.created_at.
  # Tokens: %{ids} %{tipos_pibox} %{filtro_fecha}
  Q_CONSULTA_DATOS_SERVICIOS = <<~'SQL'
    SELECT
        user_id,
        rol,
        tipo,
        estado,
        uniqExact(booking_id) AS n
    FROM (
        SELECT
            toString(b.driver_id) AS user_id,
            'piloto'              AS rol,
            toString(b._id)       AS booking_id,
            multiIf(
                JSONExtractString(st.name, 'es') NOT IN (%{tipos_pibox}), 'rent',
                notEmpty(ifNull(toString(b.company_id), '')),             'mensajeria_b2b',
                'mensajeria_b2c'
            ) AS tipo,
            -- El cancelador se normaliza a '' ANTES de compararlo: sin eso, un
            -- booking sin cancelador y sin piloto daría '' = '' y caería en
            -- cancelado_piloto (pasa en la rama usuario con los expirados).
            ifNull(toString(b.canceled_by_id), '') AS cancelador,
            multiIf(
                b.status_cd IN (4, 107, 108),                                                       'finalizado',
                b.status_cd = 100 OR (notEmpty(cancelador) AND cancelador = ifNull(toString(b.driver_id), '')),    'cancelado_piloto',
                b.status_cd = 102 OR (notEmpty(cancelador) AND cancelador = ifNull(toString(b.passenger_id), '')), 'cancelado_usuario',
                b.status_cd = 104 OR notEmpty(cancelador),                                                        'cancelado_plataforma',
                b.status_cd = 101,                                                                  'expirado',
                b.status_cd IN (0, 1, 2, 3, 5, 6, 7, 14, 109, 110, 120, 200, 201, 202),             'en_curso',
                'otro'
            ) AS estado
        FROM picapmongoprod.bookings b
        LEFT JOIN picapmongoprod.service_types st ON st._id = b.requested_service_type_id
        WHERE b.driver_id IN (%{ids})
          %{filtro_fecha}

        UNION ALL

        SELECT
            toString(b.passenger_id) AS user_id,
            'usuario'                AS rol,
            toString(b._id)          AS booking_id,
            multiIf(
                JSONExtractString(st.name, 'es') NOT IN (%{tipos_pibox}), 'rent',
                notEmpty(ifNull(toString(b.company_id), '')),             'mensajeria_b2b',
                'mensajeria_b2c'
            ) AS tipo,
            -- El cancelador se normaliza a '' ANTES de compararlo: sin eso, un
            -- booking sin cancelador y sin piloto daría '' = '' y caería en
            -- cancelado_piloto (pasa en la rama usuario con los expirados).
            ifNull(toString(b.canceled_by_id), '') AS cancelador,
            multiIf(
                b.status_cd IN (4, 107, 108),                                                       'finalizado',
                b.status_cd = 100 OR (notEmpty(cancelador) AND cancelador = ifNull(toString(b.driver_id), '')),    'cancelado_piloto',
                b.status_cd = 102 OR (notEmpty(cancelador) AND cancelador = ifNull(toString(b.passenger_id), '')), 'cancelado_usuario',
                b.status_cd = 104 OR notEmpty(cancelador),                                                        'cancelado_plataforma',
                b.status_cd = 101,                                                                  'expirado',
                b.status_cd IN (0, 1, 2, 3, 5, 6, 7, 14, 109, 110, 120, 200, 201, 202),             'en_curso',
                'otro'
            ) AS estado
        FROM picapmongoprod.bookings b
        LEFT JOIN picapmongoprod.service_types st ON st._id = b.requested_service_type_id
        WHERE b.passenger_id IN (%{ids})
          %{filtro_fecha}
    )
    GROUP BY user_id, rol, tipo, estado
  SQL

  # ── Consulta de Datos: última conexión ───────────────────────────────────
  # v3.3.155: la sesión más reciente de la cuenta, con la posición GPS que la
  # app reportó en ese momento. NO es lo mismo que las "coordenadas (IP)" de la
  # ficha: `ip_lat/ip_lon` salen de la IP y `lat/lon` del GPS del teléfono, y
  # además la ficha engancha UNA sesión cualquiera (la del ROW_NUMBER por
  # p.created_at), no la última.
  #
  # `updated_at` de sessions se mueve con cada latido de la app, así que es la
  # mejor aproximación a "última vez que se conectó" que hay en la réplica.
  # Viene en UTC y se muestra en hora Colombia como el resto del portal.
  #
  # Se elige la fila con ROW_NUMBER y no con argMax por columna: con argMax,
  # una sesión reciente sin lat dejaría la fecha de una y la coordenada de otra.
  # Tokens: %{ids}
  Q_CONSULTA_DATOS_ULTIMA_CONEXION = <<~'SQL'
    SELECT user_id, fecha, lat, lon, app_version, os, modelo
    FROM (
        SELECT
            toString(passenger_id)                                                     AS user_id,
            formatDateTime(toTimeZone(updated_at, 'America/Bogota'), '%Y-%m-%d %H:%i:%S') AS fecha,
            lat                                                                        AS lat,
            lon                                                                        AS lon,
            ifNull(toString(app_version), '')                                          AS app_version,
            ifNull(toString(os), '')                                                   AS os,
            concat(ifNull(toString(brand), ''), ' ', ifNull(toString(model), ''))      AS modelo,
            ROW_NUMBER() OVER (PARTITION BY passenger_id ORDER BY updated_at DESC)     AS rn
        FROM picapmongoprod.sessions
        WHERE passenger_id IN (%{ids})
          AND updated_at IS NOT NULL
    )
    WHERE rn = 1
  SQL

  # ── Consulta de Datos: última foto de reconocimiento facial ──────────────
  # La tabla y sus columnas entran por token porque la fuente se resuelve en
  # runtime (ver ConsultaDatosController.fuente_foto). Los nombres se validan
  # contra IDENTIFICADOR_SQL antes de llegar acá.
  #
  # El ROW_NUMBER se queda con la más reciente por cuenta. Si la tabla no tiene
  # columna de fecha, %{orden} cae en la url: deja de ser "la última" y pasa a
  # ser "una", y por eso en ese caso %{fecha_sel} viene vacío — el front no
  # muestra fecha que no existe.
  # Tokens: %{tabla} %{col_user} %{col_url} %{fecha_sel} %{orden} %{ids}
  Q_CONSULTA_DATOS_FOTO_FACIAL = <<~'SQL'
    SELECT user_id, url, fecha
    FROM (
        SELECT
            toString(%{col_user}) AS user_id,
            toString(%{col_url})  AS url,
            %{fecha_sel}          AS fecha,
            ROW_NUMBER() OVER (PARTITION BY %{col_user} ORDER BY %{orden} DESC) AS rn
        FROM picapmongoprod.%{tabla}
        WHERE %{col_user} IN (%{ids})
          AND notEmpty(ifNull(toString(%{col_url}), ''))
    )
    WHERE rn = 1
  SQL

  # Variante para cuando la foto facial es una columna de passengers_w_data y
  # no una tabla aparte. LIMIT 1 BY _id descarta las versiones del documento
  # que todavía no se compactaron.
  # Tokens: %{col_url} %{ids}
  Q_CONSULTA_DATOS_FOTO_FACIAL_PWD = <<~'SQL'
    SELECT
        toString(_id)        AS user_id,
        toString(%{col_url}) AS url,
        ''                   AS fecha
    FROM picapmongoprod.passengers_w_data
    WHERE _id IN (%{ids})
      AND notEmpty(ifNull(toString(%{col_url}), ''))
    LIMIT 1 BY _id
  SQL


  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ ALERTA SALDOS — billeteras cuyo saldo supera el umbral de su moneda.     ║
  # ║                                                                          ║
  # ║ Verificada contra ClickHouse el 2026-08-21. Dos decisiones que NO son    ║
  # ║ obvias y que costaron descubrir:                                         ║
  # ║                                                                          ║
  # ║  1. El saldo sale de `wallet_accounts.balance` (JSON {cents,currency_iso})║
  # ║     y NO de rastrear el amount_after_transaction del último movimiento.   ║
  # ║     La columna existe: la que no existe es `balance_cents`, que es a lo   ║
  # ║     que se refiere el comentario de wallet_controller.rb. Calcularlo por  ║
  # ║     transacciones da mal en el 24% de las cuentas con actividad reciente  ║
  # ║     porque varias tx comparten el mismo created_at al segundo (las        ║
  # ║     PocketConciliation vienen de a pares) y el argMax desempata al azar.  ║
  # ║     Se verificó que el balance NUNCA está rezagado: en las 1.445 cuentas  ║
  # ║     que diferían, wallet_accounts.updated_at era siempre igual o          ║
  # ║     posterior al último movimiento (0 casos al revés).                    ║
  # ║                                                                          ║
  # ║  2. La moneda sale de balance.currency_iso y NO de default_money_iso.     ║
  # ║     Discrepan en 16.861 de 24.480.274 billeteras; hay cuentas con         ║
  # ║     default_money_iso='USD' cuyo saldo está en realidad en COP, y         ║
  # ║     medirlas contra el umbral en dólares las marcaba sin serlo.           ║
  # ║                                                                          ║
  # ║ El país se deriva de la moneda, no de passengers.g_country: esa columna   ║
  # ║ mezcla ISO con nombres en español ('MX' y 'México') y tiene 1.097.405     ║
  # ║ registros vacíos.                                                        ║
  # ║                                                                          ║
  # ║ El filtro se aplica PRIMERO contra wallet_accounts (barato) y recién      ║
  # ║ después se busca el último movimiento de las que pasaron: así no hay      ║
  # ║ GROUP BY sobre toda wallet_account_transactions.                          ║
  # ║                                                                          ║
  # ║ Tokens: %{umbral_sql} %{filtro_pais} %{filtro_fecha} %{filtro_tipo}       ║
  # ║         %{limite}                                                        ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_ALERTA_SALDOS = <<~'SQL'
    WITH
        billeteras AS (
            SELECT * FROM (
                SELECT
                    w._id          AS account_id,
                    w.type_cd      AS type_cd,
                    w.passenger_id AS passenger_id,
                    w.company_id   AS company_id,
                    w.saldo_actual AS saldo_actual,
                    w.moneda       AS moneda,
                    -- El umbral depende de la moneda, así que se calcula en una
                    -- capa aparte: dentro del mismo SELECT que define `moneda`
                    -- dependería de que ClickHouse resuelva el alias, y no vale
                    -- la pena apoyarse en eso.
                    %{umbral_sql}  AS umbral
                FROM (
                    SELECT
                        _id,
                        type_cd,
                        ifNull(toString(passenger_id), '')                          AS passenger_id,
                        ifNull(toString(company_id), '')                            AS company_id,
                        toFloat64OrNull(JSONExtractString(balance, 'cents')) / 100  AS saldo_actual,
                        if(notEmpty(JSONExtractString(balance, 'currency_iso')),
                           JSONExtractString(balance, 'currency_iso'),
                           ifNull(default_money_iso, ''))                           AS moneda
                    FROM picapmongoprod.wallet_accounts FINAL
                    WHERE length(ifNull(balance, '')) > 2
                ) AS w
            )
            WHERE saldo_actual > umbral
              %{filtro_pais}
              %{filtro_tipo_billetera}
        ),
        movs AS (
            SELECT
                t.account_id                                                                 AS account_id,
                t.created_at                                                                 AS fecha,
                ifNull(t._type, '')                                                          AS tipo_tx,
                ifNull(t.description, '')                                                    AS descripcion,
                toFloat64OrNull(JSONExtractString(t.amount, 'cents')) / 100                  AS valor,
                toFloat64OrNull(JSONExtractString(t.amount_after_transaction, 'cents')) / 100 AS aat,
                t._sdc_batched_at                                                            AS sdc,
                b.saldo_actual                                                               AS saldo_wallet
            FROM picapmongoprod.wallet_account_transactions AS t
            INNER JOIN billeteras AS b ON b.account_id = t.account_id
            WHERE t.account_id IN (SELECT account_id FROM billeteras)
              AND length(ifNull(t.amount_after_transaction, '')) > 2
        ),
        ult_fecha AS (
            SELECT account_id, max(fecha) AS fecha FROM movs GROUP BY account_id
        ),
        ultimo AS (
            SELECT
                account_id,
                -- Desempate del último movimiento: cuando varias tx comparten el
                -- mismo created_at al segundo, gana la que deja el saldo igual al
                -- balance del wallet (es la que efectivamente lo dejó así). Si
                -- ninguna coincide, gana la de _sdc_batched_at más reciente.
                argMax(
                    tuple(fecha, tipo_tx, descripcion, valor),
                    (if(abs(aat - saldo_wallet) < 0.01, 1, 0), sdc)
                ) AS t
            FROM movs
            WHERE (account_id, fecha) IN (SELECT account_id, fecha FROM ult_fecha)
            GROUP BY account_id
        ),
        empleados AS (
            SELECT DISTINCT account_id
            FROM picapmongoprod.wallet_account_transactions
            WHERE account_id IN (SELECT account_id FROM billeteras)
              AND lower(ifNull(_type, '')) = 'walletaccounttransactionbatchdispersion'
        ),
        personas AS (
            SELECT
                _id,
                argMax(trim(concat(ifNull(name, ''),
                       if(notEmpty(ifNull(last_name, '')), concat(' ', last_name), ''))),
                       _sdc_batched_at)                       AS nombre,
                argMax(ifNull(driver_enrollment_status_cd, -1),
                       _sdc_batched_at)                       AS enrollment
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT passenger_id FROM billeteras WHERE passenger_id != '')
            GROUP BY _id
        ),
        companias AS (
            SELECT _id, ifNull(name, '') AS nombre
            FROM picapmongoprod.companies FINAL
            WHERE _id IN (SELECT company_id FROM billeteras WHERE company_id != '')
        ),
        armado AS (
            SELECT
                b.account_id AS account_id,

                multiIf(b.type_cd = 0, 'Original (Picash)',
                        b.type_cd = 1, 'Promocional',
                        b.type_cd = 2, 'Compañía',
                        concat('Otra (type_cd=', toString(b.type_cd), ')'))       AS tipo_billetera,

                multiIf(b.company_id != '' OR b.type_cd = 2,               'Compañía',
                        b.account_id IN (SELECT account_id FROM empleados), 'Empleado',
                        p.enrollment = 3,                                  'Piloto',
                                                                           'Pasajero') AS tipo_usuario,

                multiIf(
                    b.moneda = 'COP', 'Colombia',
                    b.moneda = 'MXN', 'México',
                    b.moneda = 'NIO', 'Nicaragua',
                    b.moneda = 'GTQ', 'Guatemala',
                    b.moneda = 'PEN', 'Perú',
                    b.moneda = 'BRL', 'Brasil',
                    b.moneda = 'ARS', 'Argentina',
                    b.moneda = 'CLP', 'Chile',
                    b.moneda = 'PYG', 'Paraguay',
                    b.moneda = 'UYU', 'Uruguay',
                    b.moneda = 'BOB', 'Bolivia',
                    b.moneda = 'CRC', 'Costa Rica',
                    b.moneda = 'DOP', 'República Dominicana',
                    b.moneda = 'HNL', 'Honduras',
                    b.moneda = 'SVC', 'El Salvador',
                    b.moneda = 'USD', 'Ecuador / USD',
                    'Sin identificar'
                )                                                                 AS pais,

                if(notEmpty(b.moneda), b.moneda, '(sin moneda)')                   AS moneda,

                -- ID del dueño de la billetera: passenger_id (pasajero, piloto o
                -- empleado) o company_id (compañía). Con el _id de la billetera
                -- no se encuentra a la persona en el resto de herramientas.
                -- Verificado 2026-10-20: ninguna billetera trae los dos.
                if(b.company_id != '', b.company_id, b.passenger_id)              AS id_titular,

                if(b.company_id != '',
                   if(notEmpty(cmp.nombre), cmp.nombre, 'Sin nombre'),
                   if(notEmpty(p.nombre),   p.nombre,   'Sin nombre'))            AS titular,

                round(b.saldo_actual, 2)                                          AS saldo_actual,
                b.umbral                                                          AS umbral,
                round(u.t.4, 2)                                                   AS ultimo_saldo,

                concat(
                    multiIf(
                        lower(u.t.2) = 'walletaccounttransactionbookingdriverpayment',        'Pago de servicio',
                        lower(u.t.2) = 'walletaccounttransactionbookingpassengercharge',      'Cobro de servicio',
                        lower(u.t.2) = 'walletaccounttransactiondriverrecharge',              'Recarga',
                        lower(u.t.2) = 'walletaccounttransactionchargemoney',                 'Recarga TC',
                        lower(u.t.2) = 'walletaccounttransactionrefacilnequipayment',         'Recarga Refacilpay',
                        lower(u.t.2) = 'walletaccounttransactioncommissiondriverpayment',     'Cobro de comisión',
                        lower(u.t.2) = 'walletaccounttransactionfraudcommission',             'Cobro de comisión (fraude)',
                        lower(u.t.2) = 'walletaccounttransactioncommissioncompanypayment',    'Comisión de compañía',
                        lower(u.t.2) = 'walletaccounttransactionpocketconciliation',          'Conciliación de bolsillos',
                        lower(u.t.2) = 'walletaccounttransactionbatchdispersion',             'Bono Pibox (dispersión)',
                        lower(u.t.2) = 'walletaccounttransactionpromocampaign',               'Pago de campaña',
                        lower(u.t.2) = 'walletaccounttransactionbookingdriverincentive',      'Pago de incentivo',
                        lower(u.t.2) = 'walletaccounttransactiondriverstreak',                'Bono de racha',
                        lower(u.t.2) = 'walletaccounttransactionbookinghelpbonus',            'Ayuda / inmovilización',
                        lower(u.t.2) = 'walletaccounttransactionsacrequest',                  'SAC reclamaciones',
                        lower(u.t.2) = 'walletaccountsendmoneytransaction',                   'Envío de dinero',
                        lower(u.t.2) = 'walletaccounttransactioncreditinstalmentpayment',     'Crédito Pibank',
                        lower(u.t.2) = 'walletaccounttransactionexpirepromobalance',          'Expiración de saldo promo',
                        lower(u.t.2) = 'walletaccounttransactionpromocodemultipleuse',        'Código promocional',
                        lower(u.t.2) = 'walletaccounttransactionpenaltycancel',               'Penalidad por cancelación',
                        lower(u.t.2) = 'walletaccounttransactionpenaltycancelrefund',         'Reembolso de penalidad',
                        lower(u.t.2) = 'walletaccounttransactionpenaltycancelpayment',        'Pago de penalidad',
                        lower(u.t.2) = 'walletaccounttransactionpinpurchase',                 'Compra de PIN',
                        lower(u.t.2) = 'walletaccounttransactionextracharge',                 'Cargo extra',
                        lower(u.t.2) = 'walletaccounttransactiondirectpayment',               'Pago directo',
                        lower(u.t.2) = 'walletaccounttransactionpiboxpenalty',                'Penalidad Pibox',
                        lower(u.t.2) = 'walletaccounttransactiondriverproplancheckout',       'Plan Pro piloto',
                        lower(u.t.2) = 'walletaccounttransactioncompanyinvoiceadjustment',    'Ajuste de factura',
                        lower(u.t.2) = 'walletaccounttransactionbookingcompanycharge',        'Cobro a compañía',
                        lower(u.t.2) = 'walletaccounttransactionbookingcompanycollectionfee', 'Fee de recaudo',
                        lower(u.t.2) = 'walletaccounttransactionbookingcompanyivacharge',     'IVA a compañía',
                        lower(u.t.2) = 'walletaccounttransactioncompanystoragecharge',        'Cobro de bodegaje',
                        lower(u.t.2) = 'walletaccounttransactionbookingdriverivareimbursement','Reintegro de IVA',
                        lower(u.t.2) = 'walletaccounttransactionbookingdriverretention',      'Retención',
                        lower(u.t.2) = 'walletaccounttransactionbookingpssgretentiondiscount','Motor de retención',
                        lower(u.t.2) LIKE '%daviplatacashout%',                               'Cash Out Daviplata',
                        lower(u.t.2) LIKE '%counterdelivery%',                                'Pago contraentrega',
                        replaceAll(u.t.2, 'WalletAccountTransaction', '')
                    ),
                    if(notEmpty(u.t.3), concat(' — ', u.t.3), '')
                )                                                                 AS descripcion_ultimo_mov,

                toTimeZone(u.t.1, 'America/Bogota')                               AS ts_ultimo_mov
            FROM billeteras AS b
            LEFT JOIN ultimo    AS u   ON u.account_id = b.account_id
            LEFT JOIN personas  AS p   ON p._id        = b.passenger_id
            LEFT JOIN companias AS cmp ON cmp._id      = b.company_id
        ),
        filtrado AS (
            SELECT * FROM armado
            WHERE 1 = 1
              %{filtro_fecha}
              %{filtro_tipo_usuario}
        )
    SELECT
        account_id,
        id_titular,
        tipo_billetera,
        tipo_usuario,
        pais,
        moneda,
        titular,
        saldo_actual,
        umbral,
        ultimo_saldo,
        descripcion_ultimo_mov,
        formatDateTime(ts_ultimo_mov, '%d/%m/%Y %H:%i:%S') AS fecha_ultimo_mov,
        toString(toDate(ts_ultimo_mov))                    AS fecha_ultimo_mov_iso,
        count() OVER ()                                    AS total_filas
    FROM filtrado
    ORDER BY saldo_actual DESC
    LIMIT %{limite}
  SQL


  # ╔══════════════════════════════════════════════════════════════════════════╗
  # ║ MOTOR DE RETENCIÓN — pagos del descuento de retención al piloto.         ║
  # ║                                                                          ║
  # ║ Una fila por transacción WalletAccountTransactionBookingPssgRetentionDis-║
  # ║ count (que se ACREDITA a la billetera del PILOTO), con el viaje que la   ║
  # ║ originó y el pasajero que recibió el descuento. Cada fila trae además    ║
  # ║ columnas que dicen si ese pago cumplió cada regla de la campaña.         ║
  # ║                                                                          ║
  # ║ Verificada contra ClickHouse el 2026-08-21 con el caso conocido:         ║
  # ║ pasajero 66c2547120b2d08aab75b7eb, servicio 6a864e34b77609bc6d2004f4,    ║
  # ║ piloto 67c8bfcb0e08527430e00806, tx 6a865165dde4437201362d6f, C$12 sobre ║
  # ║ un viaje de C$52. Sobre 324 pagos de la campaña de agosto detectó 9 que  ║
  # ║ rompen la regla de inactividad (uno con 0 días).                         ║
  # ║                                                                          ║
  # ║ ⚠ CUATRO COSAS QUE LA FUENTE HACE MAL Y ESTA QUERY CORRIGE:              ║
  # ║                                                                          ║
  # ║  1. `amount.currency_iso` MIENTE: dice 'COP' en el 100% de los pagos     ║
  # ║     cuando el dinero es NIO (el amount_after_transaction y el booking    ║
  # ║     sí dicen NIO). La moneda sale del BOOKING, nunca del amount.         ║
  # ║  2. `bookings` guarda una fila por VERSIÓN del documento; sin dedup por  ║
  # ║     `_id` el join infla 322 pagos a 328. Por eso `bk` usa LIMIT 1 BY.    ║
  # ║  3. `description` está VACÍA en ClickHouse — el texto que se ve en Trump ║
  # ║     no está guardado acá, así que la etiqueta se arma en la query.       ║
  # ║  4. `total_final_cost` viene vacío siempre; el costo está en `final_cost`║
  # ║                                                                          ║
  # ║ Tokens: %{tz} %{vig_desde} %{vig_hasta} %{lookback_dias}                 ║
  # ║         %{dias_inactividad} %{dias_retencion_previa} %{valor_cents}      ║
  # ║         %{servicios_permitidos} %{filtro_pais} %{filtro_ciudad}          ║
  # ║         %{filtro_fecha_servicio} %{filtro_busqueda} %{filtro_cumple}     ║
  # ║         %{limite}                                                        ║
  # ╚══════════════════════════════════════════════════════════════════════════╝
  Q_MOTOR_RETENCION = <<~'SQL'
    WITH
        -- Códigos ISO de departamento → nombre. g_adm_area_lv_1 y _lv_2 vienen
        -- sucios: en unos viajes traen el nombre ('Managua') y en otros el código
        -- ('MN'). Medido en la campaña de agosto 2026: 265 filas 'Managua' contra
        -- 58 'MN'. Sin esto, filtrar por 'Managua' se come el 18% de las filas.
        -- ⚠ Solo 'MN' está verificado contra datos reales; el resto se agregó para
        --   que el reporte no se rompa en otros departamentos, sin comprobar.
        ['MN', 'JI', 'LE', 'CI', 'GR', 'MS', 'CA', 'ES', 'MD', 'NS', 'RI', 'SJ', 'BO', 'CO', 'AN', 'AS'] AS _CIUDAD_CODIGOS,
        ['Managua', 'Jinotega', 'León', 'Chinandega', 'Granada', 'Masaya', 'Carazo', 'Estelí',
         'Madriz', 'Nueva Segovia', 'Rivas', 'Río San Juan', 'Boaco', 'Chontales',
         'RACCN', 'RACCS']                                                   AS _CIUDAD_NOMBRES,

        ---------------------------------------------------------------------------
        -- 1. Pagos de Motor de Retención en la ventana
        ---------------------------------------------------------------------------
        pagos AS (
            SELECT
                _id                                                            AS id_transaccion,
                account_id                                                     AS account_id,
                booking_id                                                     AS booking_id,
                created_at                                                     AS ts_pago,
                toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100       AS valor_pago,
                toInt64OrNull(JSONExtractString(amount, 'cents'))               AS valor_pago_cents
            FROM picapmongoprod.wallet_account_transactions
            WHERE lower(ifNull(_type, '')) = 'walletaccounttransactionbookingpssgretentiondiscount'
              AND toDateTime(created_at, '%{tz}') >= toDateTime('%{vig_desde} 00:00:00', '%{tz}')
              AND toDateTime(created_at, '%{tz}') <= toDateTime('%{vig_hasta} 23:59:59', '%{tz}')
              AND notEmpty(ifNull(booking_id, ''))
            -- Una fila por transacción: la tabla guarda una por versión del documento.
            ORDER BY _sdc_batched_at DESC
            LIMIT 1 BY _id
        ),

        ---------------------------------------------------------------------------
        -- 2. Viajes de esos pagos, DEDUPLICADOS por _id
        ---------------------------------------------------------------------------
        bk AS (
            SELECT
                _id                                                                AS booking_id,
                ifNull(passenger_id, '')                                           AS passenger_id,
                ifNull(driver_id, '')                                              AS driver_id,
                ifNull(requested_service_type_id, '')                              AS service_type_id,
                ifNull(g_country, '')                                              AS pais,
                -- Ciudad: g_locality en Nicaragua trae el DISTRITO ('Distrito vi'),
                -- así que la ciudad sale de g_adm_area_lv_1. Pero ese campo viene
                -- SUCIO: en unos viajes dice 'Managua' y en otros el código del
                -- departamento ('MN'). Si el nivel 1 parece un código (3 letras o
                -- menos) se cae al nivel 2, que sí trae el nombre. Sin esto, filtrar
                -- por 'Managua' se come las filas que dicen 'MN'.
                trimBoth(multiIf(
                    length(trimBoth(ifNull(g_adm_area_lv_1, ''))) > 3, g_adm_area_lv_1,
                    length(trimBoth(ifNull(g_adm_area_lv_2, ''))) > 3, g_adm_area_lv_2,
                    -- Los dos niveles traen el código: se traduce con el mapa.
                    indexOf(_CIUDAD_CODIGOS, upper(trimBoth(ifNull(g_adm_area_lv_1, '')))) > 0,
                        _CIUDAD_NOMBRES[indexOf(_CIUDAD_CODIGOS, upper(trimBoth(ifNull(g_adm_area_lv_1, ''))))],
                    notEmpty(trimBoth(ifNull(g_adm_area_lv_1, ''))), g_adm_area_lv_1,
                    notEmpty(trimBoth(ifNull(g_locality, ''))),      g_locality,
                    'Sin ciudad'))                                              AS ciudad,
                -- El valor crudo, para poder ver cuándo el mapa no aplicó.
                trimBoth(ifNull(g_adm_area_lv_1, ''))                           AS ciudad_cruda,
                ifNull(g_locality, '')                                             AS zona,
                ifNull(payment_method_cd, '')                                      AS payment_method_cd,
                -- rend_at es String ('2026-08-20T00:59:13.578000'), no DateTime.
                coalesce(parseDateTimeBestEffortOrNull(ifNull(rend_at, '')), created_at) AS ts_servicio,
                -- OJO: el alias NO se puede llamar `final_cost`. Dentro del mismo
                -- SELECT, ClickHouse resuelve el nombre contra el alias (Float64) en
                -- vez de contra la columna (String) y revienta con NO_COMMON_TYPE.
                toFloat64OrNull(JSONExtractString(ifNull(final_cost, '{}'), 'cents')) / 100 AS costo_servicio,
                -- La moneda REAL sale de acá, no del amount de la transacción.
                JSONExtractString(ifNull(final_cost, '{}'), 'currency_iso')         AS moneda,
                toFloat64OrNull(JSONExtractString(ifNull(pssg_retention_discount, '{}'), 'cents')) / 100 AS descuento_booking
            FROM picapmongoprod.bookings
            WHERE _id IN (SELECT booking_id FROM pagos)
            -- Por _sdc_batched_at y no por created_at: created_at es el mismo en
            -- todas las versiones del documento, así que ordenar por él elegiría
            -- una cualquiera. Interesa la ÚLTIMA versión replicada.
            ORDER BY _sdc_batched_at DESC
            LIMIT 1 BY _id
        ),

        ---------------------------------------------------------------------------
        -- 3. Titulares. El piloto se resuelve por la wallet a la que entró el pago
        --    (wallet_accounts.passenger_id = el usuario dueño de la billetera).
        ---------------------------------------------------------------------------
        wa AS (
            SELECT _id AS account_id, ifNull(toString(passenger_id), '') AS user_id
            FROM picapmongoprod.wallet_accounts FINAL
            WHERE _id IN (SELECT account_id FROM pagos)
        ),
        gente AS (
            SELECT
                _id,
                argMax(trim(concat(ifNull(name, ''),
                       if(notEmpty(ifNull(last_name, '')), concat(' ', last_name), ''))),
                       _sdc_batched_at) AS nombre
            FROM picapmongoprod.passengers
            WHERE _id IN (
                SELECT passenger_id FROM bk WHERE passenger_id != ''
                UNION DISTINCT
                SELECT driver_id    FROM bk WHERE driver_id != ''
                UNION DISTINCT
                SELECT user_id      FROM wa WHERE user_id != ''
            )
            GROUP BY _id
        ),
        servicios AS (
            SELECT _id, ifNull(JSONExtractString(name, 'es'), '') AS nombre
            FROM picapmongoprod.service_types FINAL
            WHERE _id IN (SELECT service_type_id FROM bk WHERE service_type_id != '')
        ),

        ---------------------------------------------------------------------------
        -- 4. REGLA "no usó la app en los últimos N días"
        --    Se mide contra el último servicio FINALIZADO (status_cd = 4) ANTERIOR
        --    al viaje de la campaña. Un viaje cancelado no cuenta como uso.
        ---------------------------------------------------------------------------
        viajes_previos AS (
            SELECT
                ifNull(passenger_id, '') AS passenger_id,
                coalesce(parseDateTimeBestEffortOrNull(ifNull(rend_at, '')), created_at) AS ts
            FROM picapmongoprod.bookings
            WHERE passenger_id IN (SELECT passenger_id FROM bk WHERE passenger_id != '')
              AND status_cd = 4
              AND created_at >= toDateTime('%{vig_desde} 00:00:00', '%{tz}') - INTERVAL %{lookback_dias} DAY
        ),
        ultimo_uso AS (
            SELECT
                b.booking_id AS booking_id,
                max(v.ts)    AS ts_ultimo_uso
            FROM bk AS b
            INNER JOIN viajes_previos AS v ON v.passenger_id = b.passenger_id
            WHERE v.ts < b.ts_servicio
            GROUP BY b.booking_id
        ),

        ---------------------------------------------------------------------------
        -- 5. REGLA "sin otra retención en los últimos N días"
        ---------------------------------------------------------------------------
        retenciones_pasajero AS (
            SELECT
                b.passenger_id AS passenger_id,
                p.ts_pago      AS ts_pago
            FROM pagos AS p
            INNER JOIN bk AS b ON b.booking_id = p.booking_id
        ),
        retencion_previa AS (
            SELECT
                b.booking_id                        AS booking_id,
                max(r.ts_pago)                      AS ts_retencion_previa,
                count()                             AS n_retenciones_previas
            FROM bk AS b
            INNER JOIN retenciones_pasajero AS r ON r.passenger_id = b.passenger_id
            INNER JOIN pagos AS pp ON pp.booking_id = b.booking_id
            WHERE r.ts_pago < pp.ts_pago
            GROUP BY b.booking_id
        ),

        ---------------------------------------------------------------------------
        -- 6. Armado
        ---------------------------------------------------------------------------
        armado AS (
            SELECT
                formatDateTime(toTimeZone(p.ts_pago, '%{tz}'), '%d/%m/%Y %H:%i:%S')      AS fecha_de_pago,
                formatDateTime(toTimeZone(b.ts_servicio, '%{tz}'), '%d/%m/%Y %H:%i:%S')  AS fecha_servicio,
                b.booking_id                                                        AS id_servicio,
                b.passenger_id                                                      AS id_pasajero,
                ifNull(gp.nombre, 'Sin nombre')                                     AS nombre_pasajero,
                b.driver_id                                                         AS id_piloto,
                ifNull(gd.nombre, 'Sin nombre')                                     AS nombre_piloto,
                ifNull(st.nombre, 'Sin tipo')                                       AS tipo_servicio,
                b.pais                                                              AS pais,
                b.ciudad                                                            AS ciudad,
                b.ciudad_cruda                                                      AS ciudad_cruda,
                multiIf(b.payment_method_cd = '1', 'Efectivo',
                        b.payment_method_cd = '2', 'Voucher',
                        b.payment_method_cd = '3', 'Tarjeta de crédito',
                        concat('Otro (', b.payment_method_cd, ')'))                 AS medio_de_pago,
                -- La columna `description` está vacía en la base; se arma la etiqueta.
                'Pago descuento de retención del pasajero'                          AS descripcion_pago,
                round(p.valor_pago, 2)                                              AS valor_pago_recibido,
                round(b.costo_servicio, 2)                                          AS final_cost,
                if(notEmpty(b.moneda), b.moneda, '(sin moneda)')                    AS moneda,

                -- ── Auditoría de las reglas ──────────────────────────────────────
                if(isNull(u.ts_ultimo_uso), NULL,
                   dateDiff('day', u.ts_ultimo_uso, b.ts_servicio))                 AS dias_sin_usar_app,
                -- Sin viaje previo = nunca usó la app: cumple por definición.
                if(isNull(u.ts_ultimo_uso), 1,
                   dateDiff('day', u.ts_ultimo_uso, b.ts_servicio) >= %{dias_inactividad}) AS cumple_inactividad,

                if(isNull(rp.ts_retencion_previa), NULL,
                   dateDiff('day', rp.ts_retencion_previa, p.ts_pago))              AS dias_desde_retencion_previa,
                if(isNull(rp.ts_retencion_previa), 1,
                   dateDiff('day', rp.ts_retencion_previa, p.ts_pago) > %{dias_retencion_previa}) AS cumple_sin_retencion_previa,

                has([%{servicios_permitidos}], ifNull(st.nombre, ''))                    AS cumple_tipo_servicio,
                p.valor_pago_cents = %{valor_cents}                                    AS cumple_valor,

                -- Cruce contra el descuento que quedó registrado en el viaje: si no
                -- coincide con lo que se le pagó al piloto, hay un descuadre.
                --
                -- ⚠ OJO CON LOS PAGOS RECIÉN HECHOS. La transacción y el booking se
                --   replican a ClickHouse por separado, así que un pago de hace unos
                --   minutos puede aparecer como descuadre solo porque el booking
                --   todavía no trajo su `pssg_retention_discount`. Pasó el
                --   2026-08-21: el resumen contó 1 descuadre y la consulta de
                --   hallazgos, corrida minutos después, ya no lo encontró. Antes de
                --   reportar un descuadre como real, volver a correrlo más tarde.
                round(b.descuento_booking, 2)                                       AS descuento_en_viaje,
                abs(ifNull(b.descuento_booking, 0) - p.valor_pago) < 0.01           AS cuadra_con_el_viaje,

                p.id_transaccion                                                    AS id_transaccion,
                -- Timestamp crudo solo para ordenar: la fecha visible sale como
                -- dd/mm/yyyy y parsearla de vuelta confunde día con mes.
                p.ts_pago                                                           AS ts_pago_orden
            FROM pagos AS p
            INNER JOIN bk        AS b  ON b.booking_id      = p.booking_id
            LEFT  JOIN wa        AS w  ON w.account_id      = p.account_id
            LEFT  JOIN gente     AS gp ON gp._id            = b.passenger_id
            LEFT  JOIN gente     AS gd ON gd._id            = b.driver_id
            LEFT  JOIN servicios AS st ON st._id            = b.service_type_id
            LEFT  JOIN ultimo_uso     AS u  ON u.booking_id = b.booking_id
            LEFT  JOIN retencion_previa AS rp ON rp.booking_id = b.booking_id
            WHERE 1 = 1
              %{filtro_pais}
              %{filtro_ciudad}
              %{filtro_fecha_servicio}
              %{filtro_busqueda}
        )

        SELECT
            fecha_de_pago,
            fecha_servicio,
            id_servicio,
            id_pasajero,
            nombre_pasajero,
            id_piloto,
            nombre_piloto,
            tipo_servicio,
            pais,
            ciudad,
            ciudad_cruda,
            medio_de_pago,
            descripcion_pago,
            valor_pago_recibido,
            final_cost,
            moneda,
            dias_sin_usar_app,
            cumple_inactividad,
            dias_desde_retencion_previa,
            cumple_sin_retencion_previa,
            cumple_tipo_servicio,
            cumple_valor,
            descuento_en_viaje,
            cuadra_con_el_viaje,
            (cumple_inactividad AND cumple_sin_retencion_previa
             AND cumple_tipo_servicio AND cumple_valor) AS cumple_todas,
            id_transaccion
        FROM armado
        WHERE 1 = 1
          %{filtro_cumple}
        ORDER BY ts_pago_orden DESC
        LIMIT %{limite}

  SQL

  # ════════════════════════════════════════════════════════════════════════
  # FACTURACIÓN RENT CORPORATIVO (Informes → Facturación → Rent Corporativo)
  # ════════════════════════════════════════════════════════════════════════
  #
  # Réplica del generador Python "Facturación Rent Corporativo <Mes>.xlsx"
  # (query.sql + query2.sql). La lógica de negocio es la misma; lo que cambia
  # es la forma: el original definía `q_filtered_bookings` como CTE y lo
  # referenciaba desde 5 CTEs más + el SELECT final, y ClickHouse inlinea cada
  # referencia → `bookings FINAL` se escaneaba ~6 veces. Acá se parte en 4
  # fases que corre RentCorporativoService y se cruzan en Ruby por id:
  #
  #   1. Q_RENT_CORP_BOOKINGS   → bookings B2B Picap Colombia del rango (1 scan)
  #   2. Q_RENT_CORP_WAT        → wallet_account_transactions por booking_id
  #   3. Q_RENT_CORP_PASAJEROS  → passengers_w_data (tienda, piloto, KAM)
  #   4. Q_RENT_CORP_CUPO       → companies.max_wallet_negative (= query2.sql)
  #
  # Los montos JSON se devuelven crudos (nullable) y el GMV/Payment Type se
  # calculan en Ruby con la misma aritmética del SQL original.

  # Variables: %{desde}, %{hasta}, %{filtro_busqueda}
  Q_RENT_CORP_BOOKINGS = <<~'SQL'
    WITH q_service_types AS (
      SELECT
        _id,
        name_es AS name,
        multiIf(
          name_es IN (
            'Pibox (Mensajería)', 'Mensajería en bicicleta', 'Moto Favor\n', 'Moto favor',
            'Carga', 'Carga Carry', 'Carga Moto-Vagón', 'Carga NHR', 'Carga NKR', 'Carga NPR',
            'Mensajería', 'Carro Mensajeria', 'Carga Trailer', 'NHR Refrigerada'
          ), 'Pibox',
          name_es IN (
            'Moto', 'Mototaxi', 'Moto sin conductor', 'Subasta', 'Taxi', 'Carro',
            'Carro sin conductor', 'Moto VIP', 'Moto Económica', 'Carro Quenn',
            'Moto lite', 'Moto Quenn', 'Picap Carro', 'Picap Moto', 'Grúa Carro', 'Grúa Moto'
          ), 'Picap',
          'Other'
        ) AS type
      FROM picapmongoprod.service_types
    )
    SELECT
      b._id                                   AS booking_id,
      ifNull(b.company_id, '')                AS company_id,
      ifNull(b.passenger_id, '')              AS passenger_id,
      ifNull(b.driver_id, '')                 AS driver_id,
      formatDateTime(toTimeZone(b.created_at, 'America/Bogota'), '%Y-%m-%d %H:%i:%S') AS date_time,
      toString(toDate(toTimeZone(coalesce(b.scheduled_at, b.created_at), 'America/Bogota'))) AS fecha_verdadera,
      ifNull(JSONExtractString(cit.name, 'es'), '') AS ciudad,
      ifNull(comp.name, '')                   AS nombre_compania,
      ifNull(comp.commercial_manager_id, '')  AS kam_id,
      replaceAll(ifNull(b.address, ''), '\n', '-')     AS direccion_salida,
      replaceAll(ifNull(b.end_address, ''), '\n', '-') AS direccion_entrega,
      b.estimated_traveled_distance           AS estimated_traveled_distance,
      b.traveled_distance                     AS traveled_distance,
      b.traveled_time                         AS traveled_time,
      toFloat64OrZero(JSONExtractString(b.company_final_cost, 'cents')) / 100            AS company_final_cost,
      toFloat64OrZero(JSONExtractString(b.total_company_final_cost, 'cents')) / 100      AS total_company_final_cost,
      toFloat64OrZero(JSONExtractString(b.final_cost, 'cents')) / 100                    AS final_cost,
      toFloat64OrZero(JSONExtractString(b.additional_company_final_cost, 'cents')) / 100 AS additional_company_final_cost,
      toFloat64OrZero(JSONExtractString(b.dispute_company_final_cost, 'cents')) / 100    AS dispute_company_final_cost,
      toFloat64OrZero(JSONExtractString(b.amount_charged_to_company_wallet, 'cents')) / 100 AS amount_charged_to_company_wallet,
      toString(b.payment_method_cd)           AS payment_method_cd,
      ifNull(JSONExtractString(vt.name, 'es'), '') AS vt_name_es
    FROM picapmongoprod.bookings AS b FINAL
      INNER JOIN q_service_types st ON st._id = b.requested_service_type_id
      INNER JOIN picapmongoprod.countries c ON c._id = b.country_id
      LEFT JOIN picapmongoprod.companies comp ON comp._id = b.company_id
      LEFT JOIN picapmongoprod.vehicle_types vt ON vt._id = b.served_vehicle_type_id
      LEFT JOIN picapmongoprod.cities cit ON cit._id = b.city_id
    WHERE b.status_cd IN (4, 107, 108)
      AND nullIf(trim(b.relaunched_to_id), '') IS NULL
      AND st.name != 'Test'
      AND st.type = 'Picap'
      AND JSONExtractString(c.name, 'es') = 'Colombia'
      AND toDate(toTimeZone(coalesce(b.scheduled_at, b.created_at), 'America/Bogota'))
            BETWEEN toDate('%{desde}') AND toDate('%{hasta}')
      AND b.company_id IS NOT NULL AND b.company_id != ''
      %{filtro_busqueda}
    ORDER BY b.created_at
  SQL

  # Variables: %{ids} (lista de booking_id entre comillas, separada por coma)
  #
  # Mismo signo que el original: las comisiones se guardan negativas y se
  # invierten; el pago al piloto va tal cual. Nunca abs() — el signo es lo que
  # separa el cobro de su reembolso.
  Q_RENT_CORP_WAT = <<~'SQL'
    SELECT
      booking_id,
      SUM(if(_type = 'WalletAccountTransactionCommissionDriverPayment',  -toFloat64OrZero(JSONExtractString(amount, 'cents')) / 100, 0)) AS driver,
      SUM(if(_type = 'WalletAccountTransactionCommissionCompanyPayment', -toFloat64OrZero(JSONExtractString(amount, 'cents')) / 100, 0)) AS company,
      SUM(if(_type = 'WalletAccountTransactionBookingDriverPayment',      toFloat64OrZero(JSONExtractString(amount, 'cents')) / 100, 0)) AS booking_driver_payment
    FROM picapmongoprod.wallet_account_transactions FINAL
    WHERE _type IN (
        'WalletAccountTransactionCommissionDriverPayment',
        'WalletAccountTransactionCommissionCompanyPayment',
        'WalletAccountTransactionBookingDriverPayment')
      AND booking_id IN (%{ids})
    GROUP BY booking_id
  SQL

  # Variables: %{ids} (passenger_id ∪ driver_id ∪ commercial_manager_id)
  Q_RENT_CORP_PASAJEROS = <<~'SQL'
    SELECT
      _id,
      ifNull(name, '')               AS name,
      ifNull(document_type, '')      AS document_type,
      ifNull(cod_identification, '') AS cod_identification
    FROM picapmongoprod.passengers_w_data FINAL
    WHERE _id IN (%{ids})
  SQL

  # = query2.sql, acotada a las compañías del informe. Variables: %{ids}
  Q_RENT_CORP_CUPO = <<~'SQL'
    SELECT
      _id,
      ifNull(name, '') AS name,
      CASE
        WHEN JSONExtractString(max_wallet_negative, 'cents') != ''
          THEN toFloat64OrZero(JSONExtractString(max_wallet_negative, 'cents')) / 100
        ELSE toFloat64OrZero(max_wallet_negative)
      END AS max_wallet_negative_dollars
    FROM picapmongoprod.companies FINAL
    WHERE _id IN (%{ids})
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # PAGOS Y PROVISIONES CLAIMS — provisiones, reclamaciones y PQR por booking.
  #
  # Query fuente del área (Query_Reclamaciones_pagos.sql). Un booking entra al
  # reporte si tiene CUALQUIERA de estas cuatro puertas dentro de su ventana:
  #   provisión (bookings.provisioned), reclamación (booking_claims), PQR (pqrs)
  #   o pago de ayuda voluntaria (dataset_ayuda_voluntaria).
  #
  # Las ventanas son SEPARADAS e independientes entre sí (la de claims/PQR suele
  # ser más vieja que la de provisiones). Estado reclamación, valor declarado,
  # observaciones y demás salen del propio SELECT final (dato por dato).
  #
  # CTEs:
  #   base → bookings con provisión + booking_claims + pqrs + ayuda voluntaria
  #          (una fila por booking, fecha_ref = min() de los eventos)
  #   prov → bookings: company_id, valor y moneda de la provisión, fecha, flag
  #   cmp  → companies: nombre y NIT (NIT vive en tax_id; fiscal_number queda de
  #          respaldo por si en algún país la carga fue al revés)
  #   pkg  → packages: valor declarado
  #   clm  → booking_claims: estado de reclamación (status_cd) + comentario
  #   pqr  → pqrs: ticket web, adjunto, type_of_request_cd
  #   dic  → pqrs + dataset_booking_pqrs: label del tipo de solicitud
  #   dpq  → dataset_booking_pqrs: tipo y estado de la solicitud
  #   dbc  → dataset_booking_claims: motivo de tipificación (= Asunto PQR)
  #   pay  → dataset_ayuda_voluntaria: valor pagado, reversos, agente
  #
  # El wrapper exterior engancha bookings / passengers / passengers_w_data al
  # booking final para exponer las columnas de búsqueda del módulo:
  #   ID usuario, Nombre usuario, Documento, Correo electronico, Telefono e
  #   ID compañía (búsqueda por ID_compañía). `total_filas` = count() OVER ().
  #
  # Variables:
  #   %{f_desde_prov}  / %{f_hasta_prov}   ventana de provisiones (bookings)
  #   %{f_desde_claims}/ %{f_hasta_claims} ventana de booking_claims y pqrs
  #   %{f_desde_ayuda} / %{f_hasta_ayuda}  ventana de dataset_ayuda_voluntaria
  #   %{filtros}   condiciones AND del wrapper (búsqueda + filtros; '' si nada)
  #   %{orden}     cláusula ORDER BY completa ('' para sin orden)
  #   %{limite}    tope de filas (entero)
  #
  # La columna `Provisionada` distingue 'SI' (provisionada dentro de la ventana
  # %{f_desde_prov}..%{f_hasta_prov}) de 'SI (provisionada en otro mes)'.
  # Meses que TIENEN pagos de ayuda voluntaria. Alimenta el selector "Mes de
  # pago" del módulo Pagos y Provisiones Claims: la lista no puede salir del
  # resultado en pantalla, porque ese resultado ya viene recortado por la
  # ventana de provisiones y entonces solo ofrecería el mes que ya se está
  # viendo. Son ~41 meses (desde 2023-05) sobre una tabla chica.
  Q_PPC_MESES_PAGO = <<~'SQL'
    SELECT formatDateTime(fecha, '%Y-%m') AS mes,
           uniqExact(id_booking)          AS bookings
    FROM picapmongoprod.dataset_ayuda_voluntaria
    WHERE fecha >= toDate('2022-01-01') AND fecha <= today()
    GROUP BY mes
    ORDER BY mes DESC
  SQL

  Q_PAGOS_PROVISIONES_CLAIMS = <<~'SQL'
    SELECT *,
           count() OVER () AS total_filas
    FROM (
        SELECT go.*,
               ifNull(toString(bk.passenger_id), '')                     AS `ID usuario`,
               ifNull(pas.name, '')                                      AS `Nombre usuario`,
               ifNull(pwd.cod_identification, '')                        AS `Documento`,
               ifNull(pwd.txt_email, '')                                 AS `Correo electronico`,
               ifNull(pwd.txt_phone, '')                                 AS `Telefono`,
               if(ifNull(toString(bk.company_id), '') = '', '', toString(bk.company_id)) AS `ID compañía`
        FROM (
        WITH base AS (
            SELECT bkid     AS booking_id,
                   min(f)   AS fecha_ref
            FROM (
                SELECT _id                  AS bkid, provisioned_at AS f
                FROM picapmongoprod.bookings
                WHERE provisioned = 'true'
                  AND provisioned_at >= toDateTime('%{f_desde_prov} 00:00:00','America/Bogota') AND provisioned_at < toDateTime('%{f_hasta_prov} 00:00:00','America/Bogota')
                UNION ALL
                SELECT ifNull(booking_id,''), created_at
                FROM picapmongoprod.booking_claims
                WHERE created_at >= toDateTime('%{f_desde_claims} 00:00:00','America/Bogota') AND created_at < toDateTime('%{f_hasta_claims} 00:00:00','America/Bogota')
                UNION ALL
                SELECT ifNull(booking_id,''), created_at
                FROM picapmongoprod.pqrs
                WHERE created_at >= toDateTime('%{f_desde_claims} 00:00:00','America/Bogota') AND created_at < toDateTime('%{f_hasta_claims} 00:00:00','America/Bogota')
                UNION ALL
                SELECT ifNull(id_booking,''), toDateTime(fecha)
                FROM picapmongoprod.dataset_ayuda_voluntaria
                WHERE fecha >= toDate(toDateTime('%{f_desde_ayuda} 00:00:00','America/Bogota'))
                  AND fecha <  toDate(toDateTime('%{f_hasta_ayuda} 00:00:00','America/Bogota'))
            )
            WHERE bkid != ''
            GROUP BY bkid
        ),
        prov AS (
            SELECT _id AS booking_id,
                   argMax(company_id, _sdc_batched_at) AS company_id,
                   argMax(JSONExtractFloat(ifNull(provisioned_amount,'{}'),'cents'), _sdc_batched_at) / 100 AS prov_valor,
                   argMax(JSONExtractString(ifNull(provisioned_amount,'{}'),'currency_iso'), _sdc_batched_at) AS moneda,
                   max(provisioned_at) AS prov_at,
                   max(provisioned)    AS provisionado
            FROM picapmongoprod.bookings
            WHERE _id IN (SELECT booking_id FROM base)
            GROUP BY _id
        ),
        cmp AS (
            SELECT _id                                                              AS company_id,
                   argMax(name, _sdc_batched_at)                                    AS name,
                   ifNull(nullIf(argMax(tax_id, _sdc_batched_at), ''),
                          ifNull(argMax(fiscal_number, _sdc_batched_at), ''))       AS nit
            FROM picapmongoprod.companies
            WHERE _id IN (SELECT company_id FROM prov WHERE ifNull(company_id,'') != '')
            GROUP BY _id
        ),
        pkg AS (
            SELECT bkid             AS booking_id,
                   sum(cents) / 100 AS valor_declarado
            FROM (
                SELECT max(booking_id)                                AS bkid,
                       max(JSONExtractFloat(declared_value,'cents'))  AS cents
                FROM picapmongoprod.packages
                WHERE booking_id IN (SELECT booking_id FROM base)
                GROUP BY _id
            )
            GROUP BY bkid
        ),
        clm AS (
            SELECT bkid                       AS booking_id,
                   max(declarado)             AS declarado_claim,
                   ifNull(max(st_max), -9999) AS status_cd,
                   ifNull(min(st_min), -9999) AS status_cd_min,
                   max(st_max) IS NULL        AS sin_estado,
                   argMax(cmt, cat)           AS comentario
            FROM (
                SELECT max(booking_id)                                       AS bkid,
                       max(JSONExtractFloat(amount_declared,'cents')) / 100  AS declarado,
                       max(status_cd)                                        AS st_max,
                       min(status_cd)                                        AS st_min,
                       max(created_at)                                       AS cat,
                       replaceRegexpAll(ifNull(max(comment),''), '[\t\r\n]+', ' ') AS cmt
                FROM picapmongoprod.booking_claims
                WHERE booking_id IN (SELECT booking_id FROM base)
                GROUP BY _id
            )
            GROUP BY bkid
        ),
        pqr AS (
            SELECT bkid                  AS booking_id,
                   argMax(tkt, cat)      AS ticket_number,
                   argMax(adjunto, cat)  AS adjunto,
                   argMax(trc, cat)      AS type_cd,
                   max(cat)              AS fecha_pqr
            FROM (
                SELECT max(booking_id)    AS bkid,
                       max(ticket_number) AS tkt,
                       max(created_at)    AS cat,
                       replaceRegexpAll(ifNull(max(complaint_letter),''),'[\t\r\n]+', ' ') AS adjunto,
                       ifNull(max(type_of_request_cd), '')                                  AS trc
                FROM picapmongoprod.pqrs
                WHERE booking_id IN (SELECT booking_id FROM base)
                GROUP BY _id
            )
            GROUP BY bkid
        ),
        dic AS (
            SELECT cd, argMax(tipo, n) AS nombre
            FROM (
                SELECT cd, tipo, count() AS n
                FROM (
                    SELECT q.trc AS cd, d.tipo AS tipo
                    FROM (
                        SELECT _id                            AS pid,
                               ifNull(type_of_request_cd,'')  AS trc
                        FROM picapmongoprod.pqrs
                        WHERE booking_id IN (SELECT booking_id FROM base)
                    ) AS q
                    INNER JOIN (
                        SELECT pqrs_id        AS pid,
                               tipo_solicitud AS tipo
                        FROM picapmongoprod.dataset_booking_pqrs
                        WHERE booking_id IN (SELECT booking_id FROM base)
                    ) AS d ON d.pid = q.pid
                )
                GROUP BY cd, tipo
            )
            GROUP BY cd
        ),
        dpq AS (
            SELECT bkid                          AS booking_id,
                   argMax(tipo, fpqr)            AS tipo_solicitud,
                   argMax(est, fpqr)             AS estado_pqr
            FROM (
                SELECT ifNull(booking_id,'')     AS bkid,
                       tipo_solicitud            AS tipo,
                       ifNull(ultimo_estado,'')  AS est,
                       fecha_pqr                 AS fpqr
                FROM picapmongoprod.dataset_booking_pqrs
                WHERE booking_id IN (SELECT booking_id FROM base)
            )
            GROUP BY bkid
        ),
        dbc AS (
            SELECT bkid                     AS booking_id,
                   argMax(motivo, fg)       AS motivo_tipificacion
            FROM (
                SELECT booking_id              AS bkid,
                       motivo_tipificacion     AS motivo,
                       fecha_gestion           AS fg
                FROM picapmongoprod.dataset_booking_claims
                WHERE booking_id IN (SELECT booking_id FROM base)
            )
            GROUP BY bkid
        ),
        pay AS (
            SELECT booking_id,
                   sumIf(monto, monto > 0)                AS valor_pagado_bruto,
                   sum(monto)                             AS valor_pagado_neto,
                   countIf(monto < 0)                     AS reversos,
                   maxIf(fecha, monto > 0)                AS fecha_pago,
                   argMaxIf(agent_name, fecha, monto > 0) AS agente_ultimo_abono
            FROM (
                SELECT ifNull(id_booking,'')         AS booking_id,
                       ifNull(monto_transaction, 0)  AS monto,
                       ifNull(agent_name,'')         AS agent_name,
                       fecha
                FROM picapmongoprod.dataset_ayuda_voluntaria
                WHERE id_booking IN (SELECT booking_id FROM base)
            )
            GROUP BY booking_id
        )
        SELECT
            b.booking_id                                                             AS `ID booking`,
            formatDateTime(toTimeZone(b.fecha_ref,'America/Bogota'),'%Y-%m')          AS `Mes`,
            formatDateTime(toTimeZone(b.fecha_ref,'America/Bogota'),'%Y-%m-%d')       AS `Fecha referencia`,
            ifNull(pqr.ticket_number,'')                                             AS `Ticket PQR web`,
            if(ifNull(pqr.ticket_number,'') = '', 'Sin ticket', 'Con ticket')         AS `Tiene ticket`,
            if(ifNull(pqr.booking_id,'') = '', '',
               formatDateTime(toTimeZone(pqr.fecha_pqr,'America/Bogota'),'%Y-%m-%d')) AS `Fecha PQR`,
            ifNull(dbc.motivo_tipificacion,'')                                       AS `Asunto PQR`,
            multiIf(ifNull(dpq.tipo_solicitud,'') != '', dpq.tipo_solicitud,
                    ifNull(dic.nombre,'')        != '', dic.nombre,
                    '')                                                              AS `Descripcion del ticket`,
            substring(ifNull(cl.comentario,''), 1, 800)                              AS `Gestion del agente`,
            ifNull(dpq.estado_pqr,'')                                                AS `Estado PQR`,
            ifNull(pqr.adjunto,'')                                                   AS `Adjunto PQR`,
            if(ifNull(p.company_id,'') = '', '(sin empresa - usuario particular)',
               if(ifNull(cmp.name,'') = '', '(empresa no encontrada)', cmp.name))     AS `Empresa`,
            multiIf(ifNull(p.company_id,'') = '', '',
                    ifNull(cmp.company_id,'') = '', '',
                    ifNull(cmp.nit,'')        = '', '(sin NIT registrado)',
                    cmp.nit)                                                          AS `NIT empresa`,
            multiIf(ifNull(p.provisionado,'') != 'true',                      'NO',
                    p.prov_at >= toDateTime('%{f_desde_prov} 00:00:00','America/Bogota') AND p.prov_at < toDateTime('%{f_hasta_prov} 00:00:00','America/Bogota'), 'SI',
                    'SI (provisionada en otro mes)')                                  AS `Provisionada`,
            ifNull(formatDateTime(toTimeZone(p.prov_at,'America/Bogota'),'%Y-%m-%d %H:%i'), '') AS `Fecha de provision`,
            toDecimal64(if(ifNull(pk.booking_id,'') != '', pk.valor_declarado,
                           cl.declarado_claim), 2)                                    AS `Valor declarado`,
            if(ifNull(p.provisionado,'') = 'true', toDecimal64(p.prov_valor, 2), NULL) AS `Valor provisionado`,
            toDecimal64(ifNull(pay.valor_pagado_neto, 0), 2)                          AS `Valor pagado`,
            ifNull(formatDateTime(pay.fecha_pago,'%Y-%m-%d'), '')                     AS `Fecha de pago`,
            ifNull(pay.agente_ultimo_abono,'')                                        AS `Agente que pago`,
            p.moneda                                                                  AS `Moneda`,
            multiIf(ifNull(cl.booking_id,'') = '', 'Sin reclamacion',
                    cl.sin_estado = 1,             'Reclamacion sin estado',
                    cl.status_cd_min < 0,          concat('Rechazada (', toString(cl.status_cd_min), ')'),
                    cl.status_cd = 0,              'Abierta',
                    cl.status_cd = 1,              'Cerrada',
                    cl.status_cd = 2,              'Anulada (creada por error)',
                    concat('Estado sin catalogar (', toString(cl.status_cd), ')'))     AS `Estado reclamacion`,
            if(ifNull(pay.reversos, 0) = 0, '',
               concat('Abono de ', toString(toDecimal64(pay.valor_pagado_bruto, 2)),
                      ' reversado en el sistema (',
                      splitByChar(' ', ifNull(pay.agente_ultimo_abono,''))[1], ', ',
                      ifNull(formatDateTime(pay.fecha_pago,'%Y-%m-%d'), 's/f'), ')')) AS `Observaciones`
        FROM base b
        LEFT JOIN prov p   ON p.booking_id   = b.booking_id
        LEFT JOIN cmp     ON cmp.company_id = p.company_id
        LEFT JOIN pkg pk  ON pk.booking_id  = b.booking_id
        LEFT JOIN clm cl  ON cl.booking_id  = b.booking_id
        LEFT JOIN pqr     ON pqr.booking_id = b.booking_id
        LEFT JOIN dpq     ON dpq.booking_id  = b.booking_id
        LEFT JOIN dic     ON dic.cd         = pqr.type_cd
        LEFT JOIN dbc     ON dbc.booking_id  = b.booking_id
        LEFT JOIN pay     ON pay.booking_id  = b.booking_id
        ) go
        LEFT JOIN picapmongoprod.bookings bk ON bk._id = go.`ID booking`
        LEFT JOIN picapmongoprod.passengers pas ON pas._id = toString(bk.passenger_id)
        LEFT JOIN picapmongoprod.passengers_w_data pwd ON pwd._id = pas._id
    ) t
    WHERE 1 = 1
      %{filtros}
    %{orden}
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # v3.3.169: CREACIÓN DE DINERO — transacciones de billetera creadas desde
  # Trump (`from_trump = 'true'`): plata que entró o salió de una billetera por
  # una acción manual del panel interno, no por un movimiento del negocio.
  #
  # Es la consulta que Monitoreo venía corriendo a mano (row_number por _id +
  # join a wallet_accounts y passengers), enriquecida con lo que hace falta
  # para buscar y alertar: documento / celular / correo (passengers_w_data —
  # en passengers vienen con relleno 9999999999 / Passenger@picap.co), el IMEI
  # de la última sesión, tipo de usuario, moneda y país.
  #
  # Dedup por _id con argMax(_sdc_batched_at): la réplica guarda una fila por
  # versión del documento y `created_at` NO cambia entre versiones, así que un
  # ROW_NUMBER ordenado por created_at desempata al azar.
  #
  # El valor conserva el SIGNO (cents/100): nunca abs(). Una reversión desde
  # Trump entra con el mismo _type y cents negativo.
  #
  # El país sale de la moneda de la transacción (o de la billetera si la tx no
  # la trae), como en Alerta Saldos: passengers.g_country mezcla ISO con
  # nombres en español y tiene ~1,1M vacíos. Se devuelve igual en
  # `pais_perfil` por si sirve de referencia.
  #
  # Variables: %{filtro_fecha} (sobre wat.created_at, hora Bogotá),
  #            %{filtros} (AND … sobre las columnas ya armadas), %{limite}
  # ════════════════════════════════════════════════════════════════════════
  Q_CREACION_DINERO = <<~'SQL'
    WITH
        tx AS (
            SELECT
                _id                                                                        AS tx_id,
                argMax(created_at, _sdc_batched_at)                                        AS v_created_at,
                argMax(ifNull(toString(account_id), ''), _sdc_batched_at)                  AS account_id,
                argMax(ifNull(_type, ''), _sdc_batched_at)                                 AS tipo_tx,
                argMax(ifNull(toString(transaction_restored), ''), _sdc_batched_at)        AS transaction_restored,
                argMax(ifNull(toString(from_trump), ''), _sdc_batched_at)                  AS v_from_trump,
                argMax(ifNull(description, ''), _sdc_batched_at)                           AS descripcion,
                argMax(toFloat64OrZero(JSONExtractString(amount, 'cents')) / 100,
                       _sdc_batched_at)                                                    AS valor_tx,
                argMax(ifNull(JSONExtractString(amount, 'currency_iso'), ''), _sdc_batched_at) AS moneda_tx
            FROM picapmongoprod.wallet_account_transactions
            WHERE lower(ifNull(toString(from_trump), '')) = 'true'
              %{filtro_fecha}
            GROUP BY _id
        ),
        billeteras AS (
            SELECT
                _id                                                    AS account_id,
                ifNull(toString(passenger_id), '')                     AS passenger_id,
                ifNull(toString(company_id), '')                       AS company_id,
                type_cd                                                AS type_cd,
                if(notEmpty(JSONExtractString(balance, 'currency_iso')),
                   JSONExtractString(balance, 'currency_iso'),
                   ifNull(default_money_iso, ''))                      AS moneda
            FROM picapmongoprod.wallet_accounts FINAL
            WHERE _id IN (SELECT account_id FROM tx)
        ),
        personas AS (
            SELECT
                _id,
                argMax(trim(concat(ifNull(name, ''),
                       if(notEmpty(ifNull(last_name, '')), concat(' ', last_name), ''))),
                       _sdc_batched_at)                                AS nombre,
                argMax(ifNull(driver_enrollment_status_cd, -1), _sdc_batched_at) AS enrollment,
                argMax(ifNull(g_country, ''), _sdc_batched_at)         AS pais_perfil
            FROM picapmongoprod.passengers
            WHERE _id IN (SELECT passenger_id FROM billeteras WHERE passenger_id != '')
            GROUP BY _id
        ),
        datos AS (
            SELECT
                _id,
                ifNull(toString(cod_identification), '')               AS documento,
                ifNull(toString(txt_phone), '')                        AS telefono,
                ifNull(toString(txt_email), '')                        AS email
            FROM picapmongoprod.passengers_w_data FINAL
            WHERE _id IN (SELECT passenger_id FROM billeteras WHERE passenger_id != '')
        ),
        sesiones AS (
            SELECT
                passenger_id,
                argMax(ifNull(toString(imei), ''), created_at)         AS imei
            FROM picapmongoprod.sessions
            WHERE passenger_id IN (SELECT passenger_id FROM billeteras WHERE passenger_id != '')
            GROUP BY passenger_id
        ),
        companias AS (
            SELECT _id, ifNull(name, '') AS nombre
            FROM picapmongoprod.companies FINAL
            WHERE _id IN (SELECT company_id FROM billeteras WHERE company_id != '')
        ),
        armado AS (
            SELECT
                t.v_created_at                                                       AS ts,
                formatDateTime(toTimeZone(t.v_created_at, 'America/Bogota'), '%d/%m/%Y %H:%i:%S') AS fecha,
                toString(toDate(toTimeZone(t.v_created_at, 'America/Bogota')))       AS fecha_iso,
                t.tx_id                                                              AS tx_id,
                t.account_id                                                         AS account_id,
                b.passenger_id                                                       AS passenger_id,
                -- Sujeto de la revisión: el usuario; si la billetera es de una
                -- compañía (sin passenger_id), la billetera misma.
                if(b.passenger_id != '', b.passenger_id, t.account_id)               AS sujeto_id,
                multiIf(b.company_id != '' OR b.type_cd = 2, 'Compañía',
                        p.enrollment = 3,                    'Piloto',
                                                             'Pasajero')             AS tipo_usuario,
                if(b.company_id != '',
                   if(notEmpty(cmp.nombre), cmp.nombre, 'Sin nombre'),
                   if(notEmpty(p.nombre),   p.nombre,   'Sin nombre'))               AS nombre,
                ifNull(d.documento, '')                                              AS documento,
                ifNull(d.telefono, '')                                               AS telefono,
                ifNull(d.email, '')                                                  AS email,
                ifNull(s.imei, '')                                                   AS imei,
                if(notEmpty(t.moneda_tx), t.moneda_tx, ifNull(b.moneda, ''))         AS moneda,
                ifNull(p.pais_perfil, '')                                            AS pais_perfil,
                t.tipo_tx                                                            AS tipo_tx,
                t.transaction_restored                                               AS transaction_restored,
                t.v_from_trump                                                       AS from_trump,
                t.descripcion                                                        AS descripcion,
                round(t.valor_tx, 2)                                                 AS valor_tx
            FROM tx AS t
            LEFT JOIN billeteras AS b   ON b.account_id  = t.account_id
            LEFT JOIN personas   AS p   ON p._id         = b.passenger_id
            LEFT JOIN datos      AS d   ON d._id         = b.passenger_id
            LEFT JOIN sesiones   AS s   ON s.passenger_id = b.passenger_id
            LEFT JOIN companias  AS cmp ON cmp._id       = b.company_id
        ),
        con_pais AS (
            SELECT
                *,
                multiIf(
                    moneda = 'COP', 'Colombia',
                    moneda = 'MXN', 'México',
                    moneda = 'NIO', 'Nicaragua',
                    moneda = 'GTQ', 'Guatemala',
                    moneda = 'PEN', 'Perú',
                    moneda = 'BRL', 'Brasil',
                    moneda = 'ARS', 'Argentina',
                    moneda = 'CLP', 'Chile',
                    moneda = 'PYG', 'Paraguay',
                    moneda = 'UYU', 'Uruguay',
                    moneda = 'BOB', 'Bolivia',
                    moneda = 'CRC', 'Costa Rica',
                    moneda = 'DOP', 'República Dominicana',
                    moneda = 'HNL', 'Honduras',
                    moneda = 'SVC', 'El Salvador',
                    moneda = 'USD', 'Ecuador / USD',
                    'Sin identificar'
                ) AS pais
            FROM armado
        )
    SELECT
        fecha, fecha_iso, tx_id, account_id, passenger_id, sujeto_id, tipo_usuario, nombre,
        documento, telefono, email, imei, moneda, pais, pais_perfil,
        tipo_tx, transaction_restored, from_trump, descripcion, valor_tx,
        count() OVER () AS total_filas
    FROM con_pais
    WHERE 1 = 1
      %{filtros}
    ORDER BY ts DESC, tx_id
    LIMIT %{limite}
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # CREACIÓN DE DINERO — tendencia mensual (gráfico "Tendencia de valor").
  # Mismo universo y mismo dedup que Q_CREACION_DINERO (from_trump = 'true',
  # argMax por _sdc_batched_at, moneda de la tx o de la billetera), pero
  # agregado por mes (hora Bogotá) y moneda. El valor NO se convierte: cada
  # moneda es su propia serie. Créditos y débitos van por separado.
  #
  # Variables: %{filtro_fecha} (sobre wat.created_at, hora Bogotá)
  # ════════════════════════════════════════════════════════════════════════
  Q_CREACION_DINERO_HISTORICO = <<~'SQL'
    WITH
        tx AS (
            SELECT
                _id                                                                        AS tx_id,
                argMax(created_at, _sdc_batched_at)                                        AS v_created_at,
                argMax(ifNull(toString(account_id), ''), _sdc_batched_at)                  AS account_id,
                argMax(toFloat64OrZero(JSONExtractString(amount, 'cents')) / 100,
                       _sdc_batched_at)                                                    AS valor_tx,
                argMax(ifNull(JSONExtractString(amount, 'currency_iso'), ''), _sdc_batched_at) AS moneda_tx
            FROM picapmongoprod.wallet_account_transactions
            WHERE lower(ifNull(toString(from_trump), '')) = 'true'
              %{filtro_fecha}
            GROUP BY _id
        ),
        billeteras AS (
            SELECT
                _id                                                    AS account_id,
                if(notEmpty(JSONExtractString(balance, 'currency_iso')),
                   JSONExtractString(balance, 'currency_iso'),
                   ifNull(default_money_iso, ''))                      AS moneda
            FROM picapmongoprod.wallet_accounts FINAL
            WHERE _id IN (SELECT account_id FROM tx)
        )
    SELECT
        formatDateTime(toTimeZone(t.v_created_at, 'America/Bogota'), '%Y-%m') AS mes,
        if(notEmpty(t.moneda_tx), t.moneda_tx, ifNull(b.moneda, ''))         AS moneda,
        round(sumIf(t.valor_tx, t.valor_tx > 0), 2)                          AS creado,
        round(sumIf(t.valor_tx, t.valor_tx < 0), 2)                          AS debitado,
        count()                                                              AS cantidad
    FROM tx AS t
    LEFT JOIN billeteras AS b ON b.account_id = t.account_id
    GROUP BY mes, moneda
    ORDER BY mes, moneda
  SQL

  # ════════════════════════════════════════════════════════════════════════
  # Saldos Picash — Confirmaciones de Saldos (Informes → Saldos Picash)
  # ════════════════════════════════════════════════════════════════════════
  #
  # Query del proceso manual "SALDOS-01-31 <MES>.xlsx" con estos cambios, todos
  # medidos contra el Excel oficial de agosto 2026 (ver SaldosPicashService):
  #   1. Periodo parametrizado (%{desde} / %{hasta}, fechas locales Bogotá).
  #   2. Columna `origen` ('passenger' | 'company'): camino de la billetera. El
  #      Excel marca TYPE_USER = Company por dueño de la billetera, no por type_cd.
  #   3. Tipo de servicio leído de name['es']: desde sep-2026 name['en'] viene en
  #      inglés ('Picap Bike', 'Auction'…) y la query original dejaba ~84 % en 'Other'.
  #   4. Regla del oficial (96 % de coincidencia vs 86,9 % de la query literal):
  #      Mensajería se nombra 'Delivery' (así estaba name['en'] al 4-sep: solo
  #      cuenta como Pibox en el rol conductor), todo lo que no es Pibox es Rent,
  #      y el usuario sin servicios completados queda Rent (esto último en Ruby).
  Q_SALDOS_PICASH = <<~'SQL'
    WITH
    q_filtered_wallet_account_transactions AS (
      SELECT
        wat._id,
        wat._type,
        wat.created_at,
        wat.account_id,
        wat.amount,
        wat.amount_after_transaction
      FROM (SELECT * FROM picapmongoprod.wallet_account_transactions FINAL) wat
      WHERE toDate(toTimeZone(wat.created_at, 'America/Bogota'))
      BETWEEN toDate('%{desde}') AND toDate('%{hasta}')
    ),

    q_distinct_wallet_account_transactions AS (
      SELECT DISTINCT
        wat.account_id
      FROM q_filtered_wallet_account_transactions wat
    ),

    -- SALDO_ACTUAL = saldo AL CIERRE del mes (último día 23:59:59 hora Bogotá), sin importar el día en que se
    -- genere el corte: balance de hoy menos lo que se movió después del cierre. amount va con signo (nunca abs).
    -- Dedup por _id: la tabla guarda una fila por versión del documento.
    q_movimientos_post_cierre AS (
      SELECT
        cuenta AS account_id,
        sum(cents) / 100 AS movido
      FROM (
        SELECT
          wat._id,
          any(wat.account_id) AS cuenta,
          toFloat64OrZero(JSONExtractString(any(wat.amount), 'cents')) AS cents
        FROM picapmongoprod.wallet_account_transactions wat
        WHERE wat.created_at > toDateTime('%{hasta} 23:59:59', 'America/Bogota')
        GROUP BY wat._id
      )
      GROUP BY cuenta
    ),

    q_filtered_wallet_accounts AS (
      SELECT
        wa._id,
        wa.type_cd,
        wa.passenger_id,
        wa.company_id,
        wa.balance
      FROM (SELECT * FROM picapmongoprod.wallet_accounts FINAL) wa
      INNER JOIN q_distinct_wallet_account_transactions wat
        ON wat.account_id = wa._id
    ),

    q_passenger_ids_for_filtering AS (
      SELECT DISTINCT
        wa.passenger_id AS passenger_id
      FROM q_filtered_wallet_accounts wa
      WHERE nullIf(trim(toString(wa.passenger_id)), '') IS NOT NULL
      UNION DISTINCT
      SELECT DISTINCT
        wa.company_id AS passenger_id
      FROM q_filtered_wallet_accounts wa
      WHERE nullIf(trim(toString(wa.company_id)), '') IS NOT NULL
    ),
    -- Filtrar passengers por IDs únicos (más eficiente)
    q_filtered_passengers AS (
      SELECT
        p._id,
        p.name,
        p.company_id,
        p.is_admin
      FROM (SELECT * FROM picapmongoprod.passengers FINAL) p
      INNER JOIN q_passenger_ids_for_filtering pids
        ON p._id = pids.passenger_id
    ),
    -- Filtrar passengers por company_id (para el caso de wallet_accounts con solo company_id)
    q_company_ids_for_filtering AS (
      SELECT DISTINCT
        wa.company_id AS company_id
      FROM q_filtered_wallet_accounts wa
      WHERE nullIf(trim(toString(wa.passenger_id)), '') IS NULL
        AND nullIf(trim(toString(wa.company_id)), '') IS NOT NULL
    ),
    q_filtered_passengers_by_company AS (
      SELECT
        p._id,
        p.name,
        p.company_id,
        p.is_admin
      FROM (SELECT * FROM picapmongoprod.passengers FINAL) p
      INNER JOIN q_company_ids_for_filtering cids
        ON p.company_id = cids.company_id
    ),
    -- Filtrar companies por passengers filtrados
    q_filtered_companies AS (
      SELECT DISTINCT
        com._id,
        com.name,
        pa._id AS id_passenger,
        pa.name AS name_passenger
      FROM (SELECT * FROM picapmongoprod.companies FINAL) com
      INNER JOIN q_company_ids_for_filtering p
        ON com._id = p.company_id
      LEFT JOIN (SELECT * FROM picapmongoprod.passengers FINAL) pa
        ON p.company_id = pa.company_id
    ),
    -- Pre-filtrar la última transacción por account_id usando argMax (más eficiente que row_number)
    q_last_transaction_per_account AS (
      SELECT
        account_id,
        argMax(_id, created_at) AS transaction_id,
        argMax(_type, created_at) AS transaction_type,
        argMax(amount, created_at) AS amount,
        argMax(amount_after_transaction, created_at) AS amount_after_transaction
      FROM q_filtered_wallet_account_transactions
      GROUP BY account_id
    ),
    -- Obtener created_at de la última transacción (separado para evitar conflictos)
    q_last_transaction_dates AS (
      SELECT
        account_id,
        max(created_at) AS created_at
      FROM q_filtered_wallet_account_transactions
      GROUP BY account_id
    ),

    q_usuario_by_passenger_raw AS (
      SELECT
        p.name AS name,
        com.name AS company_name,
        com._id AS id_company,
        lt.transaction_type,
        lt.transaction_id,
        caseWithExpression(
          wa.type_cd,
          0, 'Picash_standart',
          1, 'Picash_Promo',
          'Picash_Company'
        ) AS picash_type,
        toFloat64OrZero(JSONExtractString(lt.amount, 'cents')) / 100 AS last_transaction,
        toFloat64OrZero(JSONExtractString(lt.amount_after_transaction, 'cents')) / 100 AS amount_wallet,
        round(toFloat64OrZero(JSONExtractString(wa.balance, 'cents')) / 100 - ifNull(mpc.movido, 0), 2) AS currently_wallet,
        JSONExtractString(wa.balance, 'currency_iso') AS currency,
        p._id AS user_id,
        formatDateTime(toTimeZone(ltd.created_at, 'America/Bogota'), '%Y-%m-%d %H:%i') AS fecha,
        p.is_admin AS empleado,
        'passenger' AS origen,  -- [TRAZABILIDAD] camino de la billetera
        row_number() OVER (PARTITION BY lt.transaction_id ORDER BY p._id) AS rn
      FROM q_last_transaction_per_account lt
      INNER JOIN q_last_transaction_dates ltd
        ON ltd.account_id = lt.account_id
      INNER JOIN q_filtered_wallet_accounts wa
        ON wa._id = lt.account_id
      LEFT JOIN q_movimientos_post_cierre mpc
        ON mpc.account_id = lt.account_id
      INNER JOIN q_filtered_passengers p
        ON p._id = wa.passenger_id
      LEFT JOIN q_filtered_companies com
        ON com._id = p.company_id
      WHERE nullIf(trim(toString(wa.passenger_id)), '') IS NOT NULL
    ),
    q_usuario_by_passenger AS (
      SELECT
        name,
        company_name,
        id_company,
        transaction_type,
        transaction_id,
        picash_type,
        last_transaction,
        amount_wallet,
        currently_wallet,
        currency,
        user_id,
        fecha,
        empleado,
        origen
      FROM q_usuario_by_passenger_raw
      WHERE rn = 1
    ),
    q_usuario_by_company_raw AS (
      SELECT
        com.name_passenger AS name,
        com.name AS company_name,
        com._id AS id_company,
        lt.transaction_type,
        lt.transaction_id,
        caseWithExpression(
          wa.type_cd,
          0, 'Picash_standart',
          1, 'Picash_Promo',
          'Picash_Company'
        ) AS picash_type,
        toFloat64OrZero(JSONExtractString(lt.amount, 'cents')) / 100 AS last_transaction,
        toFloat64OrZero(JSONExtractString(lt.amount_after_transaction, 'cents')) / 100 AS amount_wallet,
        round(toFloat64OrZero(JSONExtractString(wa.balance, 'cents')) / 100 - ifNull(mpc.movido, 0), 2) AS currently_wallet,
        JSONExtractString(wa.balance, 'currency_iso') AS currency,
        com.id_passenger AS user_id,
        formatDateTime(toTimeZone(ltd.created_at, 'America/Bogota'), '%Y-%m-%d %H:%i') AS fecha,
        null AS empleado,
        'company' AS origen,  -- [TRAZABILIDAD] camino de la billetera
        row_number() OVER (PARTITION BY lt.transaction_id ORDER BY ifNull(com.id_passenger, '')) AS rn
      FROM q_last_transaction_per_account lt
      INNER JOIN q_last_transaction_dates ltd
        ON ltd.account_id = lt.account_id
      INNER JOIN q_filtered_wallet_accounts wa
        ON wa._id = lt.account_id
      LEFT JOIN q_movimientos_post_cierre mpc
        ON mpc.account_id = lt.account_id
      INNER JOIN q_company_ids_for_filtering p
        ON p.company_id = wa.company_id
      INNER JOIN q_filtered_companies com
        ON com._id = p.company_id
      WHERE nullIf(trim(toString(wa.passenger_id)), '') IS NULL
        AND nullIf(trim(toString(wa.company_id)), '') IS NOT NULL
    ),
    q_usuario_by_company AS (
      SELECT
        name,
        company_name,
        id_company,
        transaction_type,
        transaction_id,
        picash_type,
        last_transaction,
        amount_wallet,
        currently_wallet,
        currency,
        user_id,
        fecha,
        empleado,
        origen
      FROM q_usuario_by_company_raw
      WHERE rn = 1
    ),
    usuario AS (
      SELECT
        name,
        company_name,
        id_company,
        transaction_type,
        transaction_id,
        picash_type,
        last_transaction,
        amount_wallet,
        currently_wallet,
        currency,
        user_id,
        fecha,
        empleado,
        origen
      FROM q_usuario_by_passenger
      UNION DISTINCT
      SELECT
        name,
        company_name,
        id_company,
        transaction_type,
        transaction_id,
        picash_type,
        last_transaction,
        amount_wallet,
        currently_wallet,
        currency,
        user_id,
        fecha,
        empleado,
        origen
      FROM q_usuario_by_company
    ),
    -- Extraer user_ids de usuario para filtrar bookings en User_type (optimización crítica)
    q_user_ids_for_user_type AS (
      SELECT DISTINCT
        us.user_id
      FROM usuario us
      WHERE us.picash_type IN ('Picash_standart', 'Picash_Company')
    ),
    -- User_type: optimizado - filtrar bookings por user_ids de usuario ANTES de procesar
    -- Parte 1: passenger_id
    q_service_types_passenger AS (
      SELECT
        st._id,
        if(JSONExtractString(st.name, 'es') = 'Mensajería', 'Delivery', JSONExtractString(st.name, 'es')) AS name,
        multiIf(
          if(JSONExtractString(st.name, 'es') = 'Mensajería', 'Delivery', JSONExtractString(st.name, 'es')) IN ('Mensajería', 'Mensajería en bicicleta',
          'Moto favor', 'Carga', 'Carga Carry', 'Carga Moto-Vagón',
          'Carga NHR', 'Carga NPR', 'Carga NKR','Carro Mensajeria','Carga Trailer',
          'NHR Refrigerada'), 'Pibox',
          if(JSONExtractString(st.name, 'es') = 'Mensajería', 'Delivery', JSONExtractString(st.name, 'es')) IN ('Picap Moto', 'Mototaxi', 'Subasta',
          'Moto VIP', 'Moto Económica', 'Picap Carro', 'Taxi', 'Carro Subasta',
          'Carro Queen', 'Rutas', 'Espero tranqui', 'Carro sin conductor',
          'Moto sin conductor', 'Grúa Moto', 'Grúa Carro'), 'Rent',
          'Rent'  -- [REGLA OFICIAL] todo lo que no es Pibox cuenta como Rent
        ) AS type,
        b.passenger_id AS passenger_id,
        b._id AS booking
      FROM (SELECT * FROM picapmongoprod.service_types FINAL) st
      INNER JOIN (SELECT * FROM picapmongoprod.bookings FINAL) b
        ON b.requested_service_type_id = st._id
      INNER JOIN q_user_ids_for_user_type uids
        ON b.passenger_id = uids.user_id
      WHERE b.status_cd IN (4, 107, 108)
    ),
    -- Parte 2: driver_id
    q_service_types_driver AS (
      SELECT
        st._id,
        if(JSONExtractString(st.name, 'es') = 'Mensajería', 'Delivery', JSONExtractString(st.name, 'es')) AS name,
        multiIf(
          if(JSONExtractString(st.name, 'es') = 'Mensajería', 'Delivery', JSONExtractString(st.name, 'es')) IN (
            'Mensajería', 'Mensajería en bicicleta', 'Moto Favor', 'Moto favor',
            'Carga NPR', 'Carga', 'Carga NKR', 'Carga Moto-Vagón', 'Carga NHR',
            'Carga Carry', 'Pidelo', 'Grúa Moto', 'Carro Mensajeria', 'Pilife', 'Delivery'
          ), 'Pibox',
          if(JSONExtractString(st.name, 'es') = 'Mensajería', 'Delivery', JSONExtractString(st.name, 'es')) IN (
            'Moto', 'Picap Moto', 'Picap Carro', 'Mototaxi', 'Moto sin conductor',
            'Subasta', 'Taxi', 'Carro', 'Carro sin conductor', 'Moto VIP', 'Moto lite', 'bicitaxi'
          ), 'Rent',
          'Rent'  -- [REGLA OFICIAL] todo lo que no es Pibox cuenta como Rent
        ) AS type,
        b.driver_id AS passenger_id,
        b._id AS booking
      FROM (SELECT * FROM picapmongoprod.service_types FINAL) st
      INNER JOIN (SELECT * FROM picapmongoprod.bookings FINAL) b
        ON b.requested_service_type_id = st._id
      INNER JOIN q_user_ids_for_user_type uids
        ON b.driver_id = uids.user_id
      WHERE b.status_cd IN (4, 107, 108)
    ),
    -- UNION de ambas partes
    q_service_types AS (
      SELECT type, passenger_id FROM q_service_types_passenger
      UNION ALL
      SELECT type, passenger_id FROM q_service_types_driver
    ),
    -- tipo_usuario: agrupar por type y passenger_id
    tipo_usuario AS (
      SELECT
        count(type) AS count_type,
        type,
        passenger_id
      FROM q_service_types
      GROUP BY type, passenger_id
    ),
    -- User_type con QUALIFY reemplazado por subquery
    q_user_type_ranked AS (
      SELECT
        row_number() OVER (PARTITION BY passenger_id ORDER BY count_type DESC) AS sequence,
        count_type,
        type,
        passenger_id
      FROM tipo_usuario
    ),
    User_type AS (
      SELECT
        count_type,
        type,
        passenger_id
      FROM q_user_type_ranked
      WHERE sequence = 1
    ),
    -- Pre-calcular conteo de servicios por user_id (optimización crítica)
    -- Solo procesa bookings de usuarios relevantes, no toda la tabla
    q_servicios_count AS (
      SELECT
        b.driver_id AS user_id,
        count(b._id) AS servicios
      FROM (SELECT * FROM picapmongoprod.bookings FINAL) b
      INNER JOIN q_user_ids_for_user_type uids
        ON b.driver_id = uids.user_id
      GROUP BY b.driver_id
    )
    -- ⚠️ Todas las columnas llevan alias explícito. Sin alias, ClickHouse nombra
    -- `us.user_id` como "us.user_id" (sc también tiene user_id) y el portal, que
    -- lee "user_id", guardaba los 25.856 user_id VACÍOS: sin user_id no hay cruce
    -- con Tabla1 y una billetera Corporativa de $26,4 M terminó en la tabla User
    -- de agosto como Passenger (User positivos $41,0 M en vez de $17,0 M).
    SELECT
      ust.type            AS type,
      us.picash_type      AS picash_type,
      us.transaction_type AS transaction_type,
      us.transaction_id   AS transaction_id,
      us.last_transaction AS ultima_tx,
      us.amount_wallet    AS saldo,
      us.currently_wallet AS saldo_actual,
      us.currency         AS currency,
      us.user_id          AS user_id,
      us.name             AS name,
      us.company_name     AS company_name,
      us.id_company       AS id_company,
      us.fecha            AS fecha,
      ifNull(sc.servicios, 0) AS servicios,
      multiIf(
        us.picash_type = 'Picash_Company', 'Company',
        ifNull(sc.servicios, 0) = 0, 'Passenger',
        ifNull(sc.servicios, 0) > 0, 'Driver',
        'Other'
      ) AS type_user,
      us.empleado AS empleado,
      us.origen   AS origen
    FROM usuario us
    LEFT JOIN q_servicios_count sc
      ON us.user_id = sc.user_id
    LEFT JOIN User_type ust
      ON ust.passenger_id = us.user_id
    WHERE us.picash_type IN ('Picash_standart', 'Picash_Company')
    GROUP BY
      ust.type,
      us.picash_type,
      us.transaction_type,
      us.transaction_id,
      us.last_transaction,
      us.amount_wallet,
      us.currently_wallet,
      us.currency,
      us.user_id,
      us.name,
      us.company_name,
      us.id_company,
      us.fecha,
      us.empleado,
      us.origen,
      sc.servicios
  SQL
end
