# app/services/excel_export_service.rb
# Helpers para exportar a Excel con estilo corporativo Picap.
# Replica el flujo del openpyxl Python (_xl_make_workbook, _xl_banner, etc.).
#
# Uso típico:
#   ExcelExportService.build("Picap_Evasion") do |xlsx|
#     xlsx.add_sheet("Resumen") do |s|
#       s.banner("Título grande", "Subtítulo período · País", 4)
#       s.headers(["Col1","Col2","Col3","Col4"])
#       s.data_row(["a","b",123, "OK"])
#       s.finalize(freeze_row: 4)
#     end
#   end
#   # → returns hash {data:, filename:, mimetype:}

require "caxlsx"

class ExcelExportService
  # Paleta corporativa Picap (igual que api.py)
  COLORS = {
    purple:    "6B21A8",
    purple_lt: "EDE9F5",
    green:     "16A34A",
    green_lt:  "DCFCE7",
    red:       "DC2626",
    red_lt:    "FEE2E2",
    amber:     "D97706",
    amber_lt:  "FEF9C3",
    gray_lt:   "F3F0FA",
    white:     "FFFFFF",
    dark:      "1E1333",
  }.freeze

  # v3.7.1: Constantes Pibox a nivel de clase (accesibles desde controllers
  # externos como ExportarController). Antes estaban dentro de SheetHelper
  # y fallaban con `uninitialized constant ExcelExportService::PIBOX_PURPLE`.
  PIBOX_PURPLE = "7030A0".freeze

  # v3.8: BUG CRÍTICO de caxlsx 4.4.2 — no escapa correctamente las comillas
  # dobles dentro de `format_code` al serializar el XML. Resultado: el atributo
  # `formatCode="..."` queda malformado y Excel ignora TODOS los estilos
  # silenciosamente (sin warning ni error). Diagnóstico hecho inspeccionando
  # el XML interno del xlsx descargado vs el archivo de muestra del usuario.
  #
  # Workaround: usar formato sin comillas dobles internas. Para mostrar
  # texto literal en el formato se usa `\` (escape) o `[$XXX]` (currency code).
  COP_FMT      = '[$COP]\ #,##0;[Red][$COP]\ -#,##0'.freeze

  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

  def self.build(filename_base)
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb  = pkg.workbook
    # caxlsx recalcula el ancho de CADA celda al agregarla, y este servicio ya
    # fija los anchos por su cuenta en `finalize` (autofit_columns). Dejarlo
    # prendido era medir dos veces lo mismo. Verificado que ninguna hoja del
    # portal dependa de él: las dos que no llaman finalize ("Resumen Ejecutivo"
    # de Recaudos y de Exportar) fijan sus anchos con ws.column_widths.
    wb.use_autowidth = false
    helper = Helper.new(wb)
    yield helper
    bytes = pkg.to_stream.read
    ts = Time.now.strftime("%Y%m%d_%H%M%S")
    {
      data:     bytes,
      filename: "#{filename_base}_#{ts}.xlsx",
      mimetype: XLSX_MIME,
    }
  end

  class Helper
    def initialize(wb)
      @wb = wb
    end

    def add_sheet(name, tab_color: COLORS[:purple], &block)
      ws = @wb.add_worksheet(name: name)
      sheet_helper = SheetHelper.new(@wb, ws, tab_color: tab_color)
      yield sheet_helper
      sheet_helper
    end
  end

  class SheetHelper
    attr_reader :ws, :current_row

    # Formato moneda Colombia (COP): sin decimales, separador de miles.
    # NOTA: constantes deben ir a nivel de clase (Ruby no permite
    # `dynamic constant assignment` dentro de def).
    # v3.8: cambiados a sintaxis sin comillas dobles internas (ver
    # comentario en COP_FMT arriba — caxlsx no escapa comillas en XML).
    MONEY_FMT     = '\$#,##0'.freeze
    MONEY_NEG_FMT = '\$#,##0;[Red]\$-#,##0'.freeze
    # v3.3.122: fecha+hora al estilo del archivo que maneja el cliente.
    DATE_FMT      = 'yyyy-mm-dd hh:mm:ss'.freeze

    # COP_FMT y PIBOX_PURPLE viven en ExcelExportService (clase padre) para
    # que sean accesibles desde controllers externos. Ruby resuelve la
    # constante hacia arriba en el chain (SheetHelper → ExcelExportService).

    def initialize(wb, ws, tab_color: COLORS[:purple])
      @wb           = wb
      @ws           = ws
      @current_row  = 1
      @tab_color    = tab_color

      # ── Estilos pre-creados (cacheados) ─────────────────────────────────
      # Estos son los estilos básicos que YA funcionaban en producción para
      # evasión/estafa/bloqueos (commits anteriores a v3.2). No los toques.
      @s_title    = wb.styles.add_style(b: true, sz: 16, fg_color: COLORS[:purple], alignment: { horizontal: :left, vertical: :center })
      @s_subtitle = wb.styles.add_style(b: false, sz: 10, fg_color: "555555", alignment: { horizontal: :left })
      @s_header   = wb.styles.add_style(b: true, sz: 10, fg_color: COLORS[:white],
                                        bg_color: COLORS[:purple],
                                        alignment: { horizontal: :center, vertical: :center, wrap_text: true },
                                        border:    { style: :thin, color: "CCCCCC" })
      @s_data     = wb.styles.add_style(sz: 10, alignment: { vertical: :center },
                                        border: { style: :thin, color: "EEEEEE" })
      @s_data_right = wb.styles.add_style(sz: 10, alignment: { horizontal: :right, vertical: :center },
                                          border: { style: :thin, color: "EEEEEE" })
      # v3.3.122: celdas de FECHA reales (no texto), para que Excel pueda
      # ordenar, filtrar por rango y usarlas en tablas dinámicas. Sin comillas
      # dobles en el format_code (ver el bug de caxlsx documentado arriba).
      @s_data_date  = wb.styles.add_style(sz: 10, alignment: { vertical: :center },
                                          border: { style: :thin, color: "EEEEEE" },
                                          format_code: DATE_FMT)
      # v3 monetario para celdas de detalle (formato COP sin decimales,
      # negativos en rojo automáticamente).
      @s_data_money = wb.styles.add_style(b: true, sz: 10,
                                          alignment: { horizontal: :right, vertical: :center },
                                          border: { style: :thin, color: "EEEEEE" },
                                          format_code: MONEY_NEG_FMT)
      @s_kpi_label = wb.styles.add_style(b: true, sz: 9, fg_color: COLORS[:dark],
                                         bg_color: COLORS[:purple_lt],
                                         alignment: { horizontal: :left })
      @s_kpi_val   = wb.styles.add_style(b: true, sz: 11, alignment: { horizontal: :right })
      @s_section   = wb.styles.add_style(b: true, sz: 12, fg_color: COLORS[:purple],
                                         alignment: { horizontal: :left })

      # ── Estilos para reportes ejecutivos (tipo Pibox) ───────────────────
      # Patrón idéntico a los de arriba — mismo `wb.styles.add_style` con
      # colores 6 chars (sin prefix FF), aplicados vía `style:` en add_row.
      @s_report_title = wb.styles.add_style(
        b: true, sz: 14, fg_color: COLORS[:dark],
        bg_color: COLORS[:purple_lt],
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :medium, color: COLORS[:purple] },
      )
      @s_report_header = wb.styles.add_style(
        b: true, sz: 12, fg_color: COLORS[:white],
        bg_color: COLORS[:purple],
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: COLORS[:purple] },
      )
      @s_report_cell = wb.styles.add_style(
        sz: 11, fg_color: COLORS[:dark],
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: COLORS[:purple] },
      )
      @s_report_cell_money = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:dark],
        alignment: { horizontal: :right, vertical: :center },
        border: { style: :thin, color: COLORS[:purple] },
        format_code: MONEY_FMT,
      )
      @s_report_cell_money_neg = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:red],
        alignment: { horizontal: :right, vertical: :center },
        border: { style: :thin, color: COLORS[:purple] },
        format_code: MONEY_NEG_FMT,
      )
      @s_report_cell_pct = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:red],
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: COLORS[:purple] },
        format_code: '0.00%',
      )
      @s_report_total = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:white],
        bg_color: COLORS[:purple],
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :medium, color: COLORS[:purple] },
      )
      @s_report_total_money = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:white],
        bg_color: COLORS[:purple],
        alignment: { horizontal: :right, vertical: :center },
        border: { style: :medium, color: COLORS[:purple] },
        format_code: MONEY_NEG_FMT,
      )
      @s_report_total_pct = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:white],
        bg_color: COLORS[:purple],
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :medium, color: COLORS[:purple] },
        format_code: '0.00%',
      )

      # ── v3.7: Estilos PIBOX (réplica EXACTA del archivo de muestra del usuario) ──
      # El archivo del usuario `Picap_Recaudos_2026-05-22.xlsx` tiene un diseño
      # con morado #7030A0 (más azulado), formato regional COP, y bordes
      # morados. Estos estilos lo replican identicamente.
      @s_pibox_banner = wb.styles.add_style(
        b: true, sz: 14, fg_color: COLORS[:white],
        bg_color: PIBOX_PURPLE,
        alignment: { horizontal: :center, vertical: :center },
      )
      @s_pibox_header = wb.styles.add_style(
        b: true, sz: 11, fg_color: COLORS[:white],
        bg_color: PIBOX_PURPLE,
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
      )
      @s_pibox_cell = wb.styles.add_style(
        sz: 11, alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
      )
      @s_pibox_cell_cop = wb.styles.add_style(
        sz: 11, alignment: { horizontal: :right, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
        format_code: COP_FMT,
      )
      @s_pibox_cell_pct = wb.styles.add_style(
        sz: 11, alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
        format_code: '0%',
      )
      @s_pibox_total = wb.styles.add_style(
        sz: 11, fg_color: COLORS[:white], bg_color: PIBOX_PURPLE,
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
      )
      @s_pibox_total_cop = wb.styles.add_style(
        sz: 11, fg_color: COLORS[:white], bg_color: PIBOX_PURPLE,
        alignment: { horizontal: :right, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
        format_code: COP_FMT,
      )
      @s_pibox_total_pct = wb.styles.add_style(
        sz: 11, fg_color: COLORS[:white], bg_color: PIBOX_PURPLE,
        alignment: { horizontal: :center, vertical: :center },
        border: { style: :thin, color: PIBOX_PURPLE },
        format_code: '0%',
      )
      # Nota al pie del banner: aclara el criterio del informe sin competir
      # visualmente con las tablas.
      @s_pibox_nota = wb.styles.add_style(
        sz: 9, i: true, fg_color: PIBOX_PURPLE,
        alignment: { horizontal: :center, vertical: :center, wrap_text: false },
      )
    end

    # v3.7: getters para que los controllers/helpers puedan armar el resumen
    # ejecutivo inline con los estilos pibox.
    attr_reader :s_pibox_banner, :s_pibox_header, :s_pibox_cell,
                :s_pibox_cell_cop, :s_pibox_cell_pct,
                :s_pibox_total, :s_pibox_total_cop, :s_pibox_total_pct,
                :s_pibox_nota

    def banner(title, subtitle, n_cols)
      @ws.add_row([title]    + Array.new(n_cols - 1), style: @s_title,    height: 24)
      @ws.add_row([subtitle] + Array.new(n_cols - 1), style: @s_subtitle, height: 16)
      @ws.add_row(Array.new(n_cols, nil))
      @ws.merge_cells "A1:#{cell_ref(1, n_cols)}"
      @ws.merge_cells "A2:#{cell_ref(2, n_cols)}"
      @current_row = 4
      self
    end

    def section_title(title, n_cols = 4)
      @ws.add_row([title] + Array.new(n_cols - 1), style: @s_section, height: 20)
      @ws.merge_cells "A#{@current_row}:#{cell_ref(@current_row, n_cols)}"
      @current_row += 1
      @ws.add_row(Array.new(n_cols, nil))
      @current_row += 1
      self
    end

    # KPI grid: pares [label, value]. ncols = columnas (2/3/4).
    def kpi_section(title, kpis, ncols: 4)
      section_title(title, ncols * 2)
      kpis.each_slice(ncols) do |slice|
        labels = []
        vals   = []
        slice.each do |kpi|
          labels << kpi[0]
          vals   << kpi[1]
        end
        labels.fill(nil, labels.size...ncols)
        vals.fill(nil, vals.size...ncols)
        row_vals = labels.zip(vals).flatten
        styles   = Array.new(ncols) { [@s_kpi_label, @s_kpi_val] }.flatten
        @ws.add_row(row_vals, style: styles, height: 22)
        @current_row += 1
      end
      @ws.add_row([])
      @current_row += 1
      self
    end

    def headers(cols)
      @header_count = cols.size
      @ws.add_row(cols, style: @s_header, height: 28)
      @current_row += 1
      self
    end

    # @param vals [Array] valores en orden de columnas
    # @param right_align [Array<Integer>] índices (1-based) de columnas a alinear derecha
    # @param money_cols [Array<Integer>] (v3) índices (1-based) a formatear como COP
    # @param cell_styles [Hash{Integer=>Object}] override de estilo por columna (1-based);
    #        tiene prioridad sobre money_cols y right_align.
    # @param date_cols [Array<Integer>] (v3.3.122) índices (1-based) que llevan
    #        un Time/DateTime y se escriben como FECHA real de Excel. Si el valor
    #        no es Time (vacío, por ejemplo) cae al comportamiento normal.
    # @param text_cols [Array<Integer>] (v3.3.122) índices (1-based) forzados a
    #        texto. Necesario para IDs, teléfonos y números de orden: caxlsx
    #        autodetecta '1244' o '3001234567' como número y se pierden los
    #        ceros a la izquierda / cambia el tipo respecto del archivo original.
    # @param formula_cols [Array<Integer>] índices (1-based) que llevan una fórmula
    #        armada por el código ("=J5*10%"). El workbook deja escape_formulas
    #        prendido (defensa anti-inyección: un nombre que empiece con "=" queda
    #        como texto), así que se apaga SOLO en estas celdas.
    # @param formula_values [Array, nil] resultado ya calculado de cada fórmula
    #        (nil en las demás columnas). Se guarda como valor en caché: la celda
    #        muestra el número aunque Excel abra en Vista Protegida (que no
    #        recalcula) y la fórmula se ve en la barra al hacer clic.
    def data_row(vals, right_align: [], money_cols: [], date_cols: [], text_cols: [], cell_styles: {}, formula_cols: [], formula_values: nil)
      # Los estilos dependen solo de la POSICIÓN de la columna, no del valor, y
      # todas las filas de una hoja se escriben con los mismos parámetros. Antes
      # se rearmaba el array en cada llamada: en un export de 100.000 filas × 20
      # columnas eran millones de bloques y arrays temporales tirados a la basura.
      # Se cachea por firma. Quedan afuera date_cols y cell_styles, que sí miran
      # el valor de la celda.
      if date_cols.empty? && cell_styles.empty?
        clave = [vals.size, right_align, money_cols, text_cols, formula_cols]
        par = (@cache_estilos ||= {})[clave] ||= begin
          st = vals.each_index.map do |i|
            col = i + 1
            next @s_data_money if money_cols.include?(col)
            right_align.include?(col) ? @s_data_right : @s_data
          end
          # nil = autodetección de caxlsx, igual que el camino largo cuando no
          # hay text_cols.
          ty = text_cols.empty? ? nil : vals.each_index.map { |i| text_cols.include?(i + 1) ? :string : nil }
          [st, ty, escapes_para(vals.size, formula_cols)]
        end
        @ws.add_row(vals, style: par[0], types: par[1], escape_formulas: par[2], formula_values: formula_values)
        @current_row += 1
        return self
      end

      styles = vals.each_index.map do |i|
        col = i + 1
        next cell_styles[col] if cell_styles.key?(col)
        next @s_data_money if money_cols.include?(col)
        next @s_data_date  if date_cols.include?(col) && vals[i].is_a?(Time)
        right_align.include?(col) ? @s_data_right : @s_data
      end
      # nil = autodetección de caxlsx (comportamiento previo de todos los demás
      # reportes, que no pasan date_cols/text_cols).
      types = vals.each_index.map do |i|
        col = i + 1
        next :time   if date_cols.include?(col) && vals[i].is_a?(Time)
        next :string if text_cols.include?(col)
        nil
      end
      @ws.add_row(vals, style: styles, types: types, escape_formulas: escapes_para(vals.size, formula_cols),
                  formula_values: formula_values)
      @current_row += 1
      self
    end

    # nil = lo que diga el workbook (escapar); false en una celda = es fórmula.
    def escapes_para(n, formula_cols)
      return nil if formula_cols.empty?
      Array.new(n) { |i| !formula_cols.include?(i + 1) }
    end

    # Cierra hoja: autofit, freeze, oculta gridlines
    def finalize(freeze_row: nil)
      @ws.sheet_view.show_grid_lines = false
      @ws.sheet_view.pane do |p|
        if freeze_row
          p.state       = :frozen
          p.y_split     = freeze_row - 1
          p.top_left_cell = "A#{freeze_row}"
          p.active_pane = :bottom_left
        end
      end
      # Auto-fit aproximado por longitud
      autofit_columns
      self
    end

    # ─────────────────────────────────────────────────────────────────────
    # Helpers para reportes ejecutivos (estilo Pibox)
    # ─────────────────────────────────────────────────────────────────────

    # Banner de título grande para reportes ejecutivos.
    # Fondo morado claro, texto bold morado oscuro, mergeado en `span` cols.
    def report_main_title(text, span: 5)
      @ws.add_row([text] + Array.new(span - 1), style: @s_report_title, height: 28)
      @ws.merge_cells "A#{@current_row}:#{cell_ref(@current_row, span)}"
      @current_row += 1
      @ws.add_row(Array.new(span, nil))
      @current_row += 1
      self
    end

    # Tabla simple estilo reporte. Header morado + valores con borders.
    # @param value_styles [Array<Symbol>] tipo de celda: :text (default),
    #        :money, :money_neg, :pct
    def report_table(headers, values, value_styles: nil, title: nil, title_span: nil)
      n_cols = headers.size
      span = title_span || n_cols

      if title
        @ws.add_row([title] + Array.new(n_cols - 1), style: @s_report_title, height: 26)
        @ws.merge_cells "A#{@current_row}:#{cell_ref(@current_row, span)}"
        @current_row += 1
      end

      @ws.add_row(headers, style: @s_report_header, height: 24)
      @current_row += 1

      values.each do |row|
        styles = row.each_index.map { |i| report_style_for(value_styles ? value_styles[i] : :text) }
        @ws.add_row(row, style: styles, height: 22)
        @current_row += 1
      end

      # fila vacía separadora
      @ws.add_row(Array.new(n_cols, nil))
      @current_row += 1
      self
    end

    # Tabla con fila de TOTAL destacada (fondo morado pleno + blanco bold).
    def report_table_with_total(headers, values, total_row:, value_styles: nil,
                                 total_styles: [:total, :total, :total_money, :total_pct])
      n_cols = headers.size
      @ws.add_row(headers, style: @s_report_header, height: 24)
      @current_row += 1

      values.each do |row|
        styles = row.each_index.map { |i| report_style_for(value_styles ? value_styles[i] : :text) }
        @ws.add_row(row, style: styles, height: 22)
        @current_row += 1
      end

      total_st = total_row.each_index.map { |i| report_style_for(total_styles[i] || :total) }
      @ws.add_row(total_row, style: total_st, height: 26)
      @current_row += 1

      @ws.add_row(Array.new(n_cols, nil))
      @current_row += 1
      self
    end

    # Inserta una imagen (logo). file_path debe ser absoluta y existir.
    # row/col 1-based. width/height en píxeles.
    def add_image(file_path, row: nil, col: nil, width: 120, height: 60)
      return self unless file_path && File.exist?(file_path)
      target_row = row || @current_row
      target_col = col || 1
      @ws.add_image(image_src: file_path) do |i|
        i.width  = width
        i.height = height
        i.start_at(target_col - 1, target_row - 1)
      end
      self
    rescue => e
      Rails.logger.warn("[ExcelExportService] add_image fallo: #{e.class}: #{e.message}") if defined?(Rails)
      self
    end

    # Avanza N filas en blanco (para spacing entre secciones).
    def blank_rows(n = 1)
      n.times do
        @ws.add_row([])
        @current_row += 1
      end
      self
    end

    # Setea anchos de columna explícitos (sin pasar por autofit_columns).
    def set_column_widths(*widths)
      @ws.column_widths(*widths)
      self
    end

    private

    # Mapea símbolo a estilo concreto del reporte ejecutivo.
    def report_style_for(sym)
      case sym
      when :money       then @s_report_cell_money
      when :money_neg   then @s_report_cell_money_neg
      when :pct         then @s_report_cell_pct
      when :total       then @s_report_total
      when :total_money then @s_report_total_money
      when :total_pct   then @s_report_total_pct
      else                   @s_report_cell
      end
    end

    # Hojas sin `headers` (solo banner + kpi_section, como el "Resumen Ejecutivo"
    # de Evasión) también se miden: con use_autowidth apagado, una columna sin
    # ancho fijado sale con ancho 0 y Excel la muestra oculta — la hoja se veía
    # vacía aunque tenía los datos. Ahí se cuentan las columnas de las filas con
    # más de un valor, para que el título combinado del banner no ensanche la A.
    def autofit_columns
      filas = @ws.rows
      unless @header_count
        filas = filas.select { |row| row.cells.count { |c| !c.value.nil? } > 1 }
        return if filas.empty?
      end
      n = @header_count || filas.map { |row| row.cells.size }.max
      widths = Array.new(n, 10)
      filas.each do |row|
        row.cells.each_with_index do |cell, i|
          next unless i < n
          v = cell.value.to_s
          widths[i] = [widths[i], [v.length + 2, 50].min].max
        end
      end
      @ws.column_widths(*widths)
    end

    def cell_ref(row, col_index)
      col_letters = ""
      n = col_index
      while n > 0
        n, rem = (n - 1).divmod(26)
        col_letters = (rem + "A".ord).chr + col_letters
      end
      "#{col_letters}#{row}"
    end
  end
end
