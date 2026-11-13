-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Conducta Inapropiada" — revisiones manuales del analista.
--
-- La tabla `dashboard_conducta_inapropiada` la escribe el batch (fraud_bot) y
-- el portal SOLO la lee. Esta tabla, en cambio, la ESCRIBE el portal: es la
-- marca "Sin Novedad / Con Novedad" que pone quien revisa cada caso.
--
-- De acá salen las dos listas del módulo:
--   · lista blanca → sujetos cuya última revisión fue 'sin_novedad'
--   · lista negra  → sujetos con al menos una revisión 'con_novedad'
--
-- Y la regla de silencio: 3 revisiones 'sin_novedad' seguidas (sin una
-- 'con_novedad' en el medio) sacan al sujeto del reporte y de las alertas
-- de Conducta Inapropiada. Una marca 'con_novedad' reinicia la racha.
--
-- Motor: ReplacingMergeTree — una sola revisión por (sujeto, run_date);
-- volver a marcar el MISMO día sobrescribe, así que marcar tres veces el
-- mismo caso NO cuenta como tres revisiones. Leer siempre con FINAL.
--
-- Permisos: el usuario del portal puede NO tener CREATE. Si falla,
-- pedirle a Fernando que corra este DDL. Mientras no exista, el módulo
-- degrada con gracia (sin marcas, sin listas, sin silenciados) — NO rompe
-- la vista de Conducta Inapropiada.
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_conducta_revisiones
(
    subject_type  LowCardinality(String),   -- passenger | driver | passenger_to_driver | driver_to_passenger
    subject_id    String,                   -- user_id (pasajero) o driver_id
    run_date      Date,                     -- día del caso revisado (el de la fila del módulo)

    resultado     LowCardinality(String),   -- 'sin_novedad' | 'con_novedad'

    -- Denormalizados a propósito: las listas blanca/negra se arman solo con
    -- esta tabla, sin volver a la tabla del batch ni a `passengers`/`drivers`.
    subject_name  String DEFAULT '',
    ciudad        String DEFAULT '',
    clasificacion String DEFAULT '',        -- classification que traía el caso al revisarlo

    usuario       String DEFAULT '',        -- quién revisó (dashboard_users.usuario)
    nota          String DEFAULT '',        -- observación libre del analista
    revisado_en   DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(revisado_en)
ORDER BY (subject_type, subject_id, run_date);
