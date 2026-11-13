# app/services/ganancias_piloto_export.rb
# Estructuras derivadas del export de Ganancias Piloto Pibox.
#
# Toma las filas crudas de Q_GANANCIAS_PILOTO —una por (mes, tipo de vehículo,
# piloto)— y arma lo que necesitan las hojas nuevas del Excel:
#
#   · resumen_mensual — un renglón por mes del rango, con su variación contra
#     el mes anterior.
#   · por_mes         — las filas agrupadas para partir el detalle en una hoja
#     por mes.
#   · historico       — un renglón por piloto con su ganancia mes a mes, la
#     variación en valores y en porcentaje, y una observación armada con lo
#     que los datos efectivamente muestran.
#
# ⚠ Un piloto aparece VARIAS VECES en el mismo mes si manejó más de un tipo de
#   vehículo. Todo lo que sea "por piloto" tiene que sumar esas filas; leer una
#   sola subestima al piloto y rompe la comparación entre meses.
#
# Vive fuera del controller porque es lógica pura sobre arrays: así se puede
# probar sin levantar Rails ni pegarle a ClickHouse.
module GananciasPilotoExport
  # ClickHouse devuelve `mes_nombre` en inglés (dateName('month') no traduce),
  # así que las etiquetas se derivan acá del `mes` (YYYY-MM), que sí es estable.
  MESES_ES = %w[Enero Febrero Marzo Abril Mayo Junio Julio
                Agosto Septiembre Octubre Noviembre Diciembre].freeze

  # Tope de hojas mensuales. Un rango largo generaría un libro imposible de
  # abrir; pasado el tope se exportan los meses MÁS RECIENTES y el resumen lo
  # dice explícitamente en vez de recortar en silencio.
  MAX_HOJAS_MES = 24

  def self.etiqueta_mes(mes)
    y, m = mes.to_s.split("-")
    return mes.to_s unless m && (1..12).cover?(m.to_i)
    "#{MESES_ES[m.to_i - 1]} #{y}"
  end

  # Meses presentes en las filas, del más viejo al más nuevo.
  def self.meses(filas)
    filas.map { |f| f["mes"].to_s }.reject(&:empty?).uniq.sort
  end

  # { "2026-07" => [filas...] }, cada grupo ya ordenado por lo pagado.
  def self.por_mes(filas)
    filas.group_by { |f| f["mes"].to_s }
         .transform_values { |g| g.sort_by { |f| -f["total_pagado_piloto"].to_f } }
  end

  # ── Resumen estadístico por mes ────────────────────────────────────────────
  # Un renglón por mes, con la variación contra el mes anterior. Los pilotos se
  # cuentan DISTINTOS (un piloto con dos vehículos es uno solo).
  def self.resumen_mensual(filas)
    grupos = por_mes(filas)
    previo = nil

    meses(filas).map do |mes|
      g          = grupos[mes] || []
      pagado     = g.sum { |f| f["total_pagado_piloto"].to_f }
      servicios  = g.sum { |f| f["servicios"].to_i }
      pilotos    = g.map { |f| f["id_piloto"].to_s }.uniq.size

      # Top piloto del mes: hay que sumar sus vehículos antes de comparar.
      por_piloto = g.group_by { |f| f["id_piloto"].to_s }
      top        = por_piloto.max_by { |_, fs| fs.sum { |f| f["total_pagado_piloto"].to_f } }
      top_ciudad = g.group_by { |f| f["ciudad"].to_s }
                    .max_by { |_, fs| fs.sum { |f| f["total_pagado_piloto"].to_f } }

      fila = {
        mes:              mes,
        etiqueta:         etiqueta_mes(mes),
        pilotos:          pilotos,
        servicios:        servicios,
        total_pagado:     pagado.round,
        ganancia_neta:    g.sum { |f| f["ganancia_neta"].to_f }.round,
        comision_pibox:   g.sum { |f| f["comision_pibox"].to_f }.round,
        pagado_x_piloto:  pilotos.positive?   ? (pagado / pilotos).round   : 0,
        valor_x_servicio: servicios.positive? ? (pagado / servicios).round : 0,
        top_piloto:       top ? top[1].first["piloto"].to_s.strip : "",
        top_piloto_valor: top ? top[1].sum { |f| f["total_pagado_piloto"].to_f }.round : 0,
        top_ciudad:       top_ciudad ? top_ciudad[0] : "",
        var_abs:          previo ? (pagado - previo[:total_pagado]).round : nil,
        var_pct:          previo ? pct(previo[:total_pagado], pagado) : nil,
        var_serv_pct:     previo ? pct(previo[:servicios], servicios) : nil,
      }
      previo = fila
      fila
    end
  end

  # ── Histórico por piloto ───────────────────────────────────────────────────
  # Un renglón por piloto con su ganancia (Total Pagado) mes a mes, la variación
  # entre meses en valores y porcentaje, y la observación.
  def self.historico(filas)
    todos_los_meses = meses(filas)

    filas.group_by { |f| f["id_piloto"].to_s }.map do |id, fs|
      # Suma por mes: un piloto puede tener varias filas en el mismo mes (una
      # por tipo de vehículo).
      por_mes = fs.group_by { |f| f["mes"].to_s }.transform_values do |g|
        pagado    = g.sum { |f| f["total_pagado_piloto"].to_f }
        servicios = g.sum { |f| f["servicios"].to_i }
        {
          pagado:        pagado.round,
          servicios:     servicios,
          ganancia_neta: g.sum { |f| f["ganancia_neta"].to_f }.round,
          val_serv:      servicios.positive? ? (pagado / servicios).round : 0,
          vehiculo:      principal(g, "tipo_vehiculo"),
          ciudad:        principal(g, "ciudad"),
          cliente:       principal(g, "cliente_1"),
        }
      end

      activos = todos_los_meses.select { |m| por_mes.key?(m) }
      valores = activos.map { |m| por_mes[m][:pagado] }

      primero = activos.first
      ultimo  = activos.last
      mejor   = por_mes.max_by { |_, v| v[:pagado] }

      # Variación mes a mes, en el orden del rango completo (los meses sin
      # actividad quedan en nil para no inventar un 0 que no ocurrió).
      deltas = {}
      anterior = nil
      todos_los_meses.each do |m|
        v = por_mes[m]
        if v.nil?
          deltas[m] = nil
        else
          deltas[m] = anterior ? { abs: v[:pagado] - anterior[:pagado],
                                   pct: pct(anterior[:pagado], v[:pagado]) } : nil
          anterior = v
        end
      end

      {
        id_piloto:     id,
        piloto:        fs.map { |f| f["piloto"].to_s.strip }.reject(&:empty?).first.to_s,
        ciudad:        principal(fs, "ciudad"),
        vehiculos:     fs.map { |f| f["tipo_vehiculo"].to_s }.reject(&:empty?).uniq.sort.join(", "),
        por_mes:       por_mes,
        deltas:        deltas,
        total:         valores.sum,
        meses_activos: activos.size,
        meses_rango:   todos_los_meses.size,
        promedio:      activos.any? ? (valores.sum.to_f / activos.size).round : 0,
        primer_mes:    primero,
        ultimo_mes:    ultimo,
        var_abs:       (activos.size > 1 ? por_mes[ultimo][:pagado] - por_mes[primero][:pagado] : nil),
        var_pct:       (activos.size > 1 ? pct(por_mes[primero][:pagado], por_mes[ultimo][:pagado]) : nil),
        mejor_mes:     mejor ? mejor[0] : nil,
        mejor_valor:   mejor ? mejor[1][:pagado] : 0,
        observacion:   observacion(por_mes, activos, todos_los_meses),
      }
    end.sort_by { |h| -h[:total] }
  end

  # ── Observación ────────────────────────────────────────────────────────────
  # Se arma SOLO con lo que los datos muestran. La pregunta "por qué ganó más"
  # se responde con la única descomposición que el dato permite:
  #
  #     pagado = servicios × valor por servicio
  #
  # así que se compara cuánto se movió cada factor y se dice cuál pesó más. No
  # se infieren causas que no estén en la tabla (no hay dato de por qué le
  # asignaron más viajes), pero sí se marcan los cambios de vehículo, ciudad y
  # cliente principal, que es lo que suele explicarlo.
  def self.observacion(por_mes, activos, todos_los_meses)
    return "Sin actividad en el rango." if activos.empty?

    if activos.size == 1
      m = activos.first
      return "Solo activo en #{etiqueta_mes(m)} (#{por_mes[m][:servicios]} servicios). " \
             "Sin base de comparación para medir evolución."
    end

    ini, fin = por_mes[activos.first], por_mes[activos.last]
    partes   = []

    # 1. Tendencia y magnitud.
    dif  = fin[:pagado] - ini[:pagado]
    p    = pct(ini[:pagado], fin[:pagado])
    verbo = if dif.positive? then "Creció"
            elsif dif.negative? then "Cayó"
            else "Se mantuvo"
            end
    partes << if dif.zero?
                "#{verbo} en #{moneda(fin[:pagado])} entre #{etiqueta_mes(activos.first)} y #{etiqueta_mes(activos.last)}."
              else
                "#{verbo} #{p ? "#{p.abs.round(1)}% " : ''}" \
                "(#{moneda(ini[:pagado])} → #{moneda(fin[:pagado])}, #{dif.positive? ? '+' : ''}#{moneda(dif)}) " \
                "entre #{etiqueta_mes(activos.first)} y #{etiqueta_mes(activos.last)}."
              end

    # 2. Qué explica el movimiento: volumen o valor por servicio.
    unless dif.zero?
      p_serv = pct(ini[:servicios], fin[:servicios])
      p_val  = pct(ini[:val_serv],  fin[:val_serv])
      if p_serv && p_val
        motor = if p_serv.abs > p_val.abs * 1.5      then :servicios
                elsif p_val.abs > p_serv.abs * 1.5   then :valor
                else :ambos
                end
        detalle = "servicios #{signo(p_serv)}#{p_serv.round(1)}% " \
                  "(#{ini[:servicios]} → #{fin[:servicios]}), " \
                  "valor por servicio #{signo(p_val)}#{p_val.round(1)}% " \
                  "(#{moneda(ini[:val_serv])} → #{moneda(fin[:val_serv])})"
        partes << case motor
                  when :servicios then "Pesa sobre todo el volumen: #{detalle}."
                  when :valor     then "Pesa sobre todo el valor del servicio: #{detalle}."
                  else                 "Se movieron las dos puntas: #{detalle}."
                  end
      end
    end

    # 3. Pico.
    mejor = por_mes.max_by { |_, v| v[:pagado] }
    partes << "Mejor mes: #{etiqueta_mes(mejor[0])} (#{moneda(mejor[1][:pagado])})."

    # 4. Continuidad — un piloto que aparece y desaparece no es comparable con
    #    uno que estuvo todos los meses, aunque el % de variación se parezca.
    if activos.size < todos_los_meses.size
      faltan = todos_los_meses - activos
      partes << "Activo #{activos.size} de #{todos_los_meses.size} meses " \
                "(sin actividad en #{faltan.map { |m| etiqueta_mes(m) }.join(', ')})."
    else
      partes << "Activo los #{todos_los_meses.size} meses del rango."
    end

    # 5. Cambios de contexto que suelen explicar el salto.
    cambios = []
    cambios << "vehículo #{ini[:vehiculo]} → #{fin[:vehiculo]}" if distinto?(ini[:vehiculo], fin[:vehiculo])
    cambios << "ciudad #{ini[:ciudad]} → #{fin[:ciudad]}"       if distinto?(ini[:ciudad], fin[:ciudad])
    cambios << "cliente principal #{ini[:cliente]} → #{fin[:cliente]}" if distinto?(ini[:cliente], fin[:cliente])
    partes << "Cambió de #{cambios.join('; ')}." if cambios.any?

    partes.join(" ")
  end

  # ── Auxiliares ─────────────────────────────────────────────────────────────

  # Variación porcentual. nil cuando la base es 0: no existe el "% de aumento"
  # sobre cero, y devolver 0 o un infinito ensucia el promedio de la columna.
  def self.pct(base, valor)
    b = base.to_f
    return nil if b.zero?
    ((valor.to_f - b) / b.abs * 100.0).round(2)
  end

  def self.signo(v) = v.to_f.negative? ? "" : "+"

  def self.moneda(v)
    entero = v.to_f.round.abs
    signo  = v.to_f.negative? ? "-" : ""
    "#{signo}$#{entero.to_s.reverse.scan(/\d{1,3}/).join('.').reverse}"
  end

  def self.distinto?(a, b)
    a.to_s.strip != b.to_s.strip && !a.to_s.strip.empty? && !b.to_s.strip.empty?
  end

  # Valor de la columna que más plata concentra dentro del grupo (no el más
  # frecuente: interesa dónde está el dinero, no dónde hay más renglones).
  def self.principal(grupo, campo)
    g = grupo.group_by { |f| f[campo].to_s.strip }
             .max_by { |_, fs| fs.sum { |f| f["total_pagado_piloto"].to_f } }
    g ? g[0] : ""
  end
end
