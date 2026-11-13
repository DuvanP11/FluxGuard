# app/services/campanas_novedades_informe_builder.rb
# Informe gerencial de "Pagado bien vs no debió pagarse" (Campañas Activas →
# Pilotos Ganadores): todo lo que Monitoreo registró como pagos de campañas que
# no debieron hacerse.
#
# Recibe lo que el front YA calculó con los filtros en pantalla (mismo cruce
# piloto + campaña, mismos KPIs y la misma tendencia que se ven) y lo arma en
# 4 hojas:
#   1. Resumen     — período/filtros, KPIs, hallazgos en texto, tendencia
#                    mensual con gráfico, top campañas y top motivos.
#   2. Por campaña — novedades, pilotos y valor no debido por campaña.
#   3. Por piloto  — lo mismo por piloto; marca los reincidentes (más de una
#                    campaña o más de un mes de revisión).
#   4. Detalle     — una fila por novedad VIGENTE (la más reciente por mes +
#                    piloto + campaña), con su cruce contra el rango.
#
# Los valores no se convierten entre monedas: los agregados van por moneda.
# Devuelve { data:, filename:, mimetype: } para ApplicationController#send_xlsx.

require "caxlsx"

class CampanasNovedadesInformeBuilder
  COLORS = {
    morado:    "5B21B6",
    morado_dk: "3B0764",
    morado_lt: "EDE9F5",
    white:     "FFFFFF",
    gris_hdr:  "4B5563",
    gris_txt:  "6B7280",
    rojo_lt:   "FEE2E2",
    rojo:      "991B1B",
    rojo_bar:  "EF4444",
    verde_lt:  "DCFCE7",
    verde:     "065F46",
    verde_bar: "22C55E",
    ambar_lt:  "FEF3C7",
    ambar:     "92400E",
    border:    "B0B0B0",
  }.freeze

  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze
  MONEY     = "#,##0".freeze
  PCT       = "0.00%".freeze
  TOP_N     = 10

  def initialize(payload, usuario: nil)
    @p       = payload.to_h
    @usuario = usuario.to_s
    @kpis    = (@p["kpis"] || {}).to_h
    @rango   = (@p["rango"] || {}).to_h
    @filtros = (@p["filtros"] || {}).to_h
    @tend    = Array(@p["tendencia"]).map(&:to_h)
    @nov     = Array(@p["novedades"]).map(&:to_h)
  end

  attr_reader :nov

  def xlsx
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb = pkg.workbook
    init_styles(wb)

    hoja_resumen(wb)
    hoja_por_campana(wb)
    hoja_por_piloto(wb)
    hoja_detalle(wb)

    {
      data:     pkg.to_stream.read,
      filename: "Informe_Gerencial_Novedades_Campanas_#{@rango['desde']}_#{@rango['hasta']}_#{Time.now.strftime('%Y%m%d_%H%M')}.xlsx",
      mimetype: XLSX_MIME,
    }
  end

  # ── agregados (públicos para poder verificarlos) ───────────────────────────

  def por_campana
    agrupar(@nov) { |r| [r["id_campana"].to_s, moneda(r)] }.map do |(id, mon), rs|
      { id: id, nombre: primero(rs, "nombre_campana"), moneda: mon, novedades: rs.size,
        cruzadas: rs.count { |r| r["cruza"] == true },
        pilotos: rs.map { |r| r["driver_id"].to_s }.uniq.size,
        valor: rs.sum { |r| num(r["valor_pagado"]) } }
    end.sort_by { |h| -h[:valor] }
  end

  def por_piloto
    agrupar(@nov) { |r| [r["driver_id"].to_s, moneda(r)] }.map do |(id, mon), rs|
      camps = rs.map { |r| r["id_campana"].to_s }.uniq
      meses = rs.map { |r| r["mes_revision"].to_s }.uniq.sort
      { id: id, nombre: primero(rs, "nombre_piloto"), moneda: mon, novedades: rs.size,
        campanas: camps.size, meses: meses, reincidente: camps.size > 1 || meses.size > 1,
        valor: rs.sum { |r| num(r["valor_pagado"]) } }
    end.sort_by { |h| [-h[:valor], -h[:novedades]] }
  end

  # Motivo = la observación, agrupada sin mayúsculas ni espacios de más.
  def por_motivo
    agrupar(@nov) { |r| motivo_clave(r["observaciones"]) }.map do |clave, rs|
      { motivo: clave.empty? ? "(sin observación)" : primero(rs, "observaciones").strip,
        novedades: rs.size, valor: rs.sum { |r| num(r["valor_pagado"]) } }
    end.sort_by { |h| [-h[:novedades], -h[:valor]] }
  end

  def hallazgos
    out = []
    mon = moneda_kpis
    if @p["cruzado"]
      out << "Se pagaron #{dinero(@kpis['no_debio'], mon)} en campañas que no debieron pagarse: " \
             "el #{pct_txt(@kpis['pct'])} de lo pagado en el período (#{dinero(@kpis['pagado'], mon)})."
    end
    pil  = @nov.map { |r| r["driver_id"].to_s }.uniq.size
    camp = @nov.map { |r| r["id_campana"].to_s }.uniq.size
    out << "#{entero(@nov.size)} novedad(es) vigentes de #{entero(pil)} piloto(s) en #{entero(camp)} campaña(s)."
    if (c = por_campana.first)
      tot = por_campana.select { |h| h[:moneda] == c[:moneda] }.sum { |h| h[:valor] }
      share = tot > 0 ? c[:valor] / tot : 0
      out << "La campaña con más valor no debido es «#{c[:nombre].presence || c[:id]}»: " \
             "#{dinero(c[:valor], c[:moneda])} (#{pct_txt(share * 100)} del total con novedad, #{entero(c[:pilotos])} piloto(s))."
    end
    if (m = por_motivo.first)
      out << "Motivo más frecuente: «#{m[:motivo]}» (#{entero(m[:novedades])} novedad(es))."
    end
    reinc = por_piloto.count { |h| h[:reincidente] }
    out << "#{entero(reinc)} piloto(s) reincidente(s): con novedad en más de una campaña o mes." if reinc > 0
    sin = @nov.select { |r| r["cruza"] == false }
    if @p["cruzado"] && sin.any?
      out << "#{entero(sin.size)} novedad(es) por #{dinero(sin.sum { |r| num(r['valor_pagado']) }, mon)} " \
             "no tienen pago en el período/filtros consultados: no entran en el % y conviene revisarlas."
    end
    con_dato = @tend.select { |t| num(t["pagado"]) > 0 }
    if con_dato.size >= 2
      a, b = con_dato[-2], con_dato[-1]
      pa, pb = num(a["pct"]), num(b["pct"])
      dir = pb > pa ? "subió" : pb < pa ? "bajó" : "se mantuvo"
      out << "El % con novedad #{dir} de #{pct_txt(pa)} (#{a['mes']}) a #{pct_txt(pb)} (#{b['mes']})."
    end
    out << "Hay novedades en más de una moneda: los totales por campaña y piloto van separados por moneda." if monedas.size > 1
    out
  end

  private

  # ── Hoja 1: Resumen ───────────────────────────────────────────────────────

  def hoja_resumen(wb)
    wb.add_worksheet(name: "Resumen") do |ws|
      ws.sheet_view.show_grid_lines = false
      ws.column_widths(46, 20, 20, 20, 20)
      mon = moneda_kpis

      ws.add_row(["Informe gerencial — Pagos de campañas que no debieron pagarse", nil, nil, nil, nil],
                 style: Array.new(5, @s[:titulo]), height: 32)
      ws.merge_cells("A1:E1")
      ws.add_row([subtitulo, nil, nil, nil, nil], style: Array.new(5, @s[:subtitulo]), height: 20)
      ws.merge_cells("A2:E2")
      ws.add_row([])

      seccion(ws, "Indicadores del período")
      if @p["cruzado"]
        kpi(ws, "Pagado en general (valor real, neto de reversiones)", num(@kpis["pagado"]),  @s[:k_money])
        kpi(ws, "No debió pagarse",                                    num(@kpis["no_debio"]), @s[:k_rojo])
        kpi(ws, "Pagado bien",                                         num(@kpis["bien"]),     @s[:k_verde])
        kpi(ws, "% con novedad (sobre el pagado en general)",          num(@kpis["pct"]) / 100.0, @s[:k_pct])
        kpi(ws, "Novedades cruzadas con pagos del período",            num(@kpis["cruzan"]).to_i, @s[:k_int])
        kpi(ws, "Novedades sin pago en el período",                    num(@kpis["sin_cruce"]).to_i, @s[:k_int])
      else
        ws.add_row(["No se había consultado un rango de pagos: el informe trae las novedades sin cruce.", nil, nil, nil, nil],
                   style: Array.new(5, @s[:aviso]))
        ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      end
      kpi(ws, "Novedades vigentes en el informe", @nov.size, @s[:k_int])
      kpi(ws, "Pilotos involucrados",  @nov.map { |r| r["driver_id"].to_s }.uniq.size,  @s[:k_int])
      kpi(ws, "Campañas involucradas", @nov.map { |r| r["id_campana"].to_s }.uniq.size, @s[:k_int])
      ws.add_row(["Valores en #{mon}#{monedas.size > 1 ? ' (hay varias monedas: ver hojas por campaña y piloto)' : ''}.",
                  nil, nil, nil, nil], style: Array.new(5, @s[:nota]))
      ws.add_row([])

      seccion(ws, "Hallazgos clave")
      hallazgos.each do |h|
        ws.add_row(["•  #{h}", nil, nil, nil, nil], style: Array.new(5, @s[:hallazgo]), height: 32)
        ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      end
      ws.add_row([])

      tendencia(ws) if @tend.any?

      seccion(ws, "Top #{TOP_N} campañas por valor no debido")
      ws.add_row(["Campaña", "Moneda", "Novedades", "Pilotos", "Valor no debido"], style: Array.new(5, @s[:hdr]))
      por_campana.first(TOP_N).each do |c|
        ws.add_row([c[:nombre].presence || c[:id], c[:moneda], c[:novedades], c[:pilotos], c[:valor]],
                   style: [@s[:celda], @s[:centro], @s[:entero], @s[:entero], @s[:money]])
      end
      ws.add_row([])

      seccion(ws, "Top #{TOP_N} motivos (observaciones)")
      ws.add_row(["Motivo", "Novedades", "Valor", nil, nil], style: [@s[:hdr], @s[:hdr], @s[:hdr], nil, nil])
      por_motivo.first(TOP_N).each do |m|
        ws.add_row([m[:motivo], m[:novedades], m[:valor], nil, nil], style: [@s[:celda], @s[:entero], @s[:money], nil, nil])
      end
    end
  end

  def tendencia(ws)
    mon = @p["tendencia_moneda"].to_s.presence || "COP"
    seccion(ws, "Tendencia mensual (#{mon}) — por mes de revisión")
    cab = ws.rows.size + 1
    ws.add_row(["Mes", "Pagado en general", "No debió pagarse", "Pagado bien", "% con novedad"], style: Array.new(5, @s[:hdr]))
    @tend.each do |t|
      p = num(t["pagado"])
      ws.add_row([t["mes"].to_s, p, num(t["no_debio"]), num(t["bien"]), p > 0 ? num(t["no_debio"]) / p : nil],
                 style: [@s[:centro], @s[:money], @s[:money_rojo], @s[:money], @s[:pct]])
    end
    ini, fin = cab + 1, ws.rows.size
    ws.add_row([])

    alto = 18
    ws.add_chart(Axlsx::BarChart, start_at: [0, ws.rows.size], end_at: [5, ws.rows.size + alto],
                 title: "Pagado bien vs no debió pagarse (#{mon})") do |ch|
      ch.bar_dir  = :col
      ch.grouping = :stacked
      ch.overlap  = 100
      ch.gap_width = 60
      ch.add_series(data: ws["D#{ini}:D#{fin}"], labels: ws["A#{ini}:A#{fin}"],
                    title: ws["D#{cab}"], colors: [COLORS[:verde_bar]] * (fin - ini + 1))
      ch.add_series(data: ws["C#{ini}:C#{fin}"], labels: ws["A#{ini}:A#{fin}"],
                    title: ws["C#{cab}"], colors: [COLORS[:rojo_bar]] * (fin - ini + 1))
      ch.valAxis.format_code = MONEY
      ch.legend_position = :b
    end
    (alto + 1).times { ws.add_row([]) }
  end

  # ── Hoja 2: Por campaña ───────────────────────────────────────────────────

  def hoja_por_campana(wb)
    wb.add_worksheet(name: "Por campaña") do |ws|
      ws.add_row(["Campaña", "ID campaña", "Moneda", "Novedades", "Cruzadas con pagos", "Pilotos", "Valor no debido", "% del total (moneda)"],
                 style: Array.new(8, @s[:hdr]), height: 30)
      tot = Hash.new(0.0)
      por_campana.each { |c| tot[c[:moneda]] += c[:valor] }
      por_campana.each do |c|
        ws.add_row([c[:nombre], c[:id], c[:moneda], c[:novedades], c[:cruzadas], c[:pilotos], c[:valor],
                    tot[c[:moneda]] > 0 ? c[:valor] / tot[c[:moneda]] : 0],
                   style: [@s[:celda], @s[:texto], @s[:centro], @s[:entero], @s[:entero], @s[:entero], @s[:money], @s[:pct]],
                   types: [:string, :string, :string, :integer, :integer, :integer, :float, :float])
      end
      ws.column_widths(48, 28, 9, 12, 14, 10, 18, 14)
      ws.auto_filter = "A1:H#{[ws.rows.size, 1].max}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
    end
  end

  # ── Hoja 3: Por piloto ────────────────────────────────────────────────────

  def hoja_por_piloto(wb)
    wb.add_worksheet(name: "Por piloto") do |ws|
      ws.add_row(["Piloto", "ID piloto", "Moneda", "Novedades", "Campañas", "Meses de revisión", "Reincidente", "Valor no debido"],
                 style: Array.new(8, @s[:hdr]), height: 30)
      por_piloto.each do |h|
        ws.add_row([h[:nombre], h[:id], h[:moneda], h[:novedades], h[:campanas], h[:meses].join(", "),
                    h[:reincidente] ? "Sí" : "No", h[:valor]],
                   style: [@s[:celda], @s[:texto], @s[:centro], @s[:entero], @s[:entero], @s[:celda],
                           h[:reincidente] ? @s[:si] : @s[:centro], @s[:money]],
                   types: [:string, :string, :string, :integer, :integer, :string, :string, :float])
      end
      ws.column_widths(34, 28, 9, 12, 11, 22, 12, 18)
      ws.auto_filter = "A1:H#{[ws.rows.size, 1].max}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
    end
  end

  # ── Hoja 4: Detalle ───────────────────────────────────────────────────────

  def hoja_detalle(wb)
    wb.add_worksheet(name: "Detalle") do |ws|
      ws.add_row(["Mes revisión", "Piloto", "ID piloto", "Campaña", "ID campaña", "Moneda", "Valor pagado",
                  "Fecha del pago", "Observaciones", "Cruce con el período", "Pagado real al piloto en la campaña",
                  "Registró", "Registrado"],
                 style: Array.new(13, @s[:hdr]), height: 30)
      @nov.sort_by { |r| [r["mes_revision"].to_s, r["nombre_campana"].to_s, r["nombre_piloto"].to_s] }.each do |r|
        cruce, st = case r["cruza"]
                    when true  then ["Cruza", @s[:si_ok]]
                    when false then ["Sin pago en el período", @s[:ambar]]
                    else            ["Sin consultar", @s[:centro]]
                    end
        ws.add_row([r["mes_revision"].to_s, r["nombre_piloto"].to_s, r["driver_id"].to_s, r["nombre_campana"].to_s,
                    r["id_campana"].to_s, moneda(r), num(r["valor_pagado"]), r["fecha_pago"].to_s,
                    r["observaciones"].to_s, cruce, r["pagado_real"].nil? ? nil : num(r["pagado_real"]),
                    r["usuario"].to_s, r["registrado_en"].to_s],
                   style: [@s[:centro], @s[:celda], @s[:texto], @s[:celda], @s[:texto], @s[:centro], @s[:money],
                           @s[:centro], @s[:celda_wrap], st, @s[:money], @s[:celda], @s[:centro]],
                   types: [:string, :string, :string, :string, :string, :string, :float, :string,
                           :string, :string, :float, :string, :string])
      end
      ws.column_widths(12, 30, 27, 40, 27, 9, 14, 13, 44, 20, 18, 14, 19)
      ws.auto_filter = "A1:M#{[ws.rows.size, 1].max}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  def seccion(ws, txt)
    ws.add_row([txt, nil, nil, nil, nil], style: Array.new(5, @s[:seccion]), height: 22)
    ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
  end

  def kpi(ws, label, valor, estilo)
    ws.add_row([label, valor, nil, nil, nil], style: [@s[:k_label], estilo, nil, nil, nil], height: 20)
  end

  def subtitulo
    f = []
    f << "Período de pagos: #{@rango['desde']} → #{@rango['hasta']}" if @rango["desde"].present?
    f << "Mes de revisión: #{@filtros['mes_revision'].presence || 'Todos'}"
    f << "País: #{@filtros['pais']}" if @filtros["pais"].present?
    f << "Moneda: #{@filtros['moneda']}" if @filtros["moneda"].present?
    f << "Campaña: #{@filtros['campana']}" if @filtros["campana"].present?
    f << "Generado #{Time.now.strftime('%Y-%m-%d %H:%M')}#{@usuario.empty? ? '' : " por #{@usuario}"}"
    f.join("  ·  ")
  end

  def agrupar(rows, &key) = rows.group_by(&key)
  def primero(rs, campo) = (rs.map { |r| r[campo].to_s }.find { |v| !v.strip.empty? } || "")
  def moneda(r) = r["moneda"].to_s.presence || "COP"
  def monedas = @nov.map { |r| moneda(r) }.uniq
  def moneda_kpis = @filtros["moneda"].to_s.presence || (monedas.size == 1 ? monedas.first : "COP")
  def motivo_clave(s) = s.to_s.strip.downcase.gsub(/\s+/, " ")

  def num(v)
    return 0.0 if v.nil?
    return v.to_f if v.is_a?(Numeric)
    Float(v.to_s)
  rescue ArgumentError
    0.0
  end

  def entero(n) = n.to_i.to_s.reverse.scan(/\d{1,3}/).join(".").reverse
  def dinero(v, mon) = "$#{entero(num(v).round)} #{mon}"
  def pct_txt(v) = "#{format('%.2f', num(v)).tr('.', ',')}%"

  def init_styles(wb)
    s = wb.styles
    b = { style: :thin, color: COLORS[:border] }
    @s = {
      titulo:     s.add_style(b: true, sz: 16, fg_color: COLORS[:white], bg_color: COLORS[:morado],
                              alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      subtitulo:  s.add_style(sz: 10, fg_color: COLORS[:white], bg_color: COLORS[:morado_dk],
                              alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      seccion:    s.add_style(b: true, sz: 12, bg_color: COLORS[:morado_lt],
                              alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: b),
      hdr:        s.add_style(b: true, fg_color: COLORS[:white], bg_color: COLORS[:gris_hdr],
                              alignment: { horizontal: :center, vertical: :center, wrap_text: true }, border: b),
      celda:      s.add_style(alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: b),
      celda_wrap: s.add_style(alignment: { horizontal: :left, vertical: :top, wrap_text: true }, border: b),
      texto:      s.add_style(format_code: "@", alignment: { horizontal: :left, vertical: :center }, border: b),
      centro:     s.add_style(alignment: { horizontal: :center, vertical: :center }, border: b),
      entero:     s.add_style(format_code: "#,##0", alignment: { horizontal: :right, vertical: :center }, border: b),
      money:      s.add_style(format_code: MONEY, alignment: { horizontal: :right, vertical: :center }, border: b),
      money_rojo: s.add_style(format_code: MONEY, fg_color: COLORS[:rojo], b: true,
                              alignment: { horizontal: :right, vertical: :center }, border: b),
      pct:        s.add_style(format_code: PCT, alignment: { horizontal: :right, vertical: :center }, border: b),
      k_label:    s.add_style(fg_color: COLORS[:gris_hdr], alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: b),
      k_money:    s.add_style(b: true, sz: 13, fg_color: COLORS[:morado], format_code: MONEY,
                              alignment: { horizontal: :right, vertical: :center }, border: b),
      k_rojo:     s.add_style(b: true, sz: 13, fg_color: COLORS[:rojo], bg_color: COLORS[:rojo_lt], format_code: MONEY,
                              alignment: { horizontal: :right, vertical: :center }, border: b),
      k_verde:    s.add_style(b: true, sz: 13, fg_color: COLORS[:verde], bg_color: COLORS[:verde_lt], format_code: MONEY,
                              alignment: { horizontal: :right, vertical: :center }, border: b),
      k_pct:      s.add_style(b: true, sz: 13, fg_color: COLORS[:rojo], format_code: PCT,
                              alignment: { horizontal: :right, vertical: :center }, border: b),
      k_int:      s.add_style(b: true, sz: 13, format_code: "#,##0",
                              alignment: { horizontal: :right, vertical: :center }, border: b),
      hallazgo:   s.add_style(alignment: { horizontal: :left, vertical: :center, wrap_text: true, indent: 1 }),
      nota:       s.add_style(i: true, sz: 9, fg_color: COLORS[:gris_txt]),
      aviso:      s.add_style(bg_color: COLORS[:ambar_lt], fg_color: COLORS[:ambar],
                              alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      si:         s.add_style(b: true, bg_color: COLORS[:rojo_lt], fg_color: COLORS[:rojo],
                              alignment: { horizontal: :center, vertical: :center }, border: b),
      si_ok:      s.add_style(bg_color: COLORS[:verde_lt], fg_color: COLORS[:verde],
                              alignment: { horizontal: :center, vertical: :center }, border: b),
      ambar:      s.add_style(bg_color: COLORS[:ambar_lt], fg_color: COLORS[:ambar],
                              alignment: { horizontal: :center, vertical: :center }, border: b),
    }
  end
end
