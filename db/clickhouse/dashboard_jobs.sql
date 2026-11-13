-- ════════════════════════════════════════════════════════════════════════
-- Jobs async del portal, compartidos entre pods (ver JobsCompartidos).
--
-- Los informes pesados corren en un Thread y el navegador pregunta el estado
-- cada 3 s. Ese estado vivía solo en la memoria del proceso (@@jobs): con 2
-- réplicas detrás del ingress la mitad de las consultas caía en el pod que no
-- lanzó el job → 404 → "Job no encontrado o expirado (>30 min)". Pasó el
-- 2026-10-01 con MINTIC cuando apareció un segundo pod.
--
-- Una fila por cambio de estado (running → done | error); manda la de mayor
-- actualizado_en. Los resultados son JSON de pocos MB y se borran solos al día.
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_jobs.sql
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_jobs
(
    job_id          String,
    modulo          LowCardinality(String),
    kind            LowCardinality(String),
    cache_key       String DEFAULT '',
    status          LowCardinality(String),        -- running | done | error
    resultado       String DEFAULT '' CODEC(ZSTD(3)),  -- JSON del resultado (status = done)
    error           String DEFAULT '',
    host            String DEFAULT '',             -- pod que corre el job
    t0              DateTime64(3, 'UTC'),
    actualizado_en  DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree(actualizado_en)
ORDER BY job_id
TTL toDateTime(actualizado_en) + INTERVAL 1 DAY;
