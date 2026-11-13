-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Conducta Inapropiada" — LISTAS BLANCA / NEGRA materializadas.
--
-- Hoy las listas se recalculan en memoria en cada carga del módulo a partir de
--   · dashboard_conducta_inapropiada  (lo que el batch fraud_bot marcó como alerta)
--   · dashboard_conducta_revisiones   (la marca Sin/Con Novedad del analista)
-- Esta tabla las deja escritas para que se puedan consultar desde fuera del
-- portal (ClickHouse, Excel, Power BI, el score de pilotos) con TODO el
-- historial de alertas desde que el módulo se activó.
--
-- Grano: UNA FILA POR SERVICIO ALERTADO → (sujeto, día del caso, booking).
--   · el sujeto es a quien se le ATRIBUYE la alerta (subject_id + rol),
--   · el afectado es la contraparte del booking (a quién hostiga/acosa),
--   · las columnas de resumen (lista, racha, novedades, último caso) se
--     repiten en cada fila del sujeto para que un GROUP BY sea trivial.
-- Un sujeto sin bookings en la alerta queda con booking_id = ''.
--
-- Se llena / refresca con dashboard_conducta_listas_refresh.sql (INSERT…SELECT
-- idempotente: ReplacingMergeTree por (sujeto, run_date, booking_id), versión
-- generado_en). Leer siempre con FINAL.
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_conducta_listas
(
    -- ── Sujeto: a quién se le atribuye la alerta ──
    subject_type        LowCardinality(String),   -- passenger | driver | passenger_to_driver | driver_to_passenger
    subject_id          String,                   -- user_id (pasajero) o driver_id
    subject_name        String DEFAULT '',
    sujeto_rol          LowCardinality(String),   -- 'Pasajero' | 'Piloto' (quién es el acusado)
    tipo_alerta         LowCardinality(String),   -- 'Acoso a conductor' | 'Acoso a pasajero' | 'Pasajero' | 'Conductor'
    ciudad              String DEFAULT '',
    expulsado           UInt8 DEFAULT 0,          -- passengers.expelled al momento del refresh

    -- ── Lista (resumen del sujeto, repetido en cada fila) ──
    lista               LowCardinality(String),   -- 'negra' | 'blanca' | 'ambas' | 'sin_revisar'
    en_lista_blanca     UInt8,                    -- última revisión = sin_novedad
    en_lista_negra      UInt8,                    -- ≥1 revisión con_novedad
    silenciado          UInt8,                    -- racha_sin_novedad ≥ 3
    total_alertas       UInt32,                   -- días de caso reportados por el batch (histórico completo)
    total_servicios_alertados UInt32,             -- bookings distintos con alerta
    sin_novedad_total   UInt32,
    con_novedad_total   UInt32,
    racha_sin_novedad   UInt32,
    primer_caso         Date,
    ultimo_caso         Date,
    ultima_revision     LowCardinality(String),   -- resultado de la última revisión ('' si nunca)

    -- ── El caso (día de chat) ──
    run_date            Date,
    classification      LowCardinality(String),   -- PROSTITUTION_FRAUD | ABUSIVE_LANGUAGE | SAFE_USER
    clasificacion_es    LowCardinality(String),   -- 'Acoso/Sexual' | 'Lenguaje abusivo' | 'Sin novedad'
    confidence          Float32,
    reason              String DEFAULT '',

    -- ── El servicio alertado ──
    booking_id          String,                   -- '' si la alerta no trae bookings
    booking_origen      LowCardinality(String),   -- 'lista' | 'mensaje' | 'ambos': de dónde salió el booking
                                                  -- (el batch no siempre alinea suspicious_booking_ids con los
                                                  --  bookings que traen los mensajes; acá se unen las dos fuentes)
    booking_fecha       Nullable(Date),
    mensajes            String DEFAULT '',        -- JSON array (texto) de los mensajes sospechosos de ESE booking
    mensajes_caso       String DEFAULT '',        -- JSON array (texto) con TODA la evidencia del día (todos los bookings)
    afectado_id         String DEFAULT '',        -- la contraparte del booking: a quién hostiga/acosa
    afectado_rol        LowCardinality(String),   -- 'Piloto' | 'Pasajero'
    afectado_nombre     String DEFAULT '',

    -- ── Revisión del analista sobre este caso ──
    novedad             LowCardinality(String),   -- 'sin_novedad' | 'con_novedad' | 'sin_revisar'
    revisado_por        String DEFAULT '',
    revisado_en         Nullable(DateTime),
    nota                String DEFAULT '',

    generado_en         DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(generado_en)
ORDER BY (subject_type, subject_id, run_date, booking_id);
