# app/services/reporte_ops_cv_filtros.rb
#
# v3.3.157 — Filtros en memoria del Reporte OPS CV, en UN solo lugar.
#
# La consulta de ClickHouse trae el rango completo y los filtros (estado,
# Same Day / Next Day, ciudad, relanzado) se aplican sobre las filas ya
# cargadas. Antes la misma lógica estaba copiada en el controller y en los
# dos builders de Excel: un filtro nuevo había que agregarlo tres veces y era
# fácil que la tabla y el archivo no coincidieran.
#
# Se aplica tanto a las filas crudas de ClickHouse como a las normalizadas
# por el controller: los cuatro campos que mira se llaman igual en las dos.
module ReporteOpsCvFiltros
  module_function

  # relanzado: "si" → solo servicios que vienen de un relanzamiento,
  #            "no" → solo los que no, "" → todos.
  def aplicar(rows, estado: "", next_day: "", ciudad: "", relanzado: "")
    estado    = estado.to_s.strip
    next_day  = next_day.to_s.strip
    ciudad    = ciudad.to_s.strip
    relanzado = normalizar_relanzado(relanzado)

    rows = rows.select { |r| r["estado"].to_s == estado }     unless estado.empty?
    rows = rows.select { |r| r["next_day"].to_s == next_day } unless next_day.empty?
    unless ciudad.empty?
      c_low = ciudad.downcase
      rows = rows.select { |r| r["ciudad"].to_s.downcase.include?(c_low) }
    end
    case relanzado
    when "si" then rows = rows.select { |r| !r["relanzamiento"].to_s.empty? }
    when "no" then rows = rows.select { |r| r["relanzamiento"].to_s.empty? }
    end
    rows
  end

  # Acepta lo que mande el front ("si", "sí", "SI", "no"); cualquier otra
  # cosa = sin filtro, para que un valor raro no deje la tabla vacía.
  def normalizar_relanzado(v)
    s = v.to_s.strip.downcase
    s = "si" if s == "sí"
    %w[si no].include?(s) ? s : ""
  end
end
