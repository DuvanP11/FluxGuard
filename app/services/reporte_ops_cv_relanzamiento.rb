# app/services/reporte_ops_cv_relanzamiento.rb
#
# v3.3.156 — Relanzamientos del Reporte OPS CV, resueltos en Ruby.
#
# Un booking de Cruz Verde que se cancela / expira se puede RELANZAR: el
# backend crea un booking nuevo y deja `relaunched_to_id` apuntando al hijo en
# el viejo. Monitoreo quiere ver, por cada servicio del reporte, de cuál viene y
# cuánto tardó en volver a arrancar: el HUECO entre el cierre del padre y la
# aceptación del hijo.
#
# Entradas:
#   filas   — las filas de Q_REPORTE_OPS_CV (una por parada/paquete; el
#             booking se repite). Traen `ev_aceptado_ts` (epoch UTC de la
#             primera aceptación, o nil).
#   aristas — las filas de Q_REPORTE_OPS_CV_PADRES: una por (padre, hijo) con
#             `padre_cierre_ts`, `padre_cierre_bog`, `padre_estado`,
#             `padre_cierre_fuente` y `padre_creado_ts`. nil = la fase falló.
#
# Por qué acá y no en SQL: ClickHouse inlinea los CTE en cada referencia, y la
# cadena (hasta 10 saltos) referenciaba la consulta pesada ~13 veces (63 s →
# 157 s sobre el mismo día). Con un Hash de aristas esto es O(n) y trivial.
module ReporteOpsCvRelanzamiento
  MAX_SALTOS = 10

  CAMPOS_VACIOS = {
    "relanzamiento"            => "",
    "hueco_relanzamiento_seg"  => nil,
    "hueco_relanzamiento_min"  => nil,
    "hueco_relanzamiento_txt"  => "",
    "cierre_servicio_anterior" => "",
    "estado_servicio_anterior" => "",
    "fuente_cierre"            => "",
    "intentos_previos"         => 0,
  }.freeze

  module_function

  def enriquecer(filas, aristas)
    padres = indexar_padres(aristas)
    filas.map do |f|
      f = f.merge(CAMPOS_VACIOS)
      arista = padres[f["uuid_booking"].to_s]
      next f unless arista

      cadena = resolver_cadena(f["uuid_booking"].to_s, padres)
      f.merge(campos(f, arista, cadena))
    end
  end

  # hijo_id → arista. Si dos padres apuntan al mismo hijo (pasa cuando la
  # réplica trae versiones viejas), gana el padre creado más tarde: es el
  # que de verdad se relanzó a ese hijo.
  def indexar_padres(aristas)
    (aristas || []).each_with_object({}) do |a, acc|
      hijo = a["hijo_id"].to_s
      next if hijo.empty? || a["padre_id"].to_s.empty?

      actual = acc[hijo]
      acc[hijo] = a if actual.nil? || a["padre_creado_ts"].to_i > actual["padre_creado_ts"].to_i
    end
  end

  # Sube por la cadena padre → abuelo → … hasta MAX_SALTOS. Devuelve la raíz,
  # cuántos servicios hubo antes y si se cortó antes de llegar al origen.
  # Se guarda de ciclos (un id que ya se vio) por si la réplica trae basura.
  def resolver_cadena(hijo_id, padres)
    vistos = { hijo_id => true }
    actual = hijo_id
    saltos = 0
    truncada = false

    loop do
      arista = padres[actual]
      break unless arista

      padre = arista["padre_id"].to_s
      break if padre.empty? || vistos[padre]

      saltos += 1
      vistos[padre] = true
      actual = padre
      if saltos >= MAX_SALTOS
        truncada = !padres[actual].nil?
        break
      end
    end

    { raiz_id: actual, saltos: saltos, truncada: truncada }
  end

  def campos(f, arista, cadena)
    hijo  = f["uuid_booking"].to_s
    padre = arista["padre_id"].to_s
    relanzamiento =
      if cadena[:saltos] <= 1
        "#{padre} -> #{hijo}"
      elsif cadena[:truncada]
        "... -> #{cadena[:raiz_id]} -> ... -> #{padre} -> #{hijo}"
      else
        "#{cadena[:raiz_id]} -> ... -> #{padre} -> #{hijo}"
      end

    cierre_ts = entero_o_nil(arista["padre_cierre_ts"])
    acept_ts  = entero_o_nil(f["ev_aceptado_ts"])
    seg = (cierre_ts && acept_ts) ? acept_ts - cierre_ts : nil

    {
      "relanzamiento"            => relanzamiento,
      "hueco_relanzamiento_seg"  => seg,
      # Minutos ENTEROS: con un decimal (20.5) Excel en español lo leía como 205.
      "hueco_relanzamiento_min"  => seg && (seg / 60.0).round,
      "hueco_relanzamiento_txt"  => seg ? texto_duracion(seg) : "",
      "cierre_servicio_anterior" => arista["padre_cierre_bog"].to_s,
      "estado_servicio_anterior" => arista["padre_estado"].to_s,
      "fuente_cierre"            => arista["padre_cierre_fuente"].to_s,
      "intentos_previos"         => cadena[:saltos],
    }
  end

  # 40720 → "11h 18m 40s"; negativo → "-0h 5m 0s" (no debería pasar con el
  # tope por creación del hijo, pero si pasa se ve, no se esconde).
  def texto_duracion(seg)
    signo = seg.negative? ? "-" : ""
    s = seg.abs
    "#{signo}#{s / 3600}h #{(s % 3600) / 60}m #{s % 60}s"
  end

  def entero_o_nil(v)
    t = v.to_s.strip
    t.empty? || t == "null" ? nil : t.to_f.round
  end
end
