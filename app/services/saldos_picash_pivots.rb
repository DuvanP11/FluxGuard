# app/services/saldos_picash_pivots.rb
# Cálculo de las tablas dinámicas de Confirmaciones de Saldos Picash a partir de
# las filas de BASE, con la definición leída de la plantilla (SaldosPicashPlantilla).
#
# Filas: Arrays de 20 valores en el orden de las columnas de BASE (= campos de la caché):
#   0 TYPE · 1 PICASH_TYPE · 2 TRANSACTION_TYPE · 3 TRANSACTION_ID · 4 ULTIMA_TX · 5 SALDO
#   6 SALDO_ACTUAL · 7 CURRENCY · 8 USER_ID · 9 NAME · 10 COMPANY_NAME · 11 ID_COMPANY
#   12 FECHA · 13 SERVICIOS · 14 TYPE_USER · 15 RESULTADO · 16 VALORES2 · 17 Empleados?
#   18 CRUCE · 19 KEY
#
# Replica a Excel: diseño tabular sin subtotales, filtros por elementos ocultos,
# elementos contraídos (sd=0) y orden por la suma cuando el campo tiene <autoSortScope>.
# Validado contra el Excel de agosto 2026 (mismos valores al centavo que Excel).
# Compatible con Ruby 2.6.

module SaldosPicashPivots
  module_function

  def clave(v)
    v.nil? ? "" : v
  end

  def filtrar(filas, pivot)
    visibles = {}
    (pivot.paginas + pivot.filas).each do |i|
      valores = filas.map { |f| clave(f[i]) }.uniq
      visibles[i] = pivot.campos[i].visibles(valores)
    end
    filas.select { |f| visibles.all? { |i, vis| vis.include?(clave(f[i])) } }
  end

  # Suma secuencial en el orden de los registros (Excel usa su propio orden interno:
  # coincide al centavo, puede diferir en los últimos bits).
  def suma(filas, i)
    filas.inject(0.0) { |acc, f| acc + f[i].to_f }
  end

  def ordenar(campo, valores, sumas)
    pos = campo.posiciones
    manual = valores.each_with_index.sort_by { |v, k| [pos.fetch(v, pos.size), k] }.map(&:first)
    return manual unless %w[ascending descending].include?(campo.sort)
    desc = campo.sort == "descending"
    if campo.por_valor
      manual.each_with_index.sort_by { |v, k| [desc ? -sumas[v] : sumas[v], k] }.map(&:first)
    else
      ord = manual.each_with_index.sort_by { |v, k| [v.to_s.downcase, k] }.map(&:first)
      desc ? ord.reverse : ord
    end
  end

  # → [filas_render, total]; cada fila: [etiqueta_nivel_0, …, etiqueta_nivel_n (nil si contraído), valor]
  def renderizar(filas, pivot)
    datos = filtrar(filas, pivot)
    vi    = pivot.dato_campo
    n     = pivot.filas.size
    out   = []
    rec = lambda do |sub, nivel, prefijo|
      i     = pivot.filas[nivel]
      campo = pivot.campos[i]
      grupos = {}
      sub.each { |f| (grupos[clave(f[i])] ||= []) << f }
      sumas = {}
      grupos.each { |v, g| sumas[v] = suma(g, vi) }
      ordenar(campo, grupos.keys, sumas).each do |v|
        g = grupos[v]
        etiqueta  = v == "" ? SaldosPicashPlantilla::VACIO : v
        expandido = campo.expandido?(v)
        if nivel == n - 1 || !expandido
          out << (prefijo + [etiqueta] + [nil] * (n - nivel - 1) + [suma(g, vi)])
        else
          rec.call(g, nivel + 1, prefijo + [etiqueta])
        end
      end
    end
    rec.call(datos, 0, []) unless datos.empty?
    [out, suma(datos, vi)]
  end

  # Detalle de un grupo: filas del pivot que caen en las etiquetas dadas para los primeros niveles,
  # agregadas por los niveles siguientes (p. ej. NAME/USER_ID). → [[etiquetas…, valor], …] por |valor| desc.
  def detalle(filas, pivot, etiquetas, limite = 500)
    datos = filtrar(filas, pivot)
    etiquetas.each_with_index do |e, k|
      i = pivot.filas[k]
      objetivo = e == SaldosPicashPlantilla::VACIO ? "" : e
      datos = datos.select { |f| clave(f[i]) == objetivo }
    end
    niveles = pivot.filas.drop(etiquetas.size)
    vi = pivot.dato_campo
    grupos = {}
    datos.each { |f| (grupos[niveles.map { |i| clave(f[i]) }] ||= []) << f }
    res = grupos.map { |k, g| k + [suma(g, vi)] }
    [res.sort_by { |r| -r.last.abs }.first(limite), res.size]
  end
end
