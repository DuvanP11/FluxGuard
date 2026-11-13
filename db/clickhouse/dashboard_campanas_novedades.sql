-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Campañas Activas" › submódulo "Pilotos Ganadores" — novedades de pago.
--
-- El submódulo LEE los pagos de campaña de `wallet_account_transactions`.
-- Esta tabla, en cambio, la ESCRIBE el portal: es la lista que llena a mano
-- quien revisa las campañas, con los pilotos a los que se les pagó una campaña
-- que NO debieron ganar (la novedad va en `observaciones`).
--
-- Con esto el submódulo cruza cada registro contra los pagos consultados
-- (por driver_id + id de campaña) y muestra lo pagado bien vs lo que no se
-- debió pagar, más la tendencia mes a mes.
--
-- ES UN HISTÓRICO: MergeTree plano, sin ReplacingMergeTree ni TTL, y el portal
-- NO tiene endpoint de borrado ni de edición. Si un registro quedó mal, se
-- corrige cargando uno nuevo; el anterior se conserva. Cada fila lleva su
-- propio `id` (UUID) para poder referenciarla sin ambigüedad.
--
-- Permisos: el usuario del portal SÍ puede correr este DDL. Mientras la tabla no exista,
-- el submódulo degrada con gracia (sin novedades) — NO rompe la vista.
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_campanas_novedades.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_campanas_novedades
(
    id              UUID DEFAULT generateUUIDv4(),
    mes_revision    String,                  -- 'YYYY-MM'
    driver_id       String,                  -- passengers._id del piloto
    nombre_piloto   String DEFAULT '',
    id_campana      String,                  -- campaigns._id
    nombre_campana  String DEFAULT '',
    moneda          LowCardinality(String) DEFAULT '',  -- de la campaña; la pone el portal
    valor_pagado    Float64 DEFAULT 0,       -- lo que se pagó y NO debió pagarse
    fecha_pago      Date,
    observaciones   String DEFAULT '',       -- la novedad: por qué no debió ganar

    usuario         String DEFAULT '',       -- quién lo registró (dashboard_users.usuario)
    registrado_en   DateTime DEFAULT now()
)
ENGINE = MergeTree
ORDER BY (mes_revision, id_campana, driver_id, registrado_en);
