# app/services/pagos_provisiones_claims_excel_builder.rb
# Excel del módulo "Pagos y Provisiones Claims" — provisiones, reclamaciones y
# PQR por booking. Reemplaza al Excel manual "Query_Reclamaciones_pagos".
#
# 2 hojas:
#   1. Resumen   — ventanas usadas, cortes por mes / moneda / estado de
#                  reclamación / estado de PQR / provisión y los VALORES
#                  provisionado-pagado-declarado acumulados POR MONEDA.
#   2. Detallado — una fila por booking, con las 29 columnas del reporte.
#
# Devuelve { data:, filename:, mimetype: } porque es lo que espera
# ApplicationController#send_xlsx (que audita la descarga por construcción).
#
# Los valores NO se suman entre monedas: un total que mezcle COP con MXN no
# significa nada. Por eso el resumen tiene una fila por moneda y ningún gran
# total.

require "caxlsx"

class PagosProvisionesClaimsExcelBuilder
  COLORS = {
    azul:     "1E3A5F",
    azul_dk:  "0F2440",
    azul_lt:  "E8EFF7",
    white:    "FFFFFF",
    gris_hdr: "4B5563",
    verde_lt: "DCFCE7",
    verde:    "065F46",
    ambar_lt: "FEF3C7",
    ambar:    "92400E",
    border:   "B0B0B0",
  }.freeze

  NUM_FMT   = "#,##0.00".freeze
  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze

  # [título, ancho, tipo de celda]. El título es EXACTAMENTE el nombre de la
  # columna de la query (y de la respuesta /cargar), así la fila vale un map
  # directo y el orden nunca se descuadra.
  COLS = [
    ["ID booking",           26, :texto],
    ["Mes",                   8, :celda],
    ["Fecha referencia",     13, :celda],
    ["Ticket PQR web",       22, :texto],
    ["Tiene ticket",         12, :celda],
    ["Fecha PQR",            12, :celda],
    ["Asunto PQR",           40, :celda],
    ["Descripcion del ticket", 45, :celda],
    ["Gestion del agente",   50, :celda],
    ["Estado PQR",           18, :celda],
    ["Adjunto PQR",          60, :celda],
    ["Empresa",              34, :celda],
    ["NIT empresa",          18, :texto],
    ["ID compañía",          26, :texto],
    ["ID usuario",           26, :texto],
    ["Nombre usuario",       28, :celda],
    ["Documento",            16, :texto],
    ["Correo electronico",   30, :celda],
    ["Telefono",             16, :texto],
    ["Provisionada",         26, :celda],
    ["Fecha de provision",   18, :celda],
    ["Valor declarado",      18, :num],
    ["Valor provisionado",   18, :num],
    ["Valor pagado",         18, :num],
    ["Fecha de pago",        12, :celda],
    ["Agente que pago",      30, :celda],
    ["Moneda",               10, :celda],
    ["Estado reclamacion",   30, :celda],
    ["Observaciones",        60, :celda],
  ].freeze

  def self.build(filas:, estadisticas:, desde:, hasta:, desde_claims:, hasta_claims:)
    new(filas, estadisticas, desde, hasta, desde_claims, hasta_claims).call
  end

  def initialize(filas, estadisticas, desde, hasta, desde_claims, hasta_claims)
    @filas   = Array(filas)
    @st      = estadisticas || {}
    @desde   = desde
    @hasta   = hasta
    @desde_c = desde_claims
    @hasta_c = hasta_claims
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
      filename: "Picap_Pagos_Provisiones_Claims_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx",
      mimetype: XLSX_MIME,
    }
  end

  private

  def init_styles(wb)
    s = wb.styles
    @s = {
      titulo:    s.add_style(b: true, sz: 16, fg_color: COLORS[:white], bg_color: COLORS[:azul],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      subtitulo: s.add_style(sz: 11, fg_color: COLORS[:white], bg_color: COLORS[:azul_dk],
                             alignment: { horizontal: :left, vertical: :center, indent: 1 }),
      seccion:   s.add_style(b: true, sz: 12, bg_color: COLORS[:azul_lt],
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
      # IDs (booking, usuario, compañía), NIT, documento y teléfono van como
      # texto o Excel los rompe en notación científica cuando le tocan solo
      # dígitos.
      texto:     s.add_style(format_code: "@",
                             alignment: { horizontal: :left, vertical: :center, indent: 1 },
                             border: { style: :thin, color: COLORS[:border] }),
      si:        s.add_style(b: true, bg_color: COLORS[:verde_lt], fg_color: COLORS[:verde],
                             alignment: { horizontal: :center, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
      otro_mes:  s.add_style(bg_color: COLORS[:ambar_lt], fg_color: COLORS[:ambar],
                             alignment: { horizontal: :center, vertical: :center },
                             border: { style: :thin, color: COLORS[:border] }),
    }
  end

  N = 5 # columnas del Resumen

  def write_resumen(wb)
    wb.add_worksheet(name: "Resumen") do |ws|
      ws.column_widths(36, 18, 18, 18, 18)

      ws.add_row(["Pagos y Provisiones Claims — Resumen", nil, nil, nil, nil], style: Array.new(N, @s[:titulo]))
      ws.rows.last.height = 30
      ws.merge_cells("A1:E1")

      ws.add_row(["Provisiones (bookings): #{@desde} → #{@hasta}", nil, nil, nil, nil],
                 style: Array.new(N, @s[:subtitulo]))
      ws.rows.last.height = 20
      ws.merge_cells("A2:E2")
      ws.add_row(["Claims / PQR: #{@desde_c} → #{@hasta_c}", nil, nil, nil, nil],
                 style: Array.new(N, @s[:subtitulo]))
      ws.rows.last.height = 20
      ws.merge_cells("A3:E3")
      ws.add_row([])

      ws.add_row(["Bookings en el reporte", nil, nil, nil, nil], style: Array.new(N, @s[:seccion]))
      ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
      ws.add_row(["Total", @st[:total] || 0], style: [@s[:celda], @s[:entero]])
      ws.add_row([])

      seccion_valores(ws, "Valor provisionado por moneda (solo Provisionada = SI)", @st[:valor_provisionado_por_moneda])
      seccion_valores(ws, "Valor pagado por moneda",                            @st[:valor_pagado_por_moneda])
      seccion_valores(ws, "Valor declarado por moneda",                         @st[:valor_declarado_por_moneda])

      seccion_cortes(ws, "Por mes",              @st[:por_mes])
      seccion_cortes(ws, "Por moneda",           @st[:por_moneda])
      seccion_cortes(ws, "Por estado reclamación", @st[:por_estado_reclamacion])
      seccion_cortes(ws, "Por estado PQR",       @st[:por_estado_pqr])
      seccion_cortes(ws, "Por provisión",        @st[:por_provisionada])
    end
  end

  def seccion_valores(ws, titulo, datos)
    return if !datos || datos.empty?
    ws.add_row([titulo, nil, nil, nil, nil], style: Array.new(N, @s[:seccion]))
    ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
    ws.add_row(["Moneda", "Valor", nil, nil, nil], style: Array.new(N, @s[:hdr]))
    Hash(datos).each do |moneda, total|
      ws.add_row([moneda, total.to_f], style: [@s[:celda], @s[:num]])
    end
    ws.add_row([])
  end

  # { valor => cantidad }
  def seccion_cortes(ws, titulo, datos)
    ws.add_row([titulo, nil, nil, nil, nil], style: Array.new(N, @s[:seccion]))
    ws.merge_cells("A#{ws.rows.size}:E#{ws.rows.size}")
    ws.add_row(["Valor", "Cantidad", nil, nil, nil], style: Array.new(N, @s[:hdr]))
    Hash(datos).each do |k, v|
      ws.add_row([k, v.is_a?(Hash) ? v[:total] : v], style: [@s[:celda], @s[:entero]])
    end
    ws.add_row([])
  end

  def write_detallado(wb)
    wb.add_worksheet(name: "Detallado") do |ws|
      ws.column_widths(*COLS.map { |_, w, _| w })
      ws.add_row(COLS.map(&:first), style: Array.new(COLS.size, @s[:hdr]))

      @filas.each do |f|
        vals = COLS.map { |titulo, _, _| f[titulo] }
        estilos = COLS.map do |_, _, tipo|
          case tipo
          when :num   then @s[:num]
          when :texto then @s[:texto]
          else             estilo_provision(f["Provisionada"], @s[:celda])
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

  # Pinta la fila completa según la provisión (verde SI, ámbar otro mes) salvo
  # que la celda ya tenga estilo propio de columna.
  def estilo_provision(provisionada, default)
    case provisionada.to_s
    when "SI"          then @s[:si]
    when "SI (provisionada en otro mes)" then @s[:otro_mes]
    else default
    end
  end
end