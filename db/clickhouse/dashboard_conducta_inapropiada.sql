-- ════════════════════════════════════════════════════════════════════════
-- Módulo "Conducta Inapropiada" — tabla de resultados en ClickHouse.
--
-- El batch (fraud_bot / ch_writer.py) clasifica los chats con IA local y
-- ESCRIBE aquí; el portal picap-monitoreo-rails SOLO LEE esta tabla
-- (GananciasPiloto/Estafa-style: nada de LLM dentro de Rails).
--
-- Motor: ReplacingMergeTree — reejecutar un día hace UPSERT por
-- (run_date, subject_type, subject_id). Leer siempre con FINAL para deduplicar.
--
-- Permisos: el usuario del portal puede NO tener CREATE. Si falla,
-- pedirle a Fernando que corra este DDL. La app solo hace SELECT.
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_conducta_inapropiada
(
    run_date               Date,                     -- día del chat analizado (ultimo_mensaje)
    subject_type           LowCardinality(String),   -- 'passenger' | 'driver'
    subject_id             String,                   -- user_id (pasajero) o driver_id
    subject_name           String,

    classification         LowCardinality(String),   -- PROSTITUTION_FRAUD | ABUSIVE_LANGUAGE | SAFE_USER
    confidence             Float32,
    reason                 String,

    qa_tag                 String,                   -- QA_OK | QA_WRONG | QA_UNSURE | ''
    qa_suggested           String,
    qa_confidence          Float32,
    qa_reason              String,
    qa_evidence_messages   String,                   -- JSON array (texto)

    total_messages         UInt32,
    requests               UInt32,
    servicios              UInt32,
    revenue                Float64,

    suspicious_messages    String,                   -- JSON array (texto): "booking_id:mensaje"
    suspicious_booking_ids String,                   -- JSON array (texto)

    pais                   String DEFAULT '',        -- opcional (enriquecer a futuro)
    ciudad                 String DEFAULT '',        -- opcional (enriquecer a futuro)

    model                  String DEFAULT '',        -- id del modelo usado (llama3.1, etc.)
    created_at             DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(created_at)
ORDER BY (run_date, subject_type, subject_id);
