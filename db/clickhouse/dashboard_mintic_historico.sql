-- ════════════════════════════════════════════════════════════════════════
-- MINTIC — histórico del Informe General FACTURADO (una fila por paquete).
--
-- Es la hoja "Historico" del informe trimestral: todo lo facturado desde
-- dic-2023 (EXP307). Se sembró con el Informe_MINTIC_2T_2026.xlsx (50.119
-- filas, EXP307 → EXP522) y desde ahí el portal le agrega las filas de cada
-- factura cada vez que se carga el Informe General de un período.
--
-- Clave (factura, id_servicio, id_paquete, n): recalcular una factura
-- reemplaza sus filas (ReplacingMergeTree), no las duplica. `n` existe porque
-- el histórico heredado trae 71 filas repetidas idénticas; se conservan para
-- que los totales sigan dando lo mismo que el Excel ($767.711.617 en el 2T).
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_mintic_historico.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_mintic_historico
(
    factura            String,
    id_servicio        String,
    id_paquete         String,
    n                  UInt16 DEFAULT 0,
    nit                String DEFAULT '',
    cliente            String DEFAULT '',     -- cliente de la factura (vacío en el histórico heredado)
    tipo_servicio      String DEFAULT '',
    divipola_origen    String DEFAULT '',
    divipola_destino   String DEFAULT '',
    ciudad_origen      String DEFAULT '',
    ciudad_destino     String DEFAULT '',
    cp_origen          String DEFAULT '',
    cp_destino         String DEFAULT '',
    fecha_recepcion    Nullable(Date),
    fecha_entrega      Nullable(Date),
    peso_kg            String DEFAULT '',
    empresa            String DEFAULT '',
    estado_paquete     String DEFAULT '',
    valor_cobrado      Float64 DEFAULT 0,
    ciudad_real        String DEFAULT '',
    fecha_facturacion  Nullable(Date),
    origen             LowCardinality(String) DEFAULT 'portal',  -- 'excel_2T_2026' | 'portal'
    guardado_en        DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(guardado_en)
ORDER BY (factura, id_servicio, id_paquete, n);
