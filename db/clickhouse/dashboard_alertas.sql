-- ════════════════════════════════════════════════════════════════════════
-- Centro de Alertas Inteligente — tablas de persistencia en ClickHouse.
--
-- El portal picap-monitoreo-rails ESCRIBE y LEE estas tablas. El motor
-- (Alertas::Centro) evalúa las reglas de cada módulo y hace UPSERT aquí.
--
-- Motor: ReplacingMergeTree — reejecutar una alerta con el MISMO evento_key
-- hace UPSERT (no duplica ni reenvía correo). Leer SIEMPRE con FINAL.
--
-- Permisos: el usuario del portal puede NO tener CREATE. Si falla,
-- pedirle a Fernando que corra este DDL. Mientras no exista, el Centro de
-- Alertas degrada con gracia (contador 0, lista vacía, log warn) — NO rompe
-- el login ni el resto del portal.
-- ════════════════════════════════════════════════════════════════════════

-- ── Alertas (una fila por evento activo, deduplicada por evento_key) ──────
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_alertas
(
    id                  String,                   -- UUID de la alerta
    evento_key          String,                   -- fingerprint determinística: modulo|submodulo|codigo|entidad|periodo
    modulo              LowCardinality(String),
    submodulo           String            DEFAULT '',
    tipo_alerta         String,                   -- ej. 'incremento_anormal', 'servicio_represado'
    severidad           LowCardinality(String),   -- critica | alta | media | informativa
    titulo              String,
    descripcion         String,
    accion_recomendada  String            DEFAULT '',
    modulo_target       String            DEFAULT '',   -- viewKey del SPA (switchView)
    tab_target          String            DEFAULT '',   -- sub-tab opcional
    estado              LowCardinality(String) DEFAULT 'pendiente',   -- pendiente | en_proceso | resuelta
    usuario_responsable String            DEFAULT '',
    roles               String            DEFAULT 'admin,monitoreo,financiero',  -- CSV de roles que la ven
    metadata            String            DEFAULT '',   -- JSON libre (texto)
    email_enviado       UInt8             DEFAULT 0,
    creado_en           DateTime          DEFAULT now(),
    actualizado_en      DateTime          DEFAULT now(),
    resuelto_en         DateTime          DEFAULT toDateTime(0)
)
ENGINE = ReplacingMergeTree(actualizado_en)
ORDER BY (evento_key);

-- ── Lecturas (estado leído/no-leído por-usuario) ─────────────────────────
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_alertas_lecturas
(
    alerta_id  String,
    usuario    String,
    leido_en   DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(leido_en)
ORDER BY (alerta_id, usuario);
