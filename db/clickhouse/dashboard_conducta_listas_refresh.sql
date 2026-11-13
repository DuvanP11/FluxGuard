-- ════════════════════════════════════════════════════════════════════════
-- Refresco de picapmongoprod.dashboard_conducta_listas (ver DDL al lado).
-- Idempotente: cada corrida vuelve a escribir todas las filas con generado_en =
-- now(); ReplacingMergeTree se queda con la última versión por
-- (subject_type, subject_id, run_date, booking_id). Correr después de marcar
-- revisiones o de una corrida del batch.
--
-- Reglas (idénticas a Revisiones::Resumen del portal):
--   lista blanca  = última revisión 'sin_novedad'
--   lista negra   = al menos una 'con_novedad'      (puede estar en ambas)
--   silenciado    = 3 'sin_novedad' seguidas (una 'con_novedad' reinicia la racha)
--   sin_revisar   = el batch lo alertó pero nadie lo marcó todavía
-- ════════════════════════════════════════════════════════════════════════
INSERT INTO picapmongoprod.dashboard_conducta_listas
  (subject_type, subject_id, subject_name, sujeto_rol, tipo_alerta, ciudad, expulsado,
   lista, en_lista_blanca, en_lista_negra, silenciado, total_alertas, total_servicios_alertados,
   sin_novedad_total, con_novedad_total, racha_sin_novedad, primer_caso, ultimo_caso, ultima_revision,
   run_date, classification, clasificacion_es, confidence, reason,
   booking_id, booking_origen, booking_fecha, mensajes, mensajes_caso, afectado_id, afectado_rol, afectado_nombre,
   novedad, revisado_por, revisado_en, nota, generado_en)
WITH
  -- Alertas del batch (última versión por caso)
  alertas AS (
    SELECT run_date, subject_type, subject_id, subject_name, classification, confidence, reason, ciudad,
           JSONExtract(ifNull(suspicious_booking_ids, '[]'), 'Array(String)') AS bookings_lista,
           JSONExtract(ifNull(suspicious_messages, '[]'),    'Array(String)') AS mensajes,
           -- bookings que sólo aparecen como prefijo "booking_id:" de un mensaje
           arrayDistinct(arrayMap(m -> substring(m, 1, 24), arrayFilter(m -> match(m, '^[0-9a-f]{24}:'), mensajes))) AS bookings_msg,
           arrayDistinct(arrayConcat(bookings_lista, bookings_msg)) AS bookings
    FROM picapmongoprod.dashboard_conducta_inapropiada FINAL),
  -- Revisiones del analista (última versión por caso)
  rev AS (
    SELECT subject_type, subject_id, run_date, resultado, usuario, nota, revisado_en
    FROM picapmongoprod.dashboard_conducta_revisiones FINAL),
  -- Resumen por sujeto: conteos, racha de 'sin_novedad' al final, última revisión
  resumen AS (
    SELECT subject_type, subject_id,
           countIf(resultado = 'sin_novedad') AS sin_novedad_total,
           countIf(resultado = 'con_novedad') AS con_novedad_total,
           arrayMap(x -> x.2, arraySort(x -> x.1, groupArray((run_date, resultado)))) AS secuencia,
           arrayFirstIndex(x -> x != 'sin_novedad', arrayReverse(secuencia)) AS idx_corte,
           if(idx_corte = 0, toInt64(length(secuencia)), toInt64(idx_corte) - 1) AS racha_sin_novedad,
           secuencia[-1] AS ultima_revision
    FROM rev GROUP BY subject_type, subject_id),
  historico AS (
    SELECT subject_type, subject_id, count() AS total_alertas, min(run_date) AS primer_caso, max(run_date) AS ultimo_caso,
           length(arrayDistinct(arrayFlatten(groupArray(bookings)))) AS total_servicios_alertados
    FROM alertas GROUP BY subject_type, subject_id),
  -- Una fila por booking alertado ('' si la alerta no trae bookings)
  filas AS (
    SELECT a.*, arrayJoin(if(empty(a.bookings), [''], a.bookings)) AS booking_id
    FROM alertas a),
  ids AS (SELECT DISTINCT booking_id FROM filas WHERE booking_id != ''),
  bk AS (
    SELECT _id,
           argMax(toString(driver_id),    _sdc_batched_at) AS driver_id,
           argMax(toString(passenger_id), _sdc_batched_at) AS passenger_id,
           argMax(toDate(created_at),     _sdc_batched_at) AS fecha
    FROM picapmongoprod.bookings
    WHERE _id IN (SELECT booking_id FROM ids)
    GROUP BY _id),
  personas AS (
    SELECT _id,
           trim(concat(argMax(ifNull(name, ''), _sdc_batched_at), ' ', argMax(ifNull(last_name, ''), _sdc_batched_at))) AS nombre,
           argMax(lower(ifNull(toString(expelled), '')), _sdc_batched_at) IN ('true', '1') AS expulsado
    FROM picapmongoprod.passengers
    WHERE _id IN (SELECT driver_id FROM bk) OR _id IN (SELECT passenger_id FROM bk) OR _id IN (SELECT subject_id FROM alertas)
    GROUP BY _id)
