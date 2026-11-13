-- ════════════════════════════════════════════════════════════════════════
-- MINTIC — facturas PDF extraídas (lo que antes vivía en tmp/mintic/facturas.json).
--
-- El JSON subido quedaba en tmp/ del pod: se perdía en cada deploy y cada
-- subida REEMPLAZABA el archivo, así que las facturas de trimestres anteriores
-- desaparecían del módulo. Acá se ACUMULAN: subir de nuevo una factura con el
-- mismo número la actualiza (ReplacingMergeTree), no la duplica.
--
-- Las fechas se guardan tal como las saca el extractor ("DD/MM/AAAA"), porque
-- el controller las cruza en ese formato.
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_mintic_facturas.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_mintic_facturas
(
    numero_factura        String,
    nit_cliente           String DEFAULT '',
    cliente               String DEFAULT '',
    ciudad                String DEFAULT '',
    fecha_emision         String DEFAULT '',   -- DD/MM/AAAA
    fecha_vencimiento     String DEFAULT '',
    total_pagar           Float64 DEFAULT 0,
    fecha_inicio_periodo  String DEFAULT '',   -- DD/MM/AAAA
    fecha_fin_periodo     String DEFAULT '',
    periodo_completo      String DEFAULT '',
    archivo               String DEFAULT '',
    usuario               String DEFAULT '',
    cargado_en            DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(cargado_en)
ORDER BY numero_factura;
