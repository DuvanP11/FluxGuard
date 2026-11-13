# app/services/informe_cash_out_excel_builder.rb
# Informe Cash Out (Daviplata Colombia) — el mismo libro que se enviaba a mano,
# ahora generado desde el portal. Tres hojas:
#
#   TD        — tablero: banda de título, tarjetas KPI, una sección por jornada
#               (tabla de categorías + gráfico de columnas 3D).
#   Drivers   — un retiro por fila. Mañana en A:G, tarde en K:Q.
#               Recuadro "RESUMEN JORNADA" con las fórmulas de siempre (I3..I7 / S3..S7).
#   Comercios — retiros de compañías. Mañana en A:D, tarde en H:K. Totales en F3 / M3.
#   RECHAZOS  — (v3.3.174, al final) retiros rechazados dentro de la ventana de
#               cada jornada, con su reembolso. Ver hoja_rechazos.
#
# Los valores de TD se escriben como NÚMEROS (no fórmulas) para que el informe se
# vea completo en la previsualización del correo, sin abrirlo en Excel. Las
# fórmulas siguen en Drivers y Comercios, que son las hojas de trabajo.
#
# PIBOX es el ajuste: absorbe la diferencia para que las categorías sumen exacto
# el total de retiros de la jornada (el "maquillaje" que se hacía a mano).
#
# Entrada:  InformeCashOutExcelBuilder.build(fecha:, secciones:)
#   secciones = [{ jornada:, titulo:, desde:, hasta:, drivers:, comercios:,
#                  categorias:, total:, empleados:, pibox: }, ...]
require "caxlsx"