SELECT
  f.subject_type, f.subject_id, f.subject_name,
  if(f.subject_type IN ('driver', 'driver_to_passenger'), 'Piloto', 'Pasajero')                      AS sujeto_rol,
  multiIf(f.subject_type = 'passenger_to_driver', 'Acoso a conductor',
          f.subject_type = 'driver_to_passenger', 'Acoso a pasajero',
          f.subject_type = 'driver', 'Conductor', 'Pasajero')                                        AS tipo_alerta,
  f.ciudad,
  toUInt8(ifNull(ps.expulsado, 0))                                                                   AS expulsado,
  multiIf(ifNull(r.con_novedad_total, 0) > 0 AND r.ultima_revision = 'sin_novedad', 'ambas',
          ifNull(r.con_novedad_total, 0) > 0, 'negra',
          r.ultima_revision = 'sin_novedad', 'blanca', 'sin_revisar')                                AS lista,
  toUInt8(r.ultima_revision = 'sin_novedad')                                                         AS en_lista_blanca,
  toUInt8(ifNull(r.con_novedad_total, 0) > 0)                                                        AS en_lista_negra,
  toUInt8(ifNull(r.racha_sin_novedad, 0) >= 3)                                                       AS silenciado,
  toUInt32(h.total_alertas)                                                                          AS total_alertas,
  toUInt32(h.total_servicios_alertados)                                                              AS total_servicios_alertados,
  toUInt32(ifNull(r.sin_novedad_total, 0))                                                           AS sin_novedad_total,
  toUInt32(ifNull(r.con_novedad_total, 0))                                                           AS con_novedad_total,
  toUInt32(ifNull(r.racha_sin_novedad, 0))                                                           AS racha_sin_novedad,
  h.primer_caso, h.ultimo_caso,
  ifNull(r.ultima_revision, '')                                                                      AS ultima_revision,
  f.run_date, f.classification,
  multiIf(f.classification = 'PROSTITUTION_FRAUD', 'Acoso/Sexual', f.classification = 'ABUSIVE_LANGUAGE', 'Lenguaje abusivo',
          f.classification = 'SAFE_USER', 'Sin novedad', f.classification)                           AS clasificacion_es,
  f.confidence, f.reason,
  f.booking_id,
  multiIf(f.booking_id = '', '',
          has(f.bookings_lista, f.booking_id) AND has(f.bookings_msg, f.booking_id), 'ambos',
          has(f.bookings_lista, f.booking_id), 'lista', 'mensaje')                                   AS booking_origen,
  if(b._id = '', NULL, b.fecha)                                                                      AS booking_fecha,
  toJSONString(arrayMap(m -> substring(m, length(f.booking_id) + 2),
                        arrayFilter(m -> f.booking_id != '' AND startsWith(m, concat(f.booking_id, ':')), f.mensajes))) AS mensajes,
  toJSONString(f.mensajes)                                                                           AS mensajes_caso,
  if(f.subject_type IN ('driver', 'driver_to_passenger'), b.passenger_id, b.driver_id)              AS afectado_id,
  if(f.subject_type IN ('driver', 'driver_to_passenger'), 'Pasajero', 'Piloto')                     AS afectado_rol,
  ifNull(pa.nombre, '')                                                                              AS afectado_nombre,
  if(rv.resultado IS NULL OR rv.resultado = '', 'sin_revisar', rv.resultado)                        AS novedad,
  ifNull(rv.usuario, '')                                                                             AS revisado_por,
  if(rv.resultado = '', NULL, rv.revisado_en)                                                        AS revisado_en,
  ifNull(rv.nota, '')                                                                                AS nota,
  now()                                                                                              AS generado_en
FROM filas f
LEFT JOIN historico h ON h.subject_type = f.subject_type AND h.subject_id = f.subject_id
LEFT JOIN resumen   r ON r.subject_type = f.subject_type AND r.subject_id = f.subject_id
LEFT JOIN rev      rv ON rv.subject_type = f.subject_type AND rv.subject_id = f.subject_id AND rv.run_date = f.run_date
LEFT JOIN bk        b ON b._id = f.booking_id
LEFT JOIN personas pa ON pa._id = if(f.subject_type IN ('driver', 'driver_to_passenger'), b.passenger_id, b.driver_id)
LEFT JOIN personas ps ON ps._id = f.subject_id
