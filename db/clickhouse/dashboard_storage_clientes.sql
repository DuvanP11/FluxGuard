-- ════════════════════════════════════════════════════════════════════════
-- Bodega Storage SMU — clientes creados desde el portal ("➕ Agregar cliente").
--
-- Los clientes históricos (Pinominino, Envios Market, Ambrosia, Pixie, Cahf)
-- siguen en código (SMU_CONFIG en storage_smu.js). Los nuevos viven aquí y el
-- navegador los mezcla con SMU_CONFIG: Bodega los registra y Storage SMU los
-- factura con estas tarifas.
--
-- Una fila por (cliente_id, desde): `desde` es el primer mes en que rigen las
-- tarifas. Cambiar tarifas desde otro mes = nueva fila (los meses anteriores
-- se siguen calculando con las tarifas que tenían). Guardar el mismo mes la
-- reemplaza. Eliminar = la versión vigente más reciente con eliminado = 1.
-- ReplacingMergeTree por actualizado_en → leer con FINAL.
--
-- conceptos_json: [{pos, regla, opciones|tramos, tipo, proceso}]
--   regla 'negociacion' → opciones [{cantidad, tarifa}] (1 estante, 0,5 estante…)
--   regla 'tramos'      → tramos [{hasta|null, tarifa}] (null = en adelante)
--   regla 'monto'       → el valor registrado en COP es lo facturado
--   sin regla           → no se cobra
--
-- Se crea sola en el primer guardado (CREATE IF NOT EXISTS). Si el usuario de
-- la app no tuviera permiso CREATE, correr este archivo a mano:
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_storage_clientes.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_storage_clientes
(
    cliente_id      String,                       -- 'c_<nombre>' (no choca con SMU_CONFIG)
    desde           Date,                         -- primer día del mes desde el que rigen las tarifas
    nombre          String DEFAULT '',
    kam             String DEFAULT '',
    ciudad          String DEFAULT '',
    iva_tratamiento LowCardinality(String) DEFAULT '',  -- 'incluido' | 'adicional' | ''
    conceptos_json  String DEFAULT '[]',
    eliminado       UInt8 DEFAULT 0,
    usuario         String DEFAULT '',
    actualizado_en  DateTime64(3) DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(actualizado_en)
ORDER BY (cliente_id, desde);
