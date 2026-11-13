-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Alertas Cárceles" — revisiones manuales del analista.
--
-- Las alertas las calcula el portal al vuelo (origen del servicio dentro del
-- predio de una cárcel); no había dónde dejar constancia de lo que el analista
-- resolvía, así que el mismo caso volvía a salir en cada consulta.
--
-- El CASO revisado es el booking (una alerta = un servicio). La RACHA, en
-- cambio, se acumula por USUARIO: si a la misma persona se le revisaron tres
-- alertas seguidas y todas resultaron sin novedad, deja de reportarse.
--
-- De acá salen las dos listas del módulo:
--   · lista blanca → usuarios cuya última revisión fue 'sin_novedad'
--   · lista negra  → usuarios con al menos una revisión 'con_novedad'
--
-- Motor: ReplacingMergeTree — una revisión por (user_id, booking_id); volver a
-- marcar la MISMA alerta sobrescribe, así que marcar tres veces el mismo caso
-- NO silencia a nadie. Leer siempre con FINAL.
--
-- Misma lógica de acumulado que dashboard_conducta_revisiones (el código común
-- vive en app/services/revisiones/resumen.rb); cambia la clave del caso, que
-- acá es el booking y allá el día de chat.
--
-- Permisos: si el usuario del portal no tuviera CREATE, pedírselo a Fernando.
-- Mientras la tabla no exista el módulo degrada con gracia: sigue listando las
-- alertas como hoy, sin marcas ni listas.
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_carceles_revisiones
(
    user_id         String,                   -- passengers._id — es quien acumula la racha
    booking_id      String,                   -- bookings._id — el caso revisado

    resultado       LowCardinality(String),   -- 'sin_novedad' | 'con_novedad'

    -- Fecha del servicio alertado: ordena la racha (el orden en que ocurrieron
    -- los casos, no en el que el analista los abrió).
    fecha_servicio  DateTime DEFAULT toDateTime(0),

    -- Denormalizados a propósito: las listas se arman solo con esta tabla, sin
    -- recalcular las alertas ni volver a `passengers`.
    name_user       String DEFAULT '',
    carcel          String DEFAULT '',
    carcel_ciudad   String DEFAULT '',
    tipo_alerta     String DEFAULT '',        -- 'cuenta' | 'servicio'

    usuario         String DEFAULT '',        -- quién revisó (dashboard_users.usuario)
    nota            String DEFAULT '',        -- observación libre del analista
    revisado_en     DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(revisado_en)
ORDER BY (user_id, booking_id);
