# app/services/alerta_saldos_excel_builder.rb
# Excel del módulo "Alerta Saldos" — billeteras con saldo sobre el umbral.
#
# 2 hojas:
#   1. Resumen   — conteos del resumen analítico (revisado / con novedad / sin
#                  novedad), cortes por país, tipo de usuario y tipo de
#                  billetera, saldo acumulado POR MONEDA y top 10 de saldos.
#   2. Detallado — una fila por billetera, con las mismas columnas de la
#                  pantalla más la revisión, quién la hizo y el comentario.
#
# Devuelve { data:, filename:, mimetype: } porque es lo que espera
# ApplicationController#send_xlsx (que audita la descarga por construcción).
#
# Los saldos NO se suman entre monedas: un total que mezcle COP con MXN no
# significa nada. Por eso el resumen tiene una fila por moneda y ningún gran
# total.

require "caxlsx"

class AlertaSaldosExcelBuilder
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
    ["Tipo de Billetera",                 22, :tipo_billetera],
    ["Tipo de Usuario",                   16, :tipo_usuario],
    ["País",                              20, :pais],
    ["Moneda",                            10, :moneda],
    ["ID de la Cuenta",                   26, :account_id],
    ["ID Pasajero / Compañía",            26, :id_titular],
    ["Nombre",                            34, :titular],
    ["Saldo Actual",                      18, :saldo_actual],
    ["Umbral",                            16, :umbral],
    ["Último Saldo",                      16, :ultimo_saldo],
    ["Descripción del Último Movimiento", 52, :descripcion_ultimo_mov],
    ["Fecha del Último Movimiento",       22, :fecha_ultimo_mov],
    ["Revisión",                          14, :_revision],
    ["Revisado por",                      18, :_revisor],
    ["Comentario",                        44, :_nota],
  ].freeze

  def self.build(filas:, estadisticas:, desde:, hasta:, pais:, umbrales: {})
    new(filas, estadisticas, desde, hasta, pais, umbrales).call
  end

  def initialize(filas, estadisticas, desde, hasta, pais, umbrales)
    @filas = Array(filas)
    @st    = estadisticas || {}
    @desde = desde
    @hasta = hasta
    @pais  = pais.to_s
    @umbrales = umbrales || {}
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
      filename: "Picap_Alerta_Saldos_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx",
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
      # El ID de cuenta es un hex de 24 caracteres: va como texto o Excel lo
      # rompe en notación científica cuando le tocan solo dígitos.
      texto:     s.add_style(format_code: "@",
                             alignment: { horizontal: :left, vertical: :center, indent: 1 },
                             border: { style: :thin, color: COLORS[:border] }),
    }
  end

  def write_resumen(wb)
    wb.add_worksheet(name: "Resumen") do |ws|
      ws.column_widths(34, 18, 18, 18, 18)

      ws.add_row(["Alerta Saldos — Resumen", nil, nil, nil, nil], style: Array.new(5, @s[:titulo]))
      ws.rows.last.height = 30
      ws.merge_cells("A1:E1")

      filtro = @pais.empty? ? "Todos los países" : "País: #{@pais}"
      ws.add_row(["Último movimiento: #{@desde} → #{@hasta}  ·  #{filtro}", nil, nil, nil, nil],
                 style: Array.new(5, @s[:subtitulo]))
      ws.rows.last.height = 22
      ws.merge_cells("A2:E2")
      ws.add_row([])

      ws.add_row(["Estado de la revisión", nil, nil, nil, nil], style: Array.new(5, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      [
        ["Billeteras sobre el umbral", @st[:total]],
        ["Con Novedad",               @st[:con_novedad]],
        ["Sin Novedad",               @st[:sin_novedad]],
        ["Sin revisar",               @st[:sin_revisar]],
        ["% revisado",                @st[:pct_revisado]],
      ].each { |etq, val| ws.add_row([etq, val], style: [@s[:celda], @s[:entero]]) }
      ws.add_row([])

      seccion_cortes(ws, "Por país",            @st[:por_pais])
      seccion_cortes(ws, "Por tipo de usuario", @st[:por_tipo_usuario])
      seccion_cortes(ws, "Por tipo de billetera", @st[:por_billetera])

      # Saldo acumulado por moneda — sin gran total a propósito.
      ws.add_row(["Saldo acumulado por moneda (no se suman entre sí)", nil, nil, nil, nil],
                 style: Array.new(5, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      ws.add_row(["Moneda", "Saldo acumulado", "Umbral aplicado", nil, nil],
                 style: [@s[:hdr], @s[:hdr], @s[:hdr], @s[:hdr], @s[:hdr]])
      Hash(@st[:saldo_por_moneda]).each do |moneda, total|
        ws.add_row([moneda, total.to_f, @umbrales[moneda].to_f],
                   style: [@s[:celda], @s[:num], @s[:num]])
      end
      ws.add_row([])

      ws.add_row(["Top 10 saldos", nil, nil, nil, nil], style: Array.new(5, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      ws.add_row(["Nombre", "ID de la Cuenta", "Tipo de Usuario", "País", "Saldo"],
                 style: Array.new(5, @s[:hdr]))
      Array(@st[:top_saldos]).each do |t|
        ws.add_row([t[:titular], t[:account_id], t[:tipo_usuario], t[:pais], t[:saldo].to_f],
                   style: [@s[:celda], @s[:texto], @s[:celda], @s[:celda], @s[:num]])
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
          when :_revisor  then rev[:usuario].to_s
          when :_nota     then rev[:nota].to_s
          else f[key]
          end
        end

        estilos = COLS.map do |_, _, key|
          case key
          when :saldo_actual, :umbral, :ultimo_saldo then @s[:num]
          when :account_id, :id_titular              then @s[:texto]
          when :_revision                            then estilo_revision(rev[:resultado])
          else @s[:celda]
          end
        end

        ws.add_row(vals, style: estilos)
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

  def estilo_revision(resultado)
    case resultado.to_s
    when "con_novedad" then @s[:con_nov]
    when "sin_novedad" then @s[:sin_nov]
    else                    @s[:pendiente]
    end
  end
end
