# app/services/recaudos_resumen_helpers.rb
# Helpers compartidos para el "Resumen Ejecutivo" de Recaudos.
# Usado por:
#   - Api::ExportarController#recaudos     (descarga directa del xlsx)
#   - Api::RecaudosController#enviar_email (xlsx + HTML por mail)
#
# Mantiene la lógica pura (no toca ClickHouse ni ActionController). El cálculo
# que requiere queries CH (recuperacion_calcular) se hace en el controller y
# se le pasa las filas + balances ya cargados.

module RecaudosResumenHelpers
  MESES_ES = %w[
    ENERO FEBRERO MARZO ABRIL MAYO JUNIO
    JULIO AGOSTO SEPTIEMBRE OCTUBRE NOVIEMBRE DICIEMBRE
  ].freeze

  # La regla de deuda (fecha de corte + estado_real) vive en RecaudosDeudaService.
  CON_DIFERENCIA_STATES = RecaudosDeudaService::CON_DIFERENCIA_STATES

  module_function

  # Devuelve [mes_ant_desde, mes_ant_hasta] como YYYY-MM-DD.
  # - Si el rango actual cubre un mes natural completo, devuelve el mes anterior
  #   natural completo (1° al último día).
  # - Si es un rango parcial, corre el mismo rango 1 mes atrás.
  def rango_mes_anterior(desde, hasta)
    d = Date.parse(desde.to_s)
    h = Date.parse(hasta.to_s)
    if d.day == 1 && h == Date.new(d.year, d.month, -1)
      prev = d.prev_month
      return [prev.strftime("%Y-%m-%d"), Date.new(prev.year, prev.month, -1).strftime("%Y-%m-%d")]
    end
    [d.prev_month.strftime("%Y-%m-%d"), h.prev_month.strftime("%Y-%m-%d")]
  rescue
    [(Date.today - 60).strftime("%Y-%m-%d"), (Date.today - 30).strftime("%Y-%m-%d")]
  end

  # Nombre del mes en español para `desde` (YYYY-MM-DD).
  def mes_label(desde)
    d = Date.parse(desde.to_s)
    MESES_ES[d.month - 1] || d.strftime("%B").upcase
  rescue
    "PERÍODO"
  end

  # Nombre del mes ANTERIOR al rango (para la celda "RECUPERACIÓN <MES>").
  def mes_anterior_label(desde)
    d = Date.parse(desde.to_s)
    MESES_ES[d.prev_month.month - 1] || ""
  rescue
    ""
  end

  # Cálculo puro de recuperación del mes anterior, a partir de sus filas YA
  # enriquecidas por RecaudosDeudaService.enriquecer!.
  #
  # Pérdida del mes anterior = lo que quedó imputado al vencer SU plazo
  # (`deuda_imputada`). Recuperado = lo que de eso ya no arrastra hoy, es decir
  # `deuda_imputada - deuda_hoy`. Un piloto que saldó después del 5 tiene
  # deuda_hoy = 0 y recupera todo; uno que abonó a medias recupera la parte.
  #
  # @param ant_rows [Array<Hash>] filas del mes anterior, ya enriquecidas
  # @return [Hash] { recuperacion:, bookings_recuperados:, total_perdidas_mes_ant: }
  def calcular_recuperacion(ant_rows, _balances = nil)
    debe_rows = ant_rows.select do |r|
      r["tipo_deuda"].to_s == "PICASH" &&
        r["deuda_imputada"].to_f > RecaudosDeudaService::EPSILON
    end

    total_perdidas_mes_ant = debe_rows.sum { |r| r["deuda_imputada"].to_f }
    recuperacion = debe_rows.sum do |r|
      [r["deuda_imputada"].to_f - r["deuda_hoy"].to_f, 0.0].max
    end
    bookings_recuperados = debe_rows.count do |r|
      r["deuda_hoy"].to_f <= RecaudosDeudaService::EPSILON
    end

    {
      recuperacion:           recuperacion.round(2),
      bookings_recuperados:   bookings_recuperados,
      total_perdidas_mes_ant: total_perdidas_mes_ant.round(2),
    }
  end

  # Cálculo puro del Resumen Ejecutivo (las 3 tablas del informe). Única fuente
  # de verdad: la usa el xlsx del export, el del email y el sub-tab "Resumen"
  # del portal, así que los tres muestran exactamente lo mismo.
  #
  # @param rows  [Array<Hash>] TODAS las filas del período (Picash + Ida y Vuelta),
  #   ya enriquecidas con estado_real por RecaudosDeudaService.enriquecer!
  # @param recup [Hash] salida de calcular_recuperacion del mes anterior
  def calcular_resumen(rows, desde, hasta, recup)
    # La pérdida es lo IMPUTADO a cada booking (la parte del rojo del piloto que
    # le tocó), no el recaudo completo. Ver RecaudosDeudaService.imputar!.
    perdida_rows  = rows.select { |r| r["deuda_imputada"].to_f > RecaudosDeudaService::EPSILON }
    # Un recaudo invertido no es plata recaudada: no suma al RECAUDO, sí a las
    # pérdidas (como "error de reporte"). Ver RecaudosDeudaService.invertido?.
    error_rows    = rows.select { |r| RecaudosDeudaService.invertido?(r) }
    total_recaudo = rows.reject { |r| RecaudosDeudaService.invertido?(r) }.sum { |r| r["total_positivo"].to_f }.round(2)
    perdidas_error = error_rows.sum { |r| r["deuda_imputada"].to_f }.round(2)
    perdidas      = perdida_rows.sum { |r| r["deuda_imputada"].to_f }.round(2)
    pct_perdidas  = total_recaudo > 0 ? -(perdidas / total_recaudo) : 0.0
    recuperacion  = recup[:recuperacion].to_f
    total_neto    = (-perdidas + recuperacion).round(2)

    por_compania = perdida_rows
      .group_by do |r|
        [r["company_id"].to_s, r["comercio"].to_s, r["ciudad"].to_s, RecaudosDeudaService.invertido?(r)]
      end
      .map do |(cid, nombre, ciudad, error), grupo|
        {
          company_id: cid,
          comercio:   (nombre.empty? ? cid : nombre) + (error ? " · error de reporte" : ""),
          ciudad:     ciudad,
          bookings:   grupo.size,
          pendiente:  -grupo.sum { |r| r["deuda_imputada"].to_f }.round(2),
        }
      end
      .sort_by { |h| h[:pendiente] }

    total_pendientes = por_compania.sum { |h| h[:pendiente] }.round(2)
    por_compania = por_compania.map do |h|
      h.merge(pct: total_pendientes != 0 ? (h[:pendiente] / total_pendientes) : 0.0)
    end

    {
      desde:              desde.to_s,
      hasta:              hasta.to_s,
      mes_label:          mes_label(desde),
      mes_anterior_label: mes_anterior_label(desde),
      fecha_corte:        RecaudosDeudaService.fecha_corte(hasta),
      corte_label:        RecaudosDeudaService.corte_label(hasta),
      corte_vencido:      RecaudosDeudaService.corte_vencido?(hasta),
      total_recaudo:      total_recaudo,
      perdidas:           perdidas,
      pct_perdidas:       pct_perdidas,
      recuperacion:       recuperacion.round(2),
      total_neto:         total_neto,
      bookings_perdida:   perdida_rows.size,
      perdidas_error_reporte: perdidas_error,
      bookings_error_reporte: error_rows.size,
      por_compania:       por_compania,
      total_pendientes:   total_pendientes,
      recuperacion_periodo: recup[:periodo].to_s,
      bookings_recuperados: recup[:bookings_recuperados].to_i,
    }
  end

  # Renderiza la hoja "Resumen Ejecutivo" en un SheetHelper de ExcelExportService.
  # Genera: título morado + 3 tablas (período/recaudo/pérdidas, perdida-
  # recuperacion-total, pivot por compañía) + logo Pibox sobre el título.
  #
  # v3.2 (May 2026): rediseño visual completo. Banner morado, headers blancos
  # bold sobre fondo morado, valores monetarios en formato COP sin decimales,
  # fila de total destacada en morado pleno. El logo se agrega AL FINAL del
  # render para evitar interferencias con los estilos de celdas.
  def render_resumen_ejecutivo(s, rows, desde, hasta, recup, logo_path: nil)
    rs                 = calcular_resumen(rows, desde, hasta, recup)
    mes_actual_lbl     = rs[:mes_label]
    mes_ant_lbl        = rs[:mes_anterior_label]
    total_recaudo      = rs[:total_recaudo]
    perdidas           = rs[:perdidas]
    pct_perdidas       = rs[:pct_perdidas]
    total_pendientes   = rs[:total_pendientes]
    pendientes_con_pct = rs[:por_compania]

    # Anchos: A más ancho (etiquetas largas + nombres de compañía), resto medianos.
    s.set_column_widths(32, 22, 22, 22, 18)

    # Reservar 3 filas en blanco arriba para colocar el logo al final.
    s.blank_rows(3)

    # Banner principal: "INFORME DE PÉRDIDAS EN LOS RECAUDOS"
    s.report_main_title("INFORME DE PÉRDIDAS EN LOS RECAUDOS", span: 5)

    # Tabla 1: período | recaudo | pérdidas | % pérdidas
    s.report_table(
      ["PERÍODO", "RECAUDO", "PERDIDAS", "% PERDIDAS"],
      [[mes_actual_lbl, total_recaudo, -perdidas, pct_perdidas]],
      value_styles: [:text, :money, :money_neg, :pct],
    )

    # Tabla 2: pérdida mes | recuperación mes ant | total
    total_neto = rs[:total_neto]
    s.report_table(
      ["PERDIDA #{mes_actual_lbl}", "RECUPERACIÓN #{mes_ant_lbl}", "TOTAL PERDIDAS"],
      [[-perdidas, rs[:recuperacion], total_neto]],
      value_styles: [:money_neg, :money, :money_neg],
    )

    # Tabla 3: pivot por compañía
    if pendientes_con_pct.any?
      # Una sola tabla con la fila de total al final (estilo "total" destacado)
      filas = pendientes_con_pct.map { |h| [h[:comercio], h[:ciudad], h[:pendiente], h[:pct]] }
      filas << ["Total general", "", total_pendientes, 1.0]
      # value_styles aplica a TODAS las filas de la tabla. La última fila tiene
      # los mismos estilos que las demás (money_neg/pct), pero el contraste se
      # marca por el contenido "Total general".
      s.report_table(
        ["COMPAÑÍA", "Ciudad", "Suma de PENDIENTE", "PORCENTAJE"],
        filas,
        value_styles: [:text, :text, :money_neg, :pct],
      )
    else
      s.report_table(
        ["COMPAÑÍA", "Ciudad", "Suma de PENDIENTE", "PORCENTAJE"],
        [["— Sin pendientes —", "", 0, 0]],
        value_styles: [:text, :text, :money_neg, :pct],
      )
    end

    s.ws.sheet_view.show_grid_lines = false

    # Logo al final, sobre las filas vacías reservadas al inicio. Se agrega
    # acá (no al principio) para evitar que add_image interfiera con el
    # rendering de los estilos de las celdas.
    if logo_path && File.exist?(logo_path)
      s.add_image(logo_path, row: 1, col: 1, width: 160, height: 64)
    end

    s
  end

  # Hoja "Detalle" estándar (Picash o Ida y Vuelta). Comparte el formato entre
  # el export directo y el adjunto del email.
  # v3.2: columnas monetarias en formato COP ("$ #,##0", sin decimales).
  # v3.3.119: "Saldo fin de mes" pasó a ser "Saldo al corte", con la fecha del
  #   corte en el encabezado — ahora la deuda se juzga al día 5 del mes
  #   siguiente, no al último día del período.
  DETALLE_HEADERS_BASE = [
    "Fecha servicio", "Booking ID", "Piloto ID", "Piloto Nombre",
    "Comercio ID", "Comercio Nombre", "Ciudad", "Moneda",
    "Valor servicio", "Recaudo +", "Recaudo −", "Recaudo neto",
    "Saldo actual",
  ].freeze
  # Columnas monetarias (1-based): 9..15 = Valor servicio, Recaudo +, Recaudo −,
  # Recaudo neto, Saldo actual, Saldo al corte, Deuda imputada.
  DETALLE_MONEY_COLS = [9, 10, 11, 12, 13, 14, 15].freeze

  def detalle_headers(hasta)
    corte = RecaudosDeudaService.corte_label(hasta)
    DETALLE_HEADERS_BASE + [
      corte.empty? ? "Saldo al corte" : "Saldo al corte (#{corte})",
      "Deuda imputada",
      "Estado booking", "Estado real",
    ]
  end

  def detalle_row(r)
    ba = r["balance_actual"]
    bc = r["balance_corte"]
    [
      r["fecha_servicio"].to_s[0, 19],
      r["booking_id"].to_s,
      r["driver_id"].to_s,
      r["nombre_piloto"].to_s,
      r["company_id"].to_s,
      r["comercio"].to_s,
      r["ciudad"].to_s,
      r["moneda"].to_s,
      r["valor_servicio"].to_f,
      r["total_positivo"].to_f,
      r["total_negativo"].to_f,
      r["recaudo_neto"].to_f,
      ba.nil? ? nil : ba.to_f,
      bc.nil? ? nil : bc.to_f,
      r["deuda_imputada"].to_f,
      r["debe"].to_s,
      r["estado_real"].to_s,
    ]
  end

  def render_detalle_sheet(s, sheet_name, sheet_rows, desde, hasta)
    s.banner(sheet_name, "v3.5 · Período: #{desde} → #{hasta}  ·  Registros: #{sheet_rows.size}", 16)
    s.headers(detalle_headers(hasta))
    sheet_rows.each { |r| s.data_row(detalle_row(r), money_cols: DETALLE_MONEY_COLS) }
    s.finalize(freeze_row: 4)
    s
  end
end
