-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Alerta Saldos" — revisiones manuales del analista.
--
-- El módulo LEE `wallet_accounts` / `wallet_account_transactions` (que escribe
-- el core de Picap). Esta tabla, en cambio, la ESCRIBE el portal: es la marca
-- "Sin Novedad / Con Novedad" que pone quien revisa cada billetera, más el
-- comentario libre.
--
-- El caso revisado es (billetera, fecha del último movimiento): si la billetera
-- se mueve otra vez, es un caso NUEVO y vuelve a pedir revisión. Re-marcar el
-- mismo caso sobrescribe (ReplacingMergeTree), así que marcar tres veces la
-- misma fila NO cuenta como tres revisiones.
--
-- De acá salen las dos listas del módulo:
--   · lista blanca → billeteras cuya última revisión fue 'sin_novedad'
--   · lista negra  → billeteras con al menos una revisión 'con_novedad'
--
-- A diferencia de Conducta Inapropiada, acá NO se silencia a nadie: un saldo
-- alto sigue siendo un saldo alto por más veces que se haya revisado, así que
-- la billetera nunca desaparece del reporte. La racha se guarda igual porque
-- sirve para el resumen analítico ("revisadas N veces sin novedad").
--
-- Permisos: verificado el 2026-08-21 que el usuario del portal SÍ puede correr este DDL.
-- Mientras la tabla no exista, el módulo degrada con gracia (sin marcas, sin
-- listas) — NO rompe la vista.
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_alerta_saldos_revisiones
(
    account_id     String,                  -- wallet_accounts._id
    caso_fecha     Date,                    -- fecha del último movimiento al momento de revisar

    resultado      LowCardinality(String),  -- 'sin_novedad' | 'con_novedad'

    -- Denormalizados a propósito: las listas y el resumen se arman solo con
    -- esta tabla, sin volver a wallet_accounts ni a passengers/companies.
    titular        String DEFAULT '',       -- nombre de la persona o la compañía
    tipo_usuario   String DEFAULT '',       -- Compañía | Empleado | Piloto | Pasajero
    tipo_billetera String DEFAULT '',       -- Original (Picash) | Promocional | Compañía
    pais           String DEFAULT '',
    moneda         String DEFAULT '',
    saldo          Float64 DEFAULT 0,       -- saldo al momento de la revisión

    usuario        String DEFAULT '',       -- quién revisó (dashboard_users.usuario)
    nota           String DEFAULT '',       -- comentario libre del analista
    revisado_en    DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(revisado_en)
ORDER BY (account_id, caso_fecha);
