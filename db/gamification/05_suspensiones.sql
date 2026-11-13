-- 05_suspensiones.sql → data_real/eventos_suspensiones.csv
-- Historial de suspensiones de piloto CON FECHA (driver_suspensions): alimenta el bloque de
-- antecedentes con decaimiento. activo = vigente a la fecha de corte, leído del ESTADO:
-- status_cd 1 = vigente, 2 = levantada. Las indefinidas se crean con ends_at +100 años y al
-- levantarlas ends_at NO cambia (solo status_cd → 2 y updated_at = cuándo se levantó), así que
-- con ends_at > now() una levantada seguía restringiendo 100 años. Para cortes pasados (now() lo
-- reemplaza Datos.anclar) una levantada DESPUÉS del corte sí estaba vigente a esa fecha.
-- origen='historial' hace que el motor descarte el flag sin fecha de 02_eventos para el mismo piloto.
SELECT toString(driver_id) AS piloto_id,
       'suspension_piloto' AS tipo_evento,
       toString(toDate(ifNull(starts_at, creado))) AS fecha,
       if((ifNull(estado, 0) = 1
           OR (ifNull(estado, 0) = 2 AND ifNull(actualizado, toDateTime64('1970-01-01', 3)) > now()))
          AND (ifNull(permanent, false) OR ifNull(ends_at, toDateTime64('1970-01-01', 3)) > now()), 1, 0) AS activo,
       '' AS severidad,
       'historial' AS origen,
       ifNull(toString(rule_id), '') AS rule_id,
       ifNull(toString(penalizations), '') AS penalizations,
       ifNull(toString(estado), '') AS status_cd,
       substring(ifNull(message, ''), 1, 120) AS mensaje
FROM (
  SELECT _id,
         argMax(driver_id,     _sdc_batched_at) AS driver_id,
         argMax(starts_at,     _sdc_batched_at) AS starts_at,
         argMax(ends_at,       _sdc_batched_at) AS ends_at,
         -- alias distinto de la columna: con `AS created_at`, el `created_at <= now()` del
         -- WHERE de abajo se resolvía al agregado (ILLEGAL_AGGREGATION, 2026-09-16).
         argMax(created_at,    _sdc_batched_at) AS creado,
         argMax(updated_at,    _sdc_batched_at) AS actualizado,
         argMax(permanent,     _sdc_batched_at) AS permanent,
         argMax(rule_id,       _sdc_batched_at) AS rule_id,
         argMax(penalizations, _sdc_batched_at) AS penalizations,
         argMax(status_cd,     _sdc_batched_at) AS estado,
         argMax(message,       _sdc_batched_at) AS message
  FROM picapmongoprod.driver_suspensions
  WHERE created_at >= now() - INTERVAL 730 DAY AND created_at <= now()
  GROUP BY _id)
WHERE notEmpty(ifNull(toString(driver_id), ''))
  AND toString(driver_id) IN (
    SELECT DISTINCT toString(driver_id) FROM picapmongoprod.bookings
    WHERE created_at >= now() - INTERVAL 90 DAY AND created_at <= now() AND notEmpty(ifNull(toString(driver_id), '')))
ORDER BY piloto_id, fecha
FORMAT CSVWithNames
