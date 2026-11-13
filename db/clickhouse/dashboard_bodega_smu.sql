-- ════════════════════════════════════════════════════════════════════════
-- Bodega Storage SMU — registro diario (manual) de la bodega por cliente.
--
-- Es la FUENTE de Informes → Storage → Storage SMU: lo que se registra acá se
-- acumula por mes y Storage SMU solo lo lee y le aplica las fórmulas de
-- facturación (storage_smu.js, SMU_CONFIG). Storage SMU ya no se edita.
--
-- Una fila por registro (id). Editar = insertar la fila con el mismo id y un
-- actualizado_en mayor; eliminar = lo mismo con eliminado = 1 (queda rastro de
-- quién y cuándo). ReplacingMergeTree por actualizado_en → leer con FINAL.
--
-- tipo:
--   'posiciones'   → movimiento del día: alistamientos / extras / impresiones
--                    se SUMAN en el mes; estivas / estantes / m2 son ocupación
--                    y vale el ÚLTIMO registro del mes que los informe
--                    (NULL = "no cambió ese día").
--   'alistamiento' → un alistamiento con detalle (clientes con formulario
--                    detalle_alistamientos, hoy Envios Market). fecha = fecha
--                    de recibido; dias = salida − recibido + 1.
--   'cierre'       → tratamiento de IVA y observación del cliente en el mes
--                    (id fijo 'cierre:<cliente>:<YYYY-MM>').
--
-- El controller la crea sola en el primer guardado (CREATE IF NOT EXISTS). Si
-- el usuario de la app no tuviera permiso CREATE, correr este archivo a mano:
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_bodega_smu.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_bodega_smu
(
    id                String,                       -- uuid (o 'cierre:<cliente>:<mes>')
    cliente_id        String,                       -- clave de SMU_CONFIG.clientes
    mes               Date,                         -- primer día del mes de `fecha`
    fecha             Date,                         -- día del registro (recibido, en alistamientos)
    tipo              LowCardinality(String),       -- 'posiciones' | 'alistamiento' | 'cierre'

    -- POSICIONES (NULL = no informado ese día)
    alistamientos     Nullable(Float64),
    estivas           Nullable(Float64),
    estantes          Nullable(Float64),
    extras            Nullable(Float64),            -- COP
    m2                Nullable(Float64),
    impresiones       Nullable(Float64),

    -- ALISTAMIENTO CON DETALLE
    fecha_salida      Nullable(Date),
    dias              Nullable(UInt16),
    piloto            String DEFAULT '',
    tipo_alistamiento String DEFAULT '',            -- 'Simple' | 'Especial' (tarifasTipo del cliente)
    descripcion       String DEFAULT '',

    -- CIERRE DEL MES
    iva_tratamiento   LowCardinality(String) DEFAULT '',  -- 'incluido' | 'adicional' | ''
    observacion       String DEFAULT '',

    nota              String DEFAULT '',
    eliminado         UInt8 DEFAULT 0,
    creado_por        String DEFAULT '',
    creado_en         DateTime DEFAULT now(),
    usuario           String DEFAULT '',            -- último que guardó / eliminó
    actualizado_en    DateTime64(3) DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(actualizado_en)
ORDER BY id;
