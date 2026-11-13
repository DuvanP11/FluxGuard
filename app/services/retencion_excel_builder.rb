# app/services/retencion_excel_builder.rb
# Excel del módulo "Motor de Retención".
#
# 2 hojas:
#   1. Resumen   — ganadores, cumplimiento en cantidad y porcentaje, la plata
#                  pagada a los que cumplían y a los que no, el desglose de qué
#                  regla se rompió y la distribución de días sin usar la app.
#   2. Detallado — un renglón por pago, con las columnas del reporte y las de
#                  auditoría de reglas.
#
# Devuelve { data:, filename:, mimetype: } porque es lo que espera
# ApplicationController#send_xlsx (que audita la descarga por construcción).

require "caxlsx"

class RetencionExcelBuilder
  COLORS = {
    azul:      "0369A1",
    azul_dk:   "0C4A6E",
    azul_lt:   "E0F2FE",
    white:     "FFFFFF",
    gris_hdr:  "4B5563",
    rojo_lt:   "FEE2E2",
    rojo:      "991B1B",
    verde_lt:  "DCFCE7",
    verde:     "065F46",
    border:    "B0B0B0",
  }.freeze

  NUM_FMT   = "#,##0.00".freeze
  PCT_FMT   = "0.0\\%".freeze
  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze

  COLS = [
    ["Fecha de Pago",               20, :fecha_de_pago],
    ["Fecha del Servicio",          20, :fecha_servicio],
    ["ID del Servicio",             26, :id_servicio],
    ["ID del Pasajero",             26, :id_pasajero],
    ["Nombre del Pasajero",         30, :nombre_pasajero],
    ["ID del Piloto",               26, :id_piloto],
    ["Nombre del Piloto",           30, :nombre_piloto],
    ["Tipo de Servicio",            16, :tipo_servicio],
    ["País",                         8, :pais],
    ["Ciudad",                      16, :ciudad],
    ["Medio de Pago",               16, :medio_de_pago],
    ["Descripción del Pago",        38, :descripcion_pago],
    ["Valor de Pago Recibido",      16, :valor_pago_recibido],
    ["Final Cost",                  12, :final_cost],
    ["Moneda",                       9, :moneda],
    ["Días sin Usar la App",        14, :dias_sin_usar_app],
    ["Cumple Inactividad",          14, :cumple_inactividad],
    ["Días desde Retención Previa", 16, :dias_desde_retencion_previa],
    ["Cumple sin Retención Previa", 16, :cumple_sin_retencion_previa],
    ["Cumple Tipo de Servicio",     14, :cumple_tipo_servicio],
    ["Cumple Valor",                12, :cumple_valor],
    ["Descuento en el Viaje",       14, :descuento_en_viaje],
    ["Cuadra con el Viaje",         14, :cuadra_con_el_viaje],
    ["Cumple Todas",                12, :cumple_todas],
    ["ID de la Transacción",        26, :id_transaccion],
  ].freeze

  BOOL   = %i[cumple_inactividad cumple_sin_retencion_previa cumple_tipo_servicio
              cumple_valor cuadra_con_el_viaje cumple_todas].freeze
  MONEY  = %i[valor_pago_recibido final_cost descuento_en_viaje].freeze
  TEXTO  = %i[id_servicio id_pasajero id_piloto id_transaccion].freeze

  def self.build(filas:, estadisticas:, filtros:)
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
    wb.use_autowidth = false
    init_styles(wb)

    write_resumen(wb)
    write_detallado(wb)

    {
      data:     pkg.to_stream.read,
      filename: "Picap_Motor_Retencion_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx",
      mimetype: XLSX_MIME,
    }
  end

  private

  def init_styles(wb)
    s = wb.styles
    b = { style: :thin, color: COLORS[:border] }
    @s = {
      titulo:    s.add_style(b: true, sz: 16, fg_color: COLORS[:white], bg_color: COLORS[:azul],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      subtitulo: s.add_style(sz: 11, fg_color: COLORS[:white], bg_color: COLORS[:azul_dk],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      seccion:   s.add_style(b: true, sz: 12, bg_color: COLORS[:azul_lt],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: b),
      hdr:       s.add_style(b: true, fg_color: COLORS[:white], bg_color: COLORS[:gris_hdr],
                             alignment: { horizontal: :center, vertical: :center, wrap_text: true }, border: b),
      celda:     s.add_style(alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: b),
      num:       s.add_style(format_code: NUM_FMT, alignment: { horizontal: :right, vertical: :center }, border: b),
      entero:    s.add_style(format_code: "#,##0", alignment: { horizontal: :right, vertical: :center }, border: b),
      pct:       s.add_style(format_code: PCT_FMT, alignment: { horizontal: :right, vertical: :center }, border: b),
      si:        s.add_style(b: true, bg_color: COLORS[:verde_lt], fg_color: COLORS[:verde],
                             alignment: { horizontal: :center, vertical: :center }, border: b),
      no:        s.add_style(b: true, bg_color: COLORS[:rojo_lt], fg_color: COLORS[:rojo],
                             alignment: { horizontal: :center, vertical: :center }, border: b),
      # Los ids son hex de 24 caracteres: van como texto o Excel los rompe en
      # notación científica cuando le tocan solo dígitos.
      texto:     s.add_style(format_code: "@",
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }, border: b),
    }
  end

  def write_resumen(wb)
    wb.add_worksheet(name: "Resumen") do |ws|
      ws.column_widths(38, 16, 16, 16, 16)

      ws.add_row(["Motor de Retención — Resumen", nil, nil, nil, nil], style: Array.new(5, @s[:titulo]))
      ws.rows.last.height = 30
      ws.merge_cells("A1:E1")

      sub = "Vigencia: #{@f[:vig_desde]} → #{@f[:vig_hasta]}"
      sub += "  ·  País: #{@f[:pais]}"     if @f[:pais].to_s != ""
      sub += "  ·  Ciudad: #{@f[:ciudad]}" if @f[:ciudad].to_s != ""
      ws.add_row([sub, nil, nil, nil, nil], style: Array.new(5, @s[:subtitulo]))
      ws.rows.last.height = 22
      ws.merge_cells("A2:E2")

      reglas = "Reglas aplicadas: #{@f[:dias_inactividad]} días sin usar la app · " \
               "sin retención en #{@f[:dias_retencion_previa]} días · " \
               "valor #{(@f[:valor_cents].to_f / 100).round(2)} · " \
               "servicios: #{Array(@f[:servicios]).join(', ')}"
      ws.add_row([reglas, nil, nil, nil, nil], style: Array.new(5, @s[:subtitulo]))
      ws.rows.last.height = 22
      ws.merge_cells("A3:E3")
      ws.add_row([])

      seccion(ws, "Alcance de la campaña")
      fila(ws, "Pagos de retención",               @st[:total])
      fila(ws, "Ganadores (pasajeros distintos)",  @st[:ganadores])
      fila(ws, "Pilotos que recibieron el pago",   @st[:pilotos])
      ws.add_row([])

      seccion(ws, "Cumplimiento de las reglas")
      ws.add_row(["", "Cantidad", "% del total", "Pagado", "% del pagado"],
                 style: Array.new(5, @s[:hdr]))
      ws.add_row(["Cumplen TODAS las reglas", @st[:cumplen], @st[:pct_cumplen],
                  @st[:pagado_cumplen].to_f, (100.0 - @st[:pct_pagado_no].to_f).round(1)],
                 style: [@s[:celda], @s[:entero], @s[:pct], @s[:num], @s[:pct]])
      ws.add_row(["NO cumplen", @st[:no_cumplen], @st[:pct_no_cumplen],
                  @st[:pagado_no_cumplen].to_f, @st[:pct_pagado_no]],
                 style: [@s[:celda], @s[:entero], @s[:pct], @s[:num], @s[:pct]])
      ws.add_row(["TOTAL", @st[:total], 100.0, @st[:pagado_total].to_f, 100.0],
                 style: [@s[:seccion], @s[:entero], @s[:pct], @s[:num], @s[:pct]])
      ws.add_row(["Moneda: #{@st[:moneda]}", nil, nil, nil, nil], style: Array.new(5, @s[:celda]))
      ws.add_row([])

      # Un mismo pago puede romper más de una regla, así que estos números no
      # suman `no_cumplen`. Se aclara en la hoja para que nadie los sume.
      seccion(ws, "Qué regla se rompió (un pago puede romper más de una)")
      ws.add_row(["Regla", "Pagos", nil, nil, nil], style: Array.new(5, @s[:hdr]))
      Hash(@st[:rompen]).each do |regla, n|
        ws.add_row([regla, n, nil, nil, nil],
                   style: [@s[:celda], n.to_i.positive? ? @s[:no] : @s[:entero], @s[:celda], @s[:celda], @s[:celda]])
      end
      ws.add_row([])

      seccion(ws, "Días sin usar la app al momento del viaje")
      ws.add_row(["Rango", "Pagos", nil, nil, nil], style: Array.new(5, @s[:hdr]))
      Hash(@st[:dias_inactividad]).each do |rango, n|
        ws.add_row([rango, n, nil, nil, nil], style: [@s[:celda], @s[:entero], @s[:celda], @s[:celda], @s[:celda]])
      end
      ws.add_row([])

      corte(ws, "Por país",    @st[:por_pais])
      corte(ws, "Por ciudad",  @st[:por_ciudad])
      corte(ws, "Por tipo de servicio", @st[:por_servicio])
    end
  end

  def seccion(ws, titulo)
    ws.add_row([titulo, nil, nil, nil, nil], style: Array.new(5, @s[:seccion]))
    ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
  end

  def fila(ws, etiqueta, valor)
    ws.add_row([etiqueta, valor, nil, nil, nil],
               style: [@s[:celda], @s[:entero], @s[:celda], @s[:celda], @s[:celda]])
  end

  def corte(ws, titulo, datos)
    return if Hash(datos).empty?
    seccion(ws, titulo)
    ws.add_row([titulo.sub("Por ", "").capitalize, "Pagos", "Cumplen", "No cumplen", "Pagado"],
               style: Array.new(5, @s[:hdr]))
    Hash(datos).each do |k, v|
      ws.add_row([k, v[:total], v[:cumplen], v[:no_cumplen], v[:pagado].to_f],
                 style: [@s[:celda], @s[:entero], @s[:entero],
                         v[:no_cumplen].to_i.positive? ? @s[:no] : @s[:entero], @s[:num]])
    end
    ws.add_row([])
  end

  def write_detallado(wb)
    wb.add_worksheet(name: "Detallado") do |ws|
      ws.column_widths(*COLS.map { |_, w, _| w })
      ws.add_row(COLS.map(&:first), style: Array.new(COLS.size, @s[:hdr]))

      COLS.each_with_index do |(_, _, key), i|
        next unless BOOL.include?(key)
        @bool_idx ||= []
        @bool_idx << i
      end

      @filas.each do |f|
        vals = COLS.map do |_, _, key|
          v = f[key]
          BOOL.include?(key) ? (v ? "Sí" : "No") : v
        end
        estilos = COLS.map do |_, _, key|
          if BOOL.include?(key)   then (f[key] ? @s[:si] : @s[:no])
          elsif MONEY.include?(key) then @s[:num]
          elsif TEXTO.include?(key) then @s[:texto]
          elsif %i[dias_sin_usar_app dias_desde_retencion_previa].include?(key) then @s[:entero]
          else @s[:celda]
          end
        end
        ws.add_row(vals, style: estilos)
      end

      ultima = Axlsx.col_ref(COLS.size - 1)
      ws.auto_filter = "A1:#{ultima}#{@filas.size + 1}" if @filas.any?
      ws.sheet_view.pane do |p|
        p.state       = :frozen
        p.y_split     = 1
        p.active_pane = :bottom_right
      end
    end
  end
end
