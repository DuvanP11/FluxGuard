-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Creación de Dinero" — revisiones manuales del analista.
--
-- El módulo LEE `wallet_account_transactions` con `from_trump = 'true'`: el
-- dinero que se le creó a una billetera desde Trump (el panel interno), no
-- por un movimiento del negocio. Esta tabla, en cambio, la ESCRIBE el portal:
-- es la marca "Sin Novedad / Con Novedad" que pone quien revisa cada
-- transacción, más el comentario libre.
--
-- El CASO revisado es la transacción (`tx_id`). El SUJETO que acumula el
-- historial es el usuario dueño de la billetera (`sujeto_id` = passenger_id;
-- para billeteras de compañía, el account_id). Re-marcar la misma transacción
-- sobrescribe (ReplacingMergeTree), así que marcar tres veces la misma fila
-- NO cuenta como tres revisiones.
--
-- De acá salen las dos listas del módulo, que funcionan como alerta:
--   · lista blanca → usuarios cuya última revisión fue 'sin_novedad'
--   · lista negra  → usuarios con al menos una revisión 'con_novedad'
-- Un usuario en lista negra se marca en TODAS sus filas nuevas del módulo,
-- aunque la transacción puntual todavía no esté revisada.
--
-- Como en Alerta Saldos, acá NO se silencia a nadie: cada creación de dinero
-- sigue apareciendo por más veces que se haya revisado al usuario.
--
-- Permisos: el usuario del portal SÍ puede correr este DDL (verificado con las tablas
-- hermanas). Mientras la tabla no exista, el módulo degrada con gracia (sin
-- marcas, sin listas) — NO rompe la vista.
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_creacion_dinero_revisiones.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_creacion_dinero_revisiones
(
    sujeto_id      String,                  -- passenger_id (o account_id si es billetera de compañía)
    tx_id          String,                  -- wallet_account_transactions._id
    tx_fecha       Date,                    -- fecha (Bogotá) de la transacción: ordena la racha

    resultado      LowCardinality(String),  -- 'sin_novedad' | 'con_novedad'

    -- Denormalizados a propósito: las listas y el resumen se arman solo con
    -- esta tabla, sin volver a wallet_account_transactions ni a passengers.
    nombre         String DEFAULT '',
    tipo_usuario   String DEFAULT '',       -- Piloto | Pasajero | Compañía
    documento      String DEFAULT '',
    telefono       String DEFAULT '',
    email          String DEFAULT '',
    imei           String DEFAULT '',
    pais           String DEFAULT '',
    moneda         String DEFAULT '',
    tipo_tx        String DEFAULT '',       -- _type de la transacción
    valor          Float64 DEFAULT 0,       -- valor con signo (cents/100)

    usuario        String DEFAULT '',       -- quién revisó (dashboard_users.usuario)
    nota           String DEFAULT '',       -- comentario libre del analista
    revisado_en    DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(revisado_en)
ORDER BY (sujeto_id, tx_id);