class InformeCashOutExcelBuilder
  # ── Paleta (misma del informe manual) ──
  NAVY        = "1F3864".freeze   # banda superior del tablero
  AZUL        = "2E75B6".freeze   # Azul, Énfasis 1, Oscuro 25%  → jornada mañana
  NARANJA     = "C55A11".freeze   # Naranja, Énfasis 2, Oscuro 25% → jornada tarde
  VERDE       = "548235".freeze
  MORADO      = "7030A0".freeze
  GRIS_TITULO = "E7E6E6".freeze   # casillas combinadas de Drivers/Comercios
  GRIS_BANDA  = "F7F9FC".freeze   # filas alternas
  GRIS_BORDE  = "D9D9D9".freeze
  GRIS_TEXTO  = "595959".freeze
  CARD_FONDO  = "F2F5FA".freeze
  CARD_BORDE  = "C6D2E4".freeze
  AZUL_CL80   = "D6DCE4".freeze
  VERDE_CL60  = "C5E0B4".freeze
  NARANJA_CL80 = "FCE4D6".freeze
  LAVANDA     = "CDACE6".freeze
  AZUL5_CL80  = "DDEBF7".freeze
  BLANCO      = "FFFFFF".freeze
  NEGRO       = "000000".freeze

  # ⚠️ Los format_code NO pueden llevar comillas dobles: caxlsx escribe el
  # atributo XML sin escaparlas (`formatCode="..."`) y el archivo queda mal
  # formado. En los formatos de Excel `\$` es equivalente a `"$"`, así que se
  # escapa con backslash y se ve exactamente igual.
  COP_FMT = '_(\$\ * #,##0_);_(\$\ * \(#,##0\);_(\$\ * \-??_);_(@_)'.freeze
  COP_TD  = '\$\ #,##0'.freeze

  ENCABEZADOS_DRIVERS   = ["NOMBRE", "VALOR", "CONSECUTIVO", "PASSENGER ID", "SCORE", "KEY", "TIPO DE USUARIO"].freeze
  ENCABEZADOS_COMERCIOS = ["NOMBRE", "VALOR", "CONSECUTIVO", "COMPANY ID"].freeze

  # Etiquetas del recuadro de totales de la hoja Drivers: [fila, texto, relleno]
  ETIQUETAS_RESUMEN = [
    [3, "Retiros drivers",   AZUL_CL80],
    [4, "Retiros comercios", VERDE_CL60],
    [5, "Total jornada",     NARANJA_CL80],
    [7, "Solo empleados",    LAVANDA],
  ].freeze

  ANCHOS_DRIVERS   = [38, 14, 15, 27, 8.5, 11, 17, 24, 16, 4, 38, 14, 15, 27, 8.5, 11, 17, 24, 16, 4].freeze
  ANCHOS_COMERCIOS = [34, 14, 15, 27, 22, 16, 4, 34, 14, 15, 27, 22, 16].freeze
  ANCHOS_TD        = [3, 15.5, 15.5, 15.5, 15.5, 15.5, 15.5, 15.5, 15.5, 15.5, 15.5, 3].freeze

  TD_COL        = 2   # B — donde arrancan tarjetas y tablas
  TD_ULTIMA_COL = 11  # K — ancho útil del tablero
  TD_PIE        = 52

  # Ubicación de cada bloque según la jornada.
  LAYOUT = {
    "manana" => {
      drivers_col: 1, drivers_total_col: 9,      # A..G  · etiquetas H · valores I
      comercios_col: 1, comercios_total_col: 6,  # A..D  · etiquetas E · valores F
      color: AZUL, ref_comercios: "F3",
      td_fila_titulo: 8, td_chart_fila: 12, td_chart_fila_fin: 28,
    },
    "tarde" => {
      drivers_col: 11, drivers_total_col: 19,    # K..Q  · etiquetas R · valores S
      comercios_col: 8, comercios_total_col: 13, # H..K  · etiquetas L · valores M
      color: NARANJA, ref_comercios: "M3",
      td_fila_titulo: 30, td_chart_fila: 34, td_chart_fila_fin: 50,
    },
  }.freeze

  def self.build(fecha:, secciones:, consolidado: nil)
    new(fecha, secciones, consolidado).call
  end

  def initialize(fecha, secciones, consolidado = nil)
    @fecha       = fecha
    @secciones   = secciones
    @consolidado = consolidado
    # Un rango custom se dibuja en el bloque de la mañana (es el bloque "grande").
    @secciones.each { |s| s[:slot] = (s[:jornada] == "tarde" ? "tarde" : "manana") }
  end

  def call
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb = pkg.workbook
    # caxlsx 4.x trae escape_formulas=true por defecto (defensa anti-inyección):
    # eso hace que is_formula? sea false y TODA celda "=..." se escriba como
    # texto (además, al no ser fórmula entra a la tabla de shared strings). Por
    # eso el recuadro RESUMEN JORNADA mostraba "=SUM(B:B)*-1" literal en vez del
    # total. Los datos son internos y de confianza, así que lo desactivamos para
    # que Excel calcule. Ver también comisiones_recaudo / estado_cuenta.
    wb.escape_formulas = false
    init_styles(wb)

    hoja_td(wb)
    hoja_drivers(wb)
    hoja_comercios(wb)
    # Van al final para no correr de lugar las tres hojas de siempre: quien abre
    # el libro sigue cayendo en TD.
    if @consolidado
      hoja_origen(wb)
      hoja_origen_detalle(wb)
    end
    hoja_rechazos(wb)

    pkg.to_stream.read
  end

  private

  def seccion(slot)
    @secciones.find { |s| s[:slot] == slot }
  end

  # ══════════════════════════════════════════════════════════════════════
  # Estilos
  # ══════════════════════════════════════════════════════════════════════

  def init_styles(wb)
    s = wb.styles
    borde = { style: :thin, color: GRIS_BORDE }
    @st = {
      banda:     s.add_style(bg_color: NAVY),
      titulo:    s.add_style(b: true, sz: 18, fg_color: BLANCO, bg_color: NAVY,
                             alignment: { horizontal: :center, vertical: :center }),
      subtitulo: s.add_style(sz: 10, fg_color: GRIS_TEXTO, bg_color: GRIS_BANDA,
                             alignment: { horizontal: :center, vertical: :center }),
      pie:       s.add_style(sz: 8, i: true, fg_color: GRIS_TEXTO,
                             alignment: { horizontal: :center, vertical: :center }),
      # tarjetas KPI (una variante por color)
      cab_gris:  s.add_style(b: true, alignment: { horizontal: :center, vertical: :center },
                             bg_color: GRIS_TITULO, border: borde),
      dato:      s.add_style(b: true, sz: 12, format_code: COP_TD, border: borde,
                             alignment: { horizontal: :center, vertical: :center }),
      # Drivers / Comercios
      titulo_hoja: s.add_style(b: true, sz: 12, bg_color: GRIS_TITULO,
                               alignment: { horizontal: :center, vertical: :center }),
      celda:      s.add_style(sz: 10, border: borde, alignment: { horizontal: :left, vertical: :center }),
      celda_c:    s.add_style(sz: 10, border: borde, alignment: { horizontal: :center, vertical: :center }),
      celda_money: s.add_style(sz: 10, border: borde, format_code: COP_FMT,
                               alignment: { horizontal: :right, vertical: :center }),
      celda_num:  s.add_style(sz: 10, border: borde, format_code: "0",
                              alignment: { horizontal: :center, vertical: :center }),
      celda_b:      s.add_style(sz: 10, bg_color: GRIS_BANDA, border: borde, alignment: { horizontal: :left, vertical: :center }),
      celda_c_b:    s.add_style(sz: 10, bg_color: GRIS_BANDA, border: borde, alignment: { horizontal: :center, vertical: :center }),
      celda_money_b: s.add_style(sz: 10, bg_color: GRIS_BANDA, border: borde, format_code: COP_FMT,
                                 alignment: { horizontal: :right, vertical: :center }),
      celda_num_b:  s.add_style(sz: 10, bg_color: GRIS_BANDA, border: borde, format_code: "0",
                                alignment: { horizontal: :center, vertical: :center }),
      etiqueta:   s.add_style(sz: 10, fg_color: GRIS_TEXTO, border: borde,
                              alignment: { horizontal: :right, vertical: :center }),
    }
    # encabezados y títulos de sección: uno por color de jornada
    [AZUL, NARANJA].each do |color|
      @st["hdr_#{color}"] = s.add_style(b: true, sz: 10, fg_color: BLANCO, bg_color: color,
                                        alignment: { horizontal: :center, vertical: :center }, border: borde)
      @st["sec_#{color}"] = s.add_style(b: true, sz: 12, fg_color: BLANCO, bg_color: color,
                                        alignment: { horizontal: :left, vertical: :center, indent: 1 })
      @st["dato_tot_#{color}"] = s.add_style(b: true, sz: 12, fg_color: color, bg_color: GRIS_BANDA,
                                             format_code: COP_TD, border: borde,
                                             alignment: { horizontal: :center, vertical: :center })
    end
    [NAVY, AZUL, NARANJA, VERDE, MORADO].each do |color|
      @st["kpi_lbl_#{color}"] = s.add_style(b: true, sz: 9, fg_color: BLANCO, bg_color: color,
                                            alignment: { horizontal: :center, vertical: :center },
                                            border: { style: :thin, color: color })
      @st["kpi_val_#{color}"] = s.add_style(b: true, sz: 15, fg_color: color, bg_color: CARD_FONDO,
                                            format_code: COP_TD,
                                            alignment: { horizontal: :center, vertical: :center },
                                            border: { style: :thin, color: CARD_BORDE })
      # v3.3.147: igual que kpi_val_* pero SIN formato de moneda. Las tarjetas
      # del bloque de campañas muestran dos conteos (pilotos y movimientos) y
      # con COP_TD salían como "$ 20" y "$ 123".
      @st["kpi_cnt_#{color}"] = s.add_style(b: true, sz: 15, fg_color: color, bg_color: CARD_FONDO,
                                            format_code: "#,##0",
                                            alignment: { horizontal: :center, vertical: :center },
                                            border: { style: :thin, color: CARD_BORDE })
    end
    # totales del recuadro RESUMEN JORNADA (un color de relleno por fila)
    [AZUL_CL80, VERDE_CL60, NARANJA_CL80, LAVANDA, AZUL5_CL80].each do |color|
      @st["total_#{color}"] = s.add_style(b: true, sz: 10, bg_color: color, format_code: COP_FMT,
                                          alignment: { horizontal: :right, vertical: :center }, border: borde)
    end

    # ── Hoja "Origen del Dinero" ──
    # Las filas TOTAL van sobre fondo navy, así que necesitan texto blanco: los
    # estilos total_* de arriba no fijan color de fuente porque se usan con
    # rellenos claros.
    @st[:og_sec] = s.add_style(b: true, sz: 12, fg_color: BLANCO, bg_color: NAVY,
                               alignment: { horizontal: :left, vertical: :center, indent: 1 })
    @st[:og_nota] = s.add_style(sz: 9, i: true, fg_color: GRIS_TEXTO,
                                alignment: { horizontal: :left, vertical: :center, wrap_text: true })
    @st[:og_tot_lbl] = s.add_style(b: true, sz: 10, fg_color: BLANCO, bg_color: NAVY,
                                   alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: borde)
    @st[:og_tot_money] = s.add_style(b: true, sz: 10, fg_color: BLANCO, bg_color: NAVY, format_code: COP_FMT,
                                     alignment: { horizontal: :right, vertical: :center }, border: borde)
    # v3.3.147: la fila TOTAL del bloque de campañas lleva un conteo además del
    # importe, y ese no va con formato de moneda.
    @st[:og_tot_num] = s.add_style(b: true, sz: 10, fg_color: BLANCO, bg_color: NAVY, format_code: "#,##0",
                                   alignment: { horizontal: :right, vertical: :center }, border: borde)
  end

  # ══════════════════════════════════════════════════════════════════════
  # Rejilla: se arma la hoja en memoria y después se vuelca fila por fila.
  # Hace falta porque cada hoja lleva dos bloques lado a lado (mañana / tarde)
  # con distinto número de filas.
  # ══════════════════════════════════════════════════════════════════════

  class Grid
    attr_reader :merges, :alturas

    def initialize
      @celdas  = {}
      @merges  = []
      @alturas = {}
      @max_fila = 0
      @max_col  = 0
    end

    # fila y col arrancan en 1 (como en Excel)
    def set(fila, col, valor, estilo = nil, tipo = nil)
      @celdas[[fila, col]] = [valor, estilo, tipo]
      @max_fila = fila if fila > @max_fila
      @max_col  = col  if col  > @max_col
      self
    end

    def merge(fila, col_ini, col_fin, fila_fin = nil)
      @merges << [Axlsx.cell_r(col_ini - 1, fila - 1), Axlsx.cell_r(col_fin - 1, (fila_fin || fila) - 1)].join(":")
    end

    def alto(fila, px)
      @alturas[fila] = px
    end

    def each_fila
      (1..@max_fila).each do |fila|
        valores = []
        estilos = []
        tipos   = []
        (1..@max_col).each do |col|
          v, e, t = @celdas[[fila, col]]
          valores << v
          estilos << e
          # tipo nil ⇒ caxlsx lo deduce solo (y "=..." queda como fórmula)
          tipos   << t
        end
        yield fila, valores, estilos, tipos
      end
    end
  end

  def volcar(ws, grid)
    grid.each_fila do |fila, valores, estilos, tipos|
      ws.add_row(valores, style: estilos, types: tipos)
      ws.rows.last.height = grid.alturas[fila] if grid.alturas[fila]
    end
    grid.merges.each { |m| ws.merge_cells(m) }
  end

  # ══════════════════════════════════════════════════════════════════════
  # Hoja TD — tablero
  # ══════════════════════════════════════════════════════════════════════

  def hoja_td(wb)
    g = Grid.new

    # ── banda de título ──
    (1..TD_ULTIMA_COL + 1).each { |c| g.set(1, c, nil, @st[:banda]) }
    g.alto(1, 8)
    g.set(2, 1, "INFORME CASH OUT · DAVIPLATA COLOMBIA", @st[:titulo])
    g.merge(2, 1, TD_ULTIMA_COL + 1)
    g.alto(2, 34)
    (2..TD_ULTIMA_COL + 1).each { |c| g.set(2, c, nil, @st[:titulo]) }

    rangos = @secciones.map { |s| "#{s[:titulo]} #{s[:desde]} → #{s[:hasta]}" }.join("    ·    ")
    g.set(3, 1, "#{fecha_larga}    ·    #{rangos}", @st[:subtitulo])
    (2..TD_ULTIMA_COL + 1).each { |c| g.set(3, c, nil, @st[:subtitulo]) }
    g.merge(3, 1, TD_ULTIMA_COL + 1)
    g.alto(3, 20)

    # ── tarjetas KPI ──
    m = seccion("manana")
    t = seccion("tarde")
    total_drivers   = (m ? m[:total] : 0) + (t ? t[:total] : 0)
    total_comercios = (m ? m[:total_comercios] : 0) + (t ? t[:total_comercios] : 0)
    total_empleados = (m ? m[:empleados] : 0) + (t ? t[:empleados] : 0)
    tarjetas = [
      ["TOTAL DÍA",    total_drivers + total_comercios, NAVY],
      ["BOLSA MAÑANA", (m ? m[:total] : 0),             AZUL],
      ["BOLSA TARDE",  (t ? t[:total] : 0),             NARANJA],
      ["COMERCIOS",    total_comercios,                 VERDE],
      ["EMPLEADOS",    total_empleados,                 MORADO],
    ]
    g.alto(5, 16)
    g.alto(6, 28)
    tarjetas.each_with_index do |(etiqueta, valor, color), i|
      c1 = TD_COL + i * 2
      c2 = c1 + 1
      g.set(5, c1, etiqueta, @st["kpi_lbl_#{color}"])
      g.set(5, c2, nil, @st["kpi_lbl_#{color}"])
      g.merge(5, c1, c2)
      g.set(6, c1, valor.round, @st["kpi_val_#{color}"], :integer)
      g.set(6, c2, nil, @st["kpi_val_#{color}"])
      g.merge(6, c1, c2)
    end

    # ── una sección por jornada ──
    %w[manana tarde].each do |slot|
      cfg = LAYOUT[slot]
      f_tit = cfg[:td_fila_titulo]
      sec   = seccion(slot)

      if sec.nil?
        g.set(f_tit, TD_COL, "#{slot == 'tarde' ? 'BOLSA TARDE' : 'BOLSA MAÑANA'}      (pendiente: esta jornada aún no se ha revisado)",
              @st["sec_#{cfg[:color]}"])
        (TD_COL + 1..TD_COL + 5).each { |c| g.set(f_tit, c, nil, @st["sec_#{cfg[:color]}"]) }
        g.merge(f_tit, TD_COL, TD_COL + 5)
        g.alto(f_tit, 24)
        next
      end

      columnas = columnas_seccion(sec)
      encabezado_seccion(g, f_tit, cfg, sec, columnas.size)

      columnas.each_with_index do |(etiqueta, valor), i|
        es_total = etiqueta == "TOTAL"
        g.set(f_tit + 1, TD_COL + i, etiqueta,
              es_total ? @st["hdr_#{cfg[:color]}"] : @st[:cab_gris])
        g.set(f_tit + 2, TD_COL + i, valor.round,
              es_total ? @st["dato_tot_#{cfg[:color]}"] : @st[:dato], :integer)
      end
      g.alto(f_tit + 1, 20)
      g.alto(f_tit + 2, 24)
      sec[:columnas] = columnas
    end

    # v3.3.146: si hay columna CAMPAÑAS se aclara de dónde sale, porque es la
    # única categoría que NO se mide sobre la ventana de la jornada — el lote de
    # campañas corre a las 08:2x y la ventana de la mañana (12:01 → 08:00) cae
    # entre dos lotes. Sin la nota, la cifra no cuadra contra la hoja "Origen del
    # Dinero" (que sí es por ventana) y se lee como un error.
    nota_campanas = if @secciones.any? { |s| (s[:categorias] || {})["CAMPAÑAS"].to_i != 0 }
                      " · CAMPAÑAS cuenta los pagos de campaña recibidos desde el último " \
                      "retiro de cada usuario (tope 30 días), igual que la alerta del tablero"
                    else
                      ""
                    end
    g.set(TD_PIE, 1, "Generado automáticamente por el portal de Monitoreo · " \
                     "PIBOX se ajusta para que las categorías sumen el total de la hoja Drivers" \
                     "#{nota_campanas}", @st[:pie])
    g.merge(TD_PIE, 1, TD_ULTIMA_COL + 1)

    ws = wb.add_worksheet(name: "TD") do |sheet|
      volcar(sheet, g)
      sheet.column_widths(*ANCHOS_TD)
      sheet.sheet_view.show_grid_lines = false
    end
    ws.sheet_pr.tab_color = NAVY

    %w[manana tarde].each do |slot|
      sec = seccion(slot)
      next if sec.nil? || sec[:columnas].nil?
      agregar_grafico(ws, LAYOUT[slot], sec)
    end
    ws
  end

  def encabezado_seccion(g, fila, cfg, sec, n_columnas)
    texto = "#{sec[:titulo]}      #{sec[:desde]} → #{sec[:hasta]}" \
            "      ·      #{sec[:drivers].size} retiros"
    ancho = [n_columnas, 6].max   # mínimo 6 columnas para que no se corte el texto
    g.set(fila, TD_COL, texto, @st["sec_#{cfg[:color]}"])
    (TD_COL + 1...TD_COL + ancho).each { |c| g.set(fila, c, nil, @st["sec_#{cfg[:color]}"]) }
    g.merge(fila, TD_COL, TD_COL + ancho - 1)
    g.alto(fila, 24)
  end

  # PIBOX primero (es el ajuste), después las categorías con valor, empleados y total.
  def columnas_seccion(sec)
    cols = [["PIBOX", sec[:pibox]]]
    InformeCashOutService::CATEGORIAS_TD.each do |etiqueta|
      next if etiqueta == "PIBOX"
      valor = (sec[:categorias][etiqueta] || 0).round
      cols << [etiqueta, valor] if valor != 0
    end
    cols << ["EMPLEADOS", sec[:empleados].round] if sec[:empleados].round != 0
    cols << ["TOTAL", sec[:total].round]
    cols
  end

  def agregar_grafico(ws, cfg, sec)
    n_cat = sec[:columnas].size - 1   # sin la columna TOTAL
    return if n_cat < 1

    fila_cab = cfg[:td_fila_titulo] + 1
    fila_val = cfg[:td_fila_titulo] + 2
    col_ini  = Axlsx.col_ref(TD_COL - 1)
    col_fin  = Axlsx.col_ref(TD_COL + n_cat - 2)

    ws.add_chart(Axlsx::Bar3DChart,
                 start_at: [TD_COL - 1, cfg[:td_chart_fila] - 1],
                 end_at:   [TD_COL + 7, cfg[:td_chart_fila_fin] - 1],
                 title:    sec[:titulo]) do |chart|
      chart.bar_dir  = :col
      chart.grouping = :clustered
      chart.gap_width = 120
      chart.add_series(data:   ws["#{col_ini}#{fila_val}:#{col_fin}#{fila_val}"],
                       labels: ws["#{col_ini}#{fila_cab}:#{col_fin}#{fila_cab}"],
                       colors: [cfg[:color]] * n_cat)
      chart.d_lbls.show_val = true
      chart.d_lbls.show_cat_name = false
      chart.d_lbls.show_ser_name = false
      chart.d_lbls.show_legend_key = false
      chart.valAxis.format_code = COP_TD
    end
  end

  # ══════════════════════════════════════════════════════════════════════
  # Hoja Drivers
  # ══════════════════════════════════════════════════════════════════════

  def hoja_drivers(wb)
    g = Grid.new

    @secciones.each do |sec|
      cfg = LAYOUT[sec[:slot]]
      col = cfg[:drivers_col]

      titulo_bloque(g, col, ENCABEZADOS_DRIVERS, titulo_hoja(sec), cfg[:color])

      sec[:drivers].each_with_index do |r, i|
        fila  = 3 + i
        banda = i.odd?
        g.set(fila, col + 0, r[:nombre], est(:celda, banda))
        g.set(fila, col + 1, -r[:valor].abs, est(:celda_money, banda), :float)
        g.set(fila, col + 2, r[:consecutivo].to_i, est(:celda_num, banda), :integer)
        g.set(fila, col + 3, r[:id_passenger], est(:celda_c, banda), :string)
        g.set(fila, col + 4, r[:score], est(:celda_c, banda))
        g.set(fila, col + 5, r[:key], est(:celda_c, banda), :string)
        g.set(fila, col + 6, r[:tipo_usuario], est(:celda_c, banda), :string)
      end

      resumen_jornada(g, cfg, col)
    end

    ws = wb.add_worksheet(name: "Drivers") do |sheet|
      volcar(sheet, g)
      sheet.column_widths(*ANCHOS_DRIVERS)
      sheet.sheet_view.show_grid_lines = false
      sheet.sheet_view.pane do |pane|
        pane.top_left_cell = "A3"
        pane.state         = :frozen_split
        pane.y_split       = 2
      end
    end
    ws.sheet_pr.tab_color = AZUL
    ws
  end

  # Recuadro de totales: etiquetas a la izquierda, fórmulas a la derecha.
  def resumen_jornada(g, cfg, col_datos)
    col_val = cfg[:drivers_total_col]
    col_lbl = col_val - 1
    letra_v = Axlsx.col_ref(col_datos)              # columna VALOR
    letra_t = Axlsx.col_ref(col_datos + 5)          # columna TIPO DE USUARIO
    letra_f = Axlsx.col_ref(col_val - 1)            # columna de los totales

    g.set(2, col_lbl, "RESUMEN JORNADA", @st["hdr_#{cfg[:color]}"])
    g.set(2, col_val, nil, @st["hdr_#{cfg[:color]}"])
    g.merge(2, col_lbl, col_val)

    formulas = {
      3 => "=SUM(#{letra_v}:#{letra_v})*-1",
      4 => "=Comercios!#{cfg[:ref_comercios]}",
      5 => "=SUM(#{letra_f}3:#{letra_f}4)",
      7 => "=SUMIF(#{letra_t}:#{letra_t},\"EMPLEADO\",#{letra_v}:#{letra_v})*-1",
    }
    ETIQUETAS_RESUMEN.each do |fila, etiqueta, relleno|
      g.set(fila, col_lbl, etiqueta, @st[:etiqueta])
      g.set(fila, col_val, formulas[fila], @st["total_#{relleno}"])
      g.alto(fila, 18)
    end
  end

  # ══════════════════════════════════════════════════════════════════════
  # Hoja Comercios
  # ══════════════════════════════════════════════════════════════════════

  def hoja_comercios(wb)
    g = Grid.new

    @secciones.each do |sec|
      cfg = LAYOUT[sec[:slot]]
      col = cfg[:comercios_col]

      titulo_bloque(g, col, ENCABEZADOS_COMERCIOS, titulo_hoja(sec), cfg[:color])

      sec[:comercios].each_with_index do |r, i|
        fila  = 3 + i
        banda = i.odd?
        g.set(fila, col + 0, r[:nombre], est(:celda, banda))
        g.set(fila, col + 1, -r[:valor].abs, est(:celda_money, banda), :float)
        g.set(fila, col + 2, r[:consecutivo].to_i, est(:celda_num, banda), :integer)
        g.set(fila, col + 3, r[:id_company], est(:celda_c, banda), :string)
      end

      col_total = cfg[:comercios_total_col]
      letra_v   = Axlsx.col_ref(col)
      g.set(2, col_total - 1, "TOTAL COMERCIOS", @st["hdr_#{cfg[:color]}"])
      g.set(2, col_total, nil, @st["hdr_#{cfg[:color]}"])
      g.merge(2, col_total - 1, col_total)
      g.set(3, col_total - 1, "Retiros de la jornada", @st[:etiqueta])
      g.set(3, col_total, "=SUM(#{letra_v}:#{letra_v})*-1",
            @st["total_#{sec[:slot] == 'manana' ? AZUL5_CL80 : AZUL_CL80}"])
    end

    ws = wb.add_worksheet(name: "Comercios") do |sheet|
      volcar(sheet, g)
      sheet.column_widths(*ANCHOS_COMERCIOS)
      sheet.sheet_view.show_grid_lines = false
    end
    ws.sheet_pr.tab_color = NARANJA
    ws
  end

  # ══════════════════════════════════════════════════════════════════════
  # Hoja "Origen del Dinero" — el consolidado del submódulo
  # "Consolidado - Cash Out", con una columna por jornada revisada.
  #
  # Responde de dónde salió la plata que los usuarios están retirando. No se
  # recalcula acá: llega ya procesado por ConsolidadoCashOutService, el mismo que
  # alimenta el submódulo, para que las dos pantallas no puedan discrepar.
  # ══════════════════════════════════════════════════════════════════════

  # Cada jornada conserva su color en todo el libro: mañana azul, tarde naranja.
  def color_jornada(etiqueta)
    case etiqueta.to_s.downcase
    when /tarde/  then NARANJA
    when /mañana/ then AZUL
    else               NAVY
    end
  end

  def hoja_origen(wb)
    g        = Grid.new
    jornadas = @consolidado[:jornadas]
    n_cols   = 2 + jornadas.size            # etiqueta + jornadas + Total
    # Las tarjetas de totales son 5 y las tablas pueden ser de 3 columnas (cuando
    # se revisó una sola jornada). El ancho de la hoja es el mayor de los dos, o
    # la banda de título y la nota quedarían más angostas que las tarjetas.
    ultima   = [n_cols, 5].max

    # ── banda de título ──
    (1..ultima).each { |c| g.set(1, c, nil, @st[:banda]) }
    g.alto(1, 8)
    g.set(2, 1, "ORIGEN DEL DINERO · CONSOLIDADO CASH OUT", @st[:titulo])
    (2..ultima).each { |c| g.set(2, c, nil, @st[:titulo]) }
    g.merge(2, 1, ultima)
    g.alto(2, 34)

    rangos = @secciones.map { |s| "#{s[:titulo]} #{s[:desde]} → #{s[:hasta]}" }.join("    ·    ")
    g.set(3, 1, "#{fecha_larga}    ·    #{rangos}", @st[:subtitulo])
    (2..ultima).each { |c| g.set(3, c, nil, @st[:subtitulo]) }
    g.merge(3, 1, ultima)
    g.alto(3, 20)

    nota_extra = if @consolidado[:campanas]
                   "  ·  Los PAGOS DE CAMPAÑA van en su propio bloque al final: son de otra ventana " \
                   "(desde el último retiro de cada usuario) y por eso NO están sumados en las tablas de esta hoja."
                 else
                   ""
                 end
    g.set(4, 1, "De dónde entró a la Picash la plata que los usuarios están retirando. " \
                "Es el mismo consolidado del submódulo «Consolidado - Cash Out», " \
                "con #{@consolidado[:total_rows]} movimientos en la(s) ventana(s) revisada(s). " \
                "Cada movimiento se cuenta en la jornada de la ventana en que cayó, igual que los retiros de las hojas Drivers y Comercios." \
                "#{nota_extra}",
          @st[:og_nota])
    (2..ultima).each { |c| g.set(4, c, nil, @st[:og_nota]) }
    g.merge(4, 1, ultima)
    g.alto(4, 30)

    fila = 6

    # ── tarjetas de totales ──
    t = @consolidado[:totales]
    [["PILOTOS", t[:pilotos], AZUL], ["PASAJEROS", t[:pasajeros], VERDE],
     ["EMPLEADOS", t[:empleados], MORADO], ["CLIENTES", t[:clientes], NARANJA],
     ["GRAN TOTAL", t[:gran_total], NAVY]].each_with_index do |(etiqueta, valor, color), i|
      g.set(fila,     1 + i, etiqueta,      @st["kpi_lbl_#{color}"])
      g.set(fila + 1, 1 + i, valor.to_i,    @st["kpi_val_#{color}"], :integer)
    end
    g.alto(fila, 16)
    g.alto(fila + 1, 28)
    fila += 3

    # ── un bloque por tabla del consolidado ──
    [["POR TIPO (origen agrupado)",              @consolidado[:tipo],       "Tipo"],
     ["POR TIPO DESGLOSADO (origen detallado)",  @consolidado[:desglosado], "Tipo Desglosado"],
     ["POR TIPO DE USUARIO",                     @consolidado[:usuario],    "Tipo de Usuario"],
     ["CLIENTES / COMPAÑÍAS",                    @consolidado[:clientes],   "Cliente / Compañía"]].each do |titulo, pivot, etiqueta_col|
      fila = bloque_origen(g, fila, titulo, pivot, etiqueta_col, jornadas)
      fila += 1
    end

    # v3.3.147: los pagos de campaña, en su propio bloque y fuera de los totales
    # de arriba. Ver InformeCashOutService#resumen_campanas.
    fila = bloque_campanas(g, fila, ultima) if @consolidado[:campanas]

    ws = wb.add_worksheet(name: "Origen del Dinero") do |sheet|
      volcar(sheet, g)
      # v3.3.147: la columna de etiquetas se ensancha si hace falta. Los nombres
      # de campaña son largos de verdad ("ARRANCA CON TODA · Onboarding Colombia
      # · $200.000 por 20 servicios en tu primera semana") y con los 34 de
      # siempre quedaban cortados por la columna de Movimientos, que sí tiene
      # dato al lado. Se topa en 60 para que la hoja no se vuelva impasable.
      anchos = [[34, ancho_etiqueta_campanas].max] + Array.new(jornadas.size + 1, 18)
      anchos += Array.new(ultima - anchos.size, 18) if ultima > anchos.size
      sheet.column_widths(*anchos)
      sheet.sheet_view.show_grid_lines = false
    end
    ws.sheet_pr.tab_color = NAVY
    ws
  end

  # Ancho que necesita la columna de etiquetas para los nombres de campaña.
  # 0 si no hay bloque de campañas, para que la hoja quede como siempre.
  ANCHO_ETIQUETA_MAX = 60

  def ancho_etiqueta_campanas
    c = @consolidado && @consolidado[:campanas]
    return 0 if c.nil?

    largo = Array(c[:por_campana]).map { |r| r["label"].to_s.length }.max.to_i
    [largo + 2, ANCHO_ETIQUETA_MAX].min
  end

  # v3.3.147 — Bloque de PAGOS DE CAMPAÑA de la hoja "Origen del Dinero".
  #
  # Tres tablas de tres columnas (etiqueta · movimientos · valor): por campaña,
  # por día y por piloto. Va después de las cuatro pivots del consolidado y
  # NUNCA sumado a ellas: mide otra ventana (desde el último retiro de cada
  # usuario, tope 30 días) y las de arriba tienen que seguir cuadrando contra el
  # submódulo «Consolidado - Cash Out». La nota del bloque lo dice en la hoja,
  # para que nadie sume las dos cosas por error.
  #
  # El total de acá es el MISMO que la columna CAMPAÑAS de la hoja TD.
  def bloque_campanas(g, fila, ultima)
    c = @consolidado[:campanas]

    g.set(fila, 1, "PAGOS DE CAMPAÑA DE LOS USUARIOS QUE RETIRARON", @st[:og_sec])
    (2..ultima).each { |col| g.set(fila, col, nil, @st[:og_sec]) }
    g.merge(fila, 1, ultima)
    g.alto(fila, 22)
    fila += 1

    g.set(fila, 1, "Ventana distinta a la de las tablas de arriba: cuenta lo que cada usuario recibió por campañas " \
                   "DESDE SU ÚLTIMO RETIRO (tope 30 días), que es la misma regla con la que el tablero marca " \
                   "«REVISAR: piloto con pago de campañas». Por eso NO está sumado en el GRAN TOTAL de esta hoja. " \
                   "Coincide con la columna CAMPAÑAS de la hoja TD.",
          @st[:og_nota])
    (2..ultima).each { |col| g.set(fila, col, nil, @st[:og_nota]) }
    g.merge(fila, 1, ultima)
    g.alto(fila, 30)
    fila += 2

    [["TOTAL CAMPAÑAS", c[:total], NAVY],
     ["PILOTOS",        c[:pilotos],     AZUL],
     ["MOVIMIENTOS",    c[:movimientos], VERDE]].each_with_index do |(etiqueta, valor, color), i|
      g.set(fila,     1 + i, etiqueta, @st["kpi_lbl_#{color}"])
      # Pilotos y movimientos son conteos, no pesos: van sin formato de moneda.
      g.set(fila + 1, 1 + i, valor.to_i, @st[i.zero? ? "kpi_val_#{color}" : "kpi_cnt_#{color}"], :integer)
    end
    g.alto(fila, 16)
    g.alto(fila + 1, 28)
    fila += 3

    [["POR CAMPAÑA", "Campaña", c[:por_campana]],
     ["POR DÍA",     "Fecha",   c[:por_dia]],
     ["POR PILOTO",  "ID de usuario", c[:por_piloto]]].each do |titulo, etiqueta_col, filas|
      fila = tabla_campanas(g, fila, titulo, etiqueta_col, filas)
      fila += 1
    end
    fila
  end

  # Una de las tres tablas del bloque de campañas. Devuelve la fila siguiente.
  def tabla_campanas(g, fila, titulo, etiqueta_col, filas)
    g.set(fila, 1, titulo, @st[:og_sec])
    (2..3).each { |col| g.set(fila, col, nil, @st[:og_sec]) }
    g.merge(fila, 1, 3)
    g.alto(fila, 20)
    fila += 1

    g.set(fila, 1, etiqueta_col,  @st[:cab_gris])
    g.set(fila, 2, "Movimientos", @st[:cab_gris])
    g.set(fila, 3, "Valor",       @st[:cab_gris])
    g.alto(fila, 20)
    fila += 1

    total = 0
    Array(filas).each_with_index do |r, i|
      banda = i.odd?
      g.set(fila, 1, r["label"].to_s,        est(:celda, banda))
      g.set(fila, 2, r["movimientos"].to_i,  est(:celda, banda), :integer)
      g.set(fila, 3, r["valor"].to_i,        est(:celda_money, banda), :integer)
      total += r["valor"].to_i
      fila += 1
    end

    g.set(fila, 1, "TOTAL", @st[:og_tot_lbl])
    g.set(fila, 2, Array(filas).sum { |r| r["movimientos"].to_i }, @st[:og_tot_num], :integer)
    g.set(fila, 3, total, @st[:og_tot_money], :integer)
    fila + 1
  end

  # Dibuja un pivot y devuelve la fila siguiente a la tabla.
  def bloque_origen(g, fila, titulo, pivot, etiqueta_col, jornadas)
    ultima = 2 + jornadas.size
    g.set(fila, 1, titulo, @st[:og_sec])
    (2..ultima).each { |c| g.set(fila, c, nil, @st[:og_sec]) }
    g.merge(fila, 1, ultima)
    g.alto(fila, 22)
    fila += 1

    g.set(fila, 1, etiqueta_col, @st[:cab_gris])
    jornadas.each_with_index { |j, i| g.set(fila, 2 + i, j, @st["hdr_#{color_jornada(j)}"]) }
    g.set(fila, ultima, "Total", @st[:cab_gris])
    g.alto(fila, 20)
    fila += 1

    filas = (pivot && pivot[:rows]) || []
    if filas.empty?
      g.set(fila, 1, "(sin movimientos en la ventana revisada)", @st[:celda])
      (2..ultima).each { |c| g.set(fila, c, nil, @st[:celda]) }
      g.merge(fila, 1, ultima)
      return fila + 1
    end

    filas.each_with_index do |r, i|
      banda = i.odd?
      g.set(fila, 1, r["label"], est(:celda, banda))
      jornadas.each_with_index { |j, k| g.set(fila, 2 + k, r[j].to_i, est(:celda_money, banda), :integer) }
      g.set(fila, ultima, r["Total"].to_i, est(:celda_money, banda), :integer)
      fila += 1
    end

    tot = pivot[:totals] || {}
    g.set(fila, 1, "TOTAL", @st[:og_tot_lbl])
    jornadas.each_with_index { |j, k| g.set(fila, 2 + k, tot[j].to_i, @st[:og_tot_money], :integer) }
    g.set(fila, ultima, tot["Total"].to_i, @st[:og_tot_money], :integer)
    fila + 1
  end

  # ══════════════════════════════════════════════════════════════════════
  # Hoja "Detalle Origen" — el consolidado movimiento a movimiento.
  #
  # Es la misma información de la hoja "Origen del Dinero", sin agrupar: la de
  # resumen es la que se lee, ésta es la que se filtra cuando hay que explicar de
  # dónde salió una cifra. Sale de la MISMA consulta (las filas ya vienen en el
  # payload), así que no puede discrepar del resumen.
  # ══════════════════════════════════════════════════════════════════════

  COLS_DETALLE_ORIGEN = [
    ["ID Transacción", 27], ["Fecha", 20], ["Jornada", 17], ["Tipo de Usuario", 16],
    ["ID Piloto / Pasajero / Comercio", 31], ["Tipo", 24], ["Tipo Desglosado", 26],
    ["Valor", 16],
  ].freeze

  def hoja_origen_detalle(wb)
    g      = Grid.new
    filas  = @consolidado[:detalle] || []
    ultima = COLS_DETALLE_ORIGEN.size

    # ── banda de título ──
    (1..ultima).each { |c| g.set(1, c, nil, @st[:banda]) }
    g.alto(1, 8)
    g.set(2, 1, "DETALLE DEL ORIGEN DEL DINERO", @st[:titulo])
    (2..ultima).each { |c| g.set(2, c, nil, @st[:titulo]) }
    g.merge(2, 1, ultima)
    g.alto(2, 34)

    rangos = @secciones.map { |s| "#{s[:titulo]} #{s[:desde]} → #{s[:hasta]}" }.join("    ·    ")
    g.set(3, 1, "#{fecha_larga}    ·    #{rangos}    ·    #{filas.size} movimientos", @st[:subtitulo])
    (2..ultima).each { |c| g.set(3, c, nil, @st[:subtitulo]) }
    g.merge(3, 1, ultima)
    g.alto(3, 20)

    # ── encabezados ──
    COLS_DETALLE_ORIGEN.each_with_index { |(titulo, _), i| g.set(4, 1 + i, titulo, @st[:cab_gris]) }
    g.alto(4, 22)

    if filas.empty?
      g.set(5, 1, "(sin movimientos en la ventana revisada)", @st[:celda])
      (2..ultima).each { |c| g.set(5, c, nil, @st[:celda]) }
      g.merge(5, 1, ultima)
    else
      filas.each_with_index do |f, i|
        fila  = 5 + i
        banda = i.odd?
        # El id de la transacción y el de la contraparte van como TEXTO: son hex
        # de 24 caracteres y, cuando salen todos dígitos, Excel los toma por
        # número y los muestra en notación científica (5e+23) — el id se pierde.
        g.set(fila, 1, f[:id_tx],          est(:celda, banda), :string)
        g.set(fila, 2, f[:fecha],          est(:celda_c, banda), :string)
        g.set(fila, 3, f[:jornada],        est(:celda_c, banda))
        g.set(fila, 4, f[:tipo_usuario],   est(:celda_c, banda))
        g.set(fila, 5, f[:id_contraparte], est(:celda, banda), :string)
        g.set(fila, 6, f[:tipo],           est(:celda, banda))
        g.set(fila, 7, f[:desglosado],     est(:celda, banda))
        g.set(fila, 8, f[:valor],          est(:celda_money, banda), :integer)
      end
      # Fila TOTAL: tiene que dar el mismo GRAN TOTAL que la hoja de resumen.
      fila = 5 + filas.size
      g.set(fila, 1, "TOTAL (#{filas.size} movimientos)", @st[:og_tot_lbl])
      (2..ultima - 1).each { |c| g.set(fila, c, nil, @st[:og_tot_lbl]) }
      g.merge(fila, 1, ultima - 1)
      g.set(fila, ultima, filas.sum { |f| f[:valor] }, @st[:og_tot_money], :integer)
    end

    ws = wb.add_worksheet(name: "Detalle Origen") do |sheet|
      volcar(sheet, g)
      sheet.column_widths(*COLS_DETALLE_ORIGEN.map(&:last))
      sheet.sheet_view.show_grid_lines = false
      # Fila de encabezados congelada y con autofiltro: la hoja existe para
      # filtrarla (por jornada, por tipo, por contraparte), y son miles de filas.
      sheet.sheet_view.pane do |p|
        p.state         = :frozen
        p.y_split       = 4
        p.top_left_cell = "A5"
        p.active_pane   = :bottom_left
      end
      sheet.auto_filter = "A4:#{Axlsx.col_ref(ultima - 1)}#{4 + [filas.size, 1].max}"
    end
    ws.sheet_pr.tab_color = NAVY
    ws
  end

  # ══════════════════════════════════════════════════════════════════════
  # Hoja "RECHAZOS" (v3.3.174) — retiros rechazados DENTRO de la ventana de
  # cada jornada, con su reembolso. Mismas columnas que el modal "Rechazos"
  # del tablero, más la jornada y el motivo que devolvió el banco.
  # sec[:rechazos] = nil significa que la consulta falló (ver
  # InformeCashOutService.rechazos_de): se avisa en la hoja en vez de
  # mostrarla vacía como si no hubiera habido rechazos.
  # ══════════════════════════════════════════════════════════════════════

  COLS_RECHAZOS = [
    ["Id_tx", 27], ["Consecutivo", 13], ["Fecha retiro", 19], ["Fecha rechazo", 19],
    ["Fecha reembolso", 19], ["Tipo", 11], ["Nombre", 36], ["Valor tx", 15],
    ["Jornada", 16], ["Motivo del banco", 42],
  ].freeze

  def hoja_rechazos(wb)
    g      = Grid.new
    ultima = COLS_RECHAZOS.size
    filas  = @secciones.flat_map { |s| (s[:rechazos] || []).map { |r| r.merge(jornada: s[:titulo]) } }
    fallo  = @secciones.any? { |s| s[:rechazos].nil? }

    # ── banda de título ──
    (1..ultima).each { |c| g.set(1, c, nil, @st[:banda]) }
    g.alto(1, 8)
    g.set(2, 1, "RECHAZOS DE CASH OUT", @st[:titulo])
    (2..ultima).each { |c| g.set(2, c, nil, @st[:titulo]) }
    g.merge(2, 1, ultima)
    g.alto(2, 34)

    rangos = @secciones.map { |s| "#{s[:titulo]} #{s[:desde]} → #{s[:hasta]}" }.join("    ·    ")
    g.set(3, 1, "#{fecha_larga}    ·    #{rangos}    ·    #{filas.size} rechazos", @st[:subtitulo])
    (2..ultima).each { |c| g.set(3, c, nil, @st[:subtitulo]) }
    g.merge(3, 1, ultima)
    g.alto(3, 20)

    g.set(4, 1, "Retiros que Daviplata rechazó dentro de la ventana de la jornada (la plata volvió al Picash " \
                "con el reembolso), sin importar cuándo se pidió el retiro. No están sumados en TD, Drivers ni Comercios.",
          @st[:og_nota])
    (2..ultima).each { |c| g.set(4, c, nil, @st[:og_nota]) }
    g.merge(4, 1, ultima)
    g.alto(4, 30)

    # ── encabezados ──
    COLS_RECHAZOS.each_with_index { |(titulo, _), i| g.set(5, 1 + i, titulo, @st[:cab_gris]) }
    g.alto(5, 22)

    if filas.empty?
      texto = fallo ? "(no se pudieron consultar los rechazos — revisarlos en el botón Rechazos del tablero)" \
                    : "(sin rechazos en la ventana revisada)"
      g.set(6, 1, texto, @st[:celda])
      (2..ultima).each { |c| g.set(6, c, nil, @st[:celda]) }
      g.merge(6, 1, ultima)
    else
      filas.each_with_index do |f, i|
        fila  = 6 + i
        banda = i.odd?
        # Id_tx como TEXTO: hex de 24 caracteres que Excel puede tomar por número.
        g.set(fila, 1,  f[:id_tx],               est(:celda, banda), :string)
        g.set(fila, 2,  f[:consecutivo].to_i,    est(:celda_num, banda), :integer)
        g.set(fila, 3,  f[:fecha_retiro],        est(:celda_c, banda), :string)
        g.set(fila, 4,  f[:fecha_rechazo],       est(:celda_c, banda), :string)
        g.set(fila, 5,  f[:fecha_reembolso],     est(:celda_c, banda), :string)
        g.set(fila, 6,  f[:tipo],                est(:celda_c, banda))
        g.set(fila, 7,  f[:nombre],              est(:celda, banda), :string)
        g.set(fila, 8,  f[:valor],               est(:celda_money, banda), :integer)
        g.set(fila, 9,  f[:jornada],             est(:celda_c, banda))
        g.set(fila, 10, f[:motivo],              est(:celda, banda), :string)
      end
      fila = 6 + filas.size
      g.set(fila, 1, "TOTAL (#{filas.size} rechazos)", @st[:og_tot_lbl])
      (2..7).each { |c| g.set(fila, c, nil, @st[:og_tot_lbl]) }
      g.merge(fila, 1, 7)
      g.set(fila, 8, filas.sum { |f| f[:valor] }, @st[:og_tot_money], :integer)
      (9..ultima).each { |c| g.set(fila, c, nil, @st[:og_tot_lbl]) }
      if fallo
        g.set(fila + 2, 1, "⚠ Una de las jornadas no se pudo consultar: revisarla en el botón Rechazos del tablero.", @st[:og_nota])
        g.merge(fila + 2, 1, ultima)
      end
    end

    ws = wb.add_worksheet(name: "RECHAZOS") do |sheet|
      volcar(sheet, g)
      sheet.column_widths(*COLS_RECHAZOS.map(&:last))
      sheet.sheet_view.show_grid_lines = false
      sheet.sheet_view.pane do |p|
        p.state         = :frozen
        p.y_split       = 5
        p.top_left_cell = "A6"
        p.active_pane   = :bottom_left
      end
      sheet.auto_filter = "A5:#{Axlsx.col_ref(ultima - 1)}#{5 + [filas.size, 1].max}"
    end
    ws.sheet_pr.tab_color = "B91C1C"
    ws
  end

  # ══════════════════════════════════════════════════════════════════════
  # Comunes
  # ══════════════════════════════════════════════════════════════════════

  def titulo_bloque(g, col, encabezados, titulo, color)
    ancho = encabezados.size
    g.set(1, col, titulo, @st[:titulo_hoja])
    (col + 1...col + ancho).each { |c| g.set(1, c, nil, @st[:titulo_hoja]) }
    g.merge(1, col, col + ancho - 1)
    g.alto(1, 26)
    encabezados.each_with_index { |h, i| g.set(2, col + i, h, @st["hdr_#{color}"]) }
    g.alto(2, 20)
  end

  def titulo_hoja(sec)
    sec[:slot] == "tarde" ? "DAVIPLATA TARDE" : "DAVIPLATA MAÑANA"
  end

  def est(nombre, banda)
    banda ? @st[:"#{nombre}_b"] : @st[nombre]
  end

  def fecha_larga
    dias  = %w[domingo lunes martes miércoles jueves viernes sábado]
    meses = %w[enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre]
    "#{dias[@fecha.wday].capitalize}, #{@fecha.day} de #{meses[@fecha.month - 1]} de #{@fecha.year}"
  end
end
