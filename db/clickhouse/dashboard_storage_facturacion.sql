-- ════════════════════════════════════════════════════════════════════════
-- Informes → Storage → Storage SMU — facturación de almacenamiento guardada.
--
-- La calcula el portal (storage_smu.js) y la ESCRIBE al pulsar "Guardar
-- facturación". Una fila por (cliente_id, mes): volver a guardar el mismo
-- cliente y mes sobrescribe (ReplacingMergeTree por guardado_en) — leer
-- siempre con FINAL.
--
-- No confundir con picapmongoprod.table_storage (histórico por booking,
-- ene–jul 2025, lo alimenta otro proceso): esta tabla NO la toca.
--
-- El controller la crea sola en el primer guardado (CREATE IF NOT EXISTS,
-- mismo patrón que cash_out_revisiones). Si el usuario de la app no tuviera
-- permiso CREATE, correr este archivo a mano:
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_storage_facturacion.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_storage_facturacion
(
    cliente_id      String,                  -- clave de SMU_CONFIG.clientes (envios_market…)
    mes             Date,                    -- primer día del mes facturado
    cliente         String DEFAULT '',
    kam             String DEFAULT '',
    ciudad          String DEFAULT '',

    -- POSICIONES (cantidades del mes; extras en COP)
    alistamientos   Float64 DEFAULT 0,
    estivas         Float64 DEFAULT 0,
    estantes        Float64 DEFAULT 0,
    extras          Float64 DEFAULT 0,
    m2              Float64 DEFAULT 0,
    impresiones     Float64 DEFAULT 0,

    -- IVA + FACTURACIÓN
    iva_tratamiento LowCardinality(String) DEFAULT '',  -- 'incluido' | 'adicional' | ''
    iva_porcentaje  UInt8 DEFAULT 19,
    total_tarifas   Float64 DEFAULT 0,
    subtotal        Float64 DEFAULT 0,
    iva             Float64 DEFAULT 0,
    total           Float64 DEFAULT 0,
    estado          LowCardinality(String) DEFAULT '',  -- 'completa' | 'incompleta'

    observacion     String DEFAULT '',
    tarifas_json    String DEFAULT '',       -- [{pos, nombre, valor, estado, detalle}]
    detalle_json    String DEFAULT '',       -- filas del detalle de alistamientos (Envios Market)

    usuario         String DEFAULT '',       -- quién guardó (dashboard_users.usuario)
    guardado_en     DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(guardado_en)
ORDER BY (cliente_id, mes);
