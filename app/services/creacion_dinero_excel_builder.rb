# app/services/creacion_dinero_excel_builder.rb
# Excel del módulo "Creación de Dinero" — transacciones creadas desde Trump.
#
# 2 hojas:
#   1. Resumen   — conteos del resumen analítico (revisado / con novedad / sin
#                  novedad / en lista negra), cortes por país, tipo de usuario
#                  y tipo de transacción, valor POR MONEDA (creado, debitado y
#                  neto) y top 10 de usuarios por valor.
#   2. Detallado — una fila por transacción, con las mismas columnas de la
#                  pantalla más la revisión, la lista, quién la hizo y el
#                  comentario.
#
# Devuelve { data:, filename:, mimetype: } porque es lo que espera
# ApplicationController#send_xlsx (que audita la descarga por construcción).
#
# Los valores NO se suman entre monedas y conservan el signo: una reversión
# desde Trump es el mismo _type con cents negativo.

require "caxlsx"

class CreacionDineroExcelBuilder
  COLORS = {
    morado:    "5B21B6",
    morado_dk: "3B0764",
    morado_lt: "EDE9F5",
    white:     "FFFFFF",
    gris_hdr:  "4B5563",
    rojo_lt:   "FEE2E2",
    rojo:      "991B1B",
    verde_lt:  "DCFCE7",
    verde:     "065F46",
    ambar_lt:  "FEF3C7",
    ambar:     "92400E",
    border:    "B0B0B0",
  }.freeze

  NUM_FMT   = "#,##0.00".freeze
  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze

  COLS = [
    ["Fecha",               20, :fecha],
    ["ID Transacción",      26, :tx_id],
    ["ID Usuario",          26, :passenger_id],
    ["Nombre",              30, :nombre],
    ["Tipo de Usuario",     14, :tipo_usuario],
    ["Documento",           16, :documento],
    ["Celular",             16, :telefono],
    ["Correo",              30, :email],
    ["IMEI",                48, :imei],   # en sessions es un hash largo, no 15 dígitos
    ["País",                18, :pais],
    ["Moneda",              9,  :moneda],
    ["Tipo de Transacción", 44, :tipo_tx],
    ["Restaurada",          11, :transaction_restored],
    ["Desde Trump",         11, :from_trump],
    ["Descripción",         44, :descripcion],
    ["Valor",               16, :valor_tx],
    ["Revisión",            14, :_revision],
    ["Lista",               12, :_lista],
    ["Revisado por",        18, :_revisor],
    ["Comentario",          44, :_nota],
  ].freeze

  # Columnas que van como TEXTO: ids hex de 24 caracteres, documentos,
  # celulares e IMEI. Excel destruye cualquiera de esos en notación
  # científica si le tocan solo dígitos.
  COLS_TEXTO = %i[tx_id passenger_id documento telefono imei].freeze

  def self.build(filas:, estadisticas:, filtros: {})
    new(filas, estadisticas, filtros).call
  end

  def initialize(filas, estadisticas, filtros)
    @filas = Array(filas)
    @st    = estadisticas || {}
    @f     = filtros || {}
  end

  def call
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb = pkg.workbook
    init_styles(wb)

    write_resumen(wb)
    write_detallado(wb)

    {
      data:     pkg.to_stream.read,
      filename: "Picap_Creacion_Dinero_#{@f[:desde]}_#{@f[:hasta]}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx",
      mimetype: XLSX_MIME,
    }
  end

  private

  def init_styles(wb)
    s = wb.styles
    @s = {
      titulo:    s.add_style(b: true, sz: 16, fg_color: COLORS[:white], bg_color: COLORS[:morado],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      subtitulo: s.add_style(sz: 11, fg_color: COLORS[:white], bg_color: COLORS[:morado_dk],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      seccion:   s.add_style(b: true, sz: 12, bg_color: COLORS[:morado_lt],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 },
                             border: { style: :thin, color: COLORS[:border] }),
      hdr:       s.add_style(b: true, fg_color: COLORS[:white], bg_color: COLORS[:gris_hdr],
                             alignment: { horizontal: :center, vertical: :center, wrap_text: true },
                             border: { style: :thin, color: COLORS[:border] }),
      celda:     s.add_style(alignment: { horizontal: :left, vertical: :center, indent: 1 },
                             border: { style: :thin, color: COLORS[:border] }),
      num:       s.add_style(format_code: NUM_FMT, alignment: { horizontal: :right, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
      entero:    s.add_style(format_code: "#,##0", alignment: { horizontal: :right, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
      con_nov:   s.add_style(b: true, bg_color: COLORS[:rojo_lt],  fg_color: COLORS[:rojo],
                             alignment: { horizontal: :center, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
      sin_nov:   s.add_style(b: true, bg_color: COLORS[:verde_lt], fg_color: COLORS[:verde],
                             alignment: { horizontal: :center, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
      pendiente: s.add_style(bg_color: COLORS[:ambar_lt], fg_color: COLORS[:ambar],
                             alignment: { horizontal: :center, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
      texto:     s.add_style(format_code: "@",
                             alignment: { horizontal: :left, vertical: :center, indent: 1 },
                             border: { style: :thin, color: COLORS[:border] }),
    }
  end

  def write_resumen(wb)
    wb.add_worksheet(name: "Resumen") do |ws|
      ws.column_widths(40, 18, 18, 18, 18)

      ws.add_row(["Creación de Dinero — Resumen", nil, nil, nil, nil], style: Array.new(5, @s[:titulo]))
      ws.rows.last.height = 30
      ws.merge_cells("A1:E1")

      filtro = @f[:pais].to_s.empty? ? "Todos los países" : "País: #{@f[:pais]}"
      busq   = @f[:tipo].to_s.empty? ? "" : "  ·  #{@f[:tipo]}: #{@f[:valor]}"
      ws.add_row(["Transacciones desde Trump: #{@f[:desde]} → #{@f[:hasta]}  ·  #{filtro}#{busq}", nil, nil, nil, nil],
                 style: Array.new(5, @s[:subtitulo]))
      ws.rows.last.height = 22
      ws.merge_cells("A2:E2")
      ws.add_row([])

      ws.add_row(["Estado de la revisión", nil, nil, nil, nil], style: Array.new(5, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      [
        ["Transacciones",                 @st[:total]],
        ["Usuarios distintos",            @st[:usuarios]],
        ["Con Novedad",                   @st[:con_novedad]],
        ["Sin Novedad",                   @st[:sin_novedad]],
        ["Sin revisar",                   @st[:sin_revisar]],
        ["De usuarios en lista negra",    @st[:en_lista_negra]],
        ["% revisado",                    @st[:pct_revisado]],
      ].each { |etq, val| ws.add_row([etq, val], style: [@s[:celda], @s[:entero]]) }
      ws.add_row([])

      seccion_cortes(ws, "Por país",                @st[:por_pais])
      seccion_cortes(ws, "Por tipo de usuario",     @st[:por_tipo_usuario])
      seccion_cortes(ws, "Por tipo de transacción", @st[:por_tipo_tx])

      # Valor por moneda — sin gran total a propósito.
      ws.add_row(["Valor por moneda (no se suman entre sí; el signo distingue creación de reversión)", nil, nil, nil, nil],
                 style: Array.new(5, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      ws.add_row(["Moneda", "Transacciones", "Creado (+)", "Debitado (−)", "Neto"],
                 style: Array.new(5, @s[:hdr]))
      Hash(@st[:valor_por_moneda]).each do |moneda, v|
        ws.add_row([moneda, v[:cantidad], v[:creado].to_f, v[:debitado].to_f, v[:neto].to_f],
                   style: [@s[:celda], @s[:entero], @s[:num], @s[:num], @s[:num]])
      end
      ws.add_row([])

      ws.add_row(["Top 10 usuarios por valor", nil, nil, nil, nil], style: Array.new(5, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      ws.add_row(["Nombre", "ID Usuario", "Tipo / País", "Transacciones", "Valor"],
                 style: Array.new(5, @s[:hdr]))
      Array(@st[:top_usuarios]).each do |t|
        etq = [t[:tipo_usuario], t[:pais]].reject { |x| x.to_s.empty? }.join(" · ")
        etq += " · ⛔ lista negra" if t[:lista].to_s == "negra"
        ws.add_row([t[:nombre], t[:sujeto_id], etq, t[:cantidad], t[:valor].to_f],
                   style: [@s[:celda], @s[:texto], @s[:celda], @s[:entero], @s[:num]],
                   types: [nil, :string, nil, nil, nil])
      end
    end
  end

  # { valor => {total:, con_novedad:, sin_novedad:, sin_revisar:} }
  def seccion_cortes(ws, titulo, datos)
    ws.add_row([titulo, nil, nil, nil, nil], style: Array.new(5, @s[:seccion]))
    ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
    ws.add_row([titulo.sub("Por ", "").capitalize, "Total", "Con Novedad", "Sin Novedad", "Sin revisar"],
               style: Array.new(5, @s[:hdr]))
    Hash(datos).each do |k, v|
      ws.add_row([k, v[:total], v[:con_novedad], v[:sin_novedad], v[:sin_revisar]],
                 style: [@s[:celda], @s[:entero], @s[:entero], @s[:entero], @s[:entero]])
    end
    ws.add_row([])
  end

  def write_detallado(wb)
    wb.add_worksheet(name: "Detallado") do |ws|
      ws.column_widths(*COLS.map { |_, w, _| w })
      ws.add_row(COLS.map(&:first), style: Array.new(COLS.size, @s[:hdr]))

      @filas.each do |f|
        rev  = f[:revision].is_a?(Hash) ? f[:revision] : {}
        vals = COLS.map do |_, _, key|
          case key
          when :_revision then etiqueta(rev[:resultado])
          when :_lista    then etiqueta_lista(rev[:lista])
          when :_revisor  then rev[:usuario].to_s
          when :_nota     then rev[:nota].to_s
          else f[key]
          end
        end

        estilos = COLS.map do |_, _, key|
          case key
          when :valor_tx  then @s[:num]
          when *COLS_TEXTO then @s[:texto]
          when :_revision then estilo_revision(rev[:resultado])
          when :_lista    then estilo_lista(rev[:lista])
          else @s[:celda]
          end
        end

        # El estilo "@" no alcanza: caxlsx tipa la celda por el VALOR, y un
        # documento o un IMEI de solo dígitos se guardaría como número (el IMEI,
        # de 15 dígitos, en notación científica). Se fuerza el tipo.
        tipos = COLS.map { |_, _, key| COLS_TEXTO.include?(key) ? :string : nil }
        ws.add_row(vals, style: estilos, types: tipos)
      end

      ultima_col = Axlsx.col_ref(COLS.size - 1)
      ws.auto_filter = "A1:#{ultima_col}#{@filas.size + 1}" if @filas.any?
      ws.sheet_view.pane do |pane|
        pane.state       = :frozen
        pane.y_split     = 1
        pane.active_pane = :bottom_right
      end
    end
  end

  def etiqueta(resultado)
    case resultado.to_s
    when "con_novedad" then "Con Novedad"
    when "sin_novedad" then "Sin Novedad"
    else                    "Sin revisar"
    end
  end

  def etiqueta_lista(lista)
    case lista.to_s
    when "negra"  then "Lista negra"
    when "blanca" then "Lista blanca"
    else               ""
    end
  end

  def estilo_revision(resultado)
    case resultado.to_s
    when "con_novedad" then @s[:con_nov]
    when "sin_novedad" then @s[:sin_nov]
    else                    @s[:pendiente]
    end
  end

  def estilo_lista(lista)
    case lista.to_s
    when "negra"  then @s[:con_nov]
    when "blanca" then @s[:sin_nov]
    else               @s[:celda]
    end
  end
end
