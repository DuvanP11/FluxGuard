-- Cortes mensuales de Confirmaciones de Saldos Picash (Informes → Saldos Picash).
-- Una fila por billetera = la hoja BASE del Excel (A–T) + trazabilidad.
-- Cada "Generar corte" inserta un corte nuevo (generado_en); se lee siempre el último del mes:
--   WHERE mes = 'YYYY-MM' AND generado_en = (SELECT max(generado_en) FROM … WHERE mes = 'YYYY-MM')
-- Se crea sola desde el portal (SaldosPicashService.asegurar_tabla!). A mano:
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" --user USUARIO \
--        --data-binary @db/clickhouse/dashboard_saldos_picash_corte.sql
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_saldos_picash_corte
(
    mes              String,                 -- 'YYYY-MM'
    generado_en      DateTime,
    generado_por     String,
    fuente           String,                 -- clickhouse | excel_oficial
    cruce_modo       String,                 -- valor | vinculo_externo (CRUCE como fórmula al julio 2026)
    fila             UInt32,                 -- orden de la fila en BASE
    type             String,
    picash_type      String,
    transaction_type String,
    transaction_id   String,
    ultima_tx        Float64,
    saldo            Float64,
    saldo_actual     Float64,
    currency         String,
    user_id          String,
    name             String,
    company_name     String,
    id_company       String,
    fecha            String,                 -- 'YYYY-MM-DD HH:MM' (hora Bogotá, como la query)
    servicios        Float64,
    type_user        String,
    resultado        String,                 -- categoría de Tabla1 o 'NO ENCONTRADO'
    valores          String,                 -- POSITIVO | NEGATIVO
    empleado         String,                 -- TRUE | FALSE
    cruce            String,                 -- PICASH_TYPE del mes anterior o '#N/A'
    key_val          String,                 -- TRUE | FALSE | #N/A
    origen           String,                 -- passenger | company (camino de la billetera en la query)
    regla_type_user  String,                 -- regla que decidió TYPE_USER (trazabilidad)
    literales        String                  -- columnas escritas a mano en el oficial (p. ej. 'VALORES')
)
ENGINE = MergeTree
ORDER BY (mes, generado_en, fila)
