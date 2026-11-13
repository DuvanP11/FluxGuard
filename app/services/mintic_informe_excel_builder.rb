# app/services/mintic_informe_excel_builder.rb
# Informe trimestral MINTIC en .xlsx, con el mismo formato que se entregaba a
# mano (Informe_MINTIC_2T_2026.xlsx):
#
#   1. Resumen                      — bloque del período (por factura y por
#                                     cliente) y bloque "Historico desde 2024"
#                                     con lo mismo sobre todo el histórico.
#   2. Informe General (facturado)  — filas del período CON factura (20 col.,
#                                     incluye CLIENTE de la factura).
#   3. Historico                    — todo lo facturado hasta el período (19 col.).
#   4. Reconciliacion               — Σ valor cobrado vs Total a pagar de cada
#                                     factura del período.
#
# "Clientes" en el Resumen es la EMPRESA de Pibox (así venía el pivote del 2T).
# Devuelve { data:, filename:, mimetype: } para ApplicationController#send_xlsx.

require "caxlsx"

class MinticInformeExcelBuilder
  MORADO    = "7030A0".freeze
  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze
  # Formato contable del Excel original. Las comillas van ya escapadas porque
  # caxlsx escribe formatCode sin escapar y un `"` crudo deja el styles.xml
  # inválido (Excel abre el archivo como dañado).
  CONTABLE  = '_-"$"\ * #,##0_-;\-"$"\ * #,##0_-;_-"$"\ * "-"??_-;_-@_-'.gsub('"', "&quot;").freeze

  COLS_INFORME = [
    ["ID SERVICIO", 26.7, "id_servicio"], ["ID PAQUETE", 26.7, "id_paquete"], ["Factura", 12, "factura"],
    ["NIT", 11.7, "nit"], ["CLIENTE", 33.3, "cliente"], ["TIPO SERVICIO", 18.3, "tipo_servicio"],
    ["codigo divipola origen", 25.3, "divipola_origen"], ["codigo divipola destino", 26.4, "divipola_destino"],
    ["CIUDAD ORIGEN", 20, "ciudad_origen"], ["CIUDAD DESTINO", 20.9, "ciudad_destino"],
    ["CODIGO POSTAL ORIGEN", 27.7, "cp_origen"], ["CODIGO POSTAL DESTINO", 28.4, "cp_destino"],
    ["FECHA RECEPCIÓN", 21.9, "fecha_recepcion"], ["FECHA ENTREGA", 20, "fecha_entrega"],
    ["PESO_KG", 13.7, "peso_kg"], ["EMPRESA", 25.6, "empresa"], ["ESTADO PAQUETE", 21.4, "estado_paquete"],
    ["VALOR COBRADO", 21, "valor_cobrado"], ["CIUDAD REAL", 17.3, "ciudad_real"],
    ["FECHA FACTURACION", 24.7, "fecha_facturacion"],
  ].freeze

  # Encabezados tal cual la hoja heredada (con sus espacios de más) y el color
  # de cada uno: rojo = llaves, azul = divipola, naranja = resto.
  COLS_HISTORICO = [
    ["ID SERVICIO", 27, "id_servicio", "FF0000"], ["ID PAQUETE", 27.7, "id_paquete", "FFC000"],
    ["Factura", 12.1, "factura", "FFC000"], ["NIT", 12, "nit", "FFC000"],
    ["TIPO SERVICIO", 18.9, "tipo_servicio", "FFC000"],
    [" codigo divipola origen", 26, "divipola_origen", "00B0F0"], [" codigo divipola destino", 27.1, "divipola_destino", "00B0F0"],
    ["CIUDAD ORIGEN", 20.7, "ciudad_origen", "FFC000"], ["CIUDAD DESTINO", 21.6, "ciudad_destino", "FFC000"],
    ["CODIGO POSTAL ORIGEN", 28.6, "cp_origen", "FFC000"], ["CODIGO POSTAL DESTINO", 29.4, "cp_destino", "FFC000"],
    ["FECHA RECEPCIÓN", 23.3, "fecha_recepcion", "FFC000"], ["FECHA ENTREGA", 20.9, "fecha_entrega", "FFC000"],
    ["PESO_KG", 13.9, "peso_kg", "FFC000"], ["EMPRESA", 45, "empresa", "FF0000"],
    ["ESTADO PAQUETE", 21.7, "estado_paquete", "FFC000"], ["VALOR COBRADO", 21.4, "valor_cobrado", "FFC000"],
    ["CIUDAD REAL ", 18.3, "ciudad_real", "FFC000"], ["FECHA FACTURACION", 25.4, "fecha_facturacion", "FFC000"],
  ].freeze

  # titulo:    "3er trimestre 2026"
  # facturas:  facturas del período (claves del JSON del extractor)
  # historico: filas de MinticStore.historico (incluye las del período)
  def initialize(titulo:, filename:, facturas:, historico:)
    @titulo    = titulo
    @filename  = filename
    @facturas  = facturas.sort_by { |f| orden_factura(f["Numero_Factura"]) }
    nums       = @facturas.map { |f| f["Numero_Factura"].to_s }.to_set
    @historico = historico
    @actuales  = historico.select { |r| nums.include?(r["factura"].to_s) }
  end

  attr_reader :actuales

  def build
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb  = pkg.workbook
    st  = estilos(wb)
    hoja_resumen(wb, st)
    hoja_informe(wb, st)
    hoja_historico(wb, st)
    hoja_reconciliacion(wb, st)
    { data: pkg.to_stream.read, filename: @filename, mimetype: XLSX_MIME }
  end

  private

  def estilos(wb)
    s = wb.styles
    {
      titulo:    s.add_style(b: true, sz: 14, alignment: { horizontal: :center }),
      pivot_hdr: s.add_style(bg_color: MORADO, fg_color: "FFFFFF", b: true),
      pivot_hdr_money: s.add_style(bg_color: MORADO, fg_color: "FFFFFF", b: true, format_code: CONTABLE),
      money:     s.add_style(format_code: CONTABLE),
      hdr:       s.add_style(bg_color: MORADO, fg_color: "FFFFFF", b: true),
      texto:     s.add_style(format_code: "@"),
      hist_hdr:  COLS_HISTORICO.map { |c| s.add_style(bg_color: c[3], border: { style: :thin, color: "000000" }) },
      hist:      s.add_style(border: { style: :thin, color: "000000" }),
      hist_fecha: s.add_style(num_fmt: 14, border: { style: :thin, color: "000000" }),
      hist_money: s.add_style(format_code: CONTABLE, border: { style: :thin, color: "000000" }),
    }
  end

  # ── 1. Resumen ────────────────────────────────────────────────────────────
  def hoja_resumen(wb, st)
    wb.add_worksheet(name: "Resumen") do |ws|
      izq_fac = pivote(@actuales, "factura")
      izq_cli = pivote(@actuales, "empresa")
      der_fac = pivote(@historico, "factura")
      der_cli = pivote(@historico, "empresa")
      alto = [izq_fac.size, izq_cli.size, der_fac.size, der_cli.size].max

      ws.add_row([])
      fila2 = Array.new(19, nil); fila2[2] = @titulo; fila2[12] = "Historico desde 2024"
      ws.add_row(fila2, style: Array.new(19) { |i| [2, 12].include?(i) ? st[:titulo] : nil })
      ws.add_row([])
      hdr = [nil, nil, "Factura", "VALOR FACTURA", "CANTIDAD PAQUETES", nil, "Clientes", "VALOR FACTURA", "CANTIDAD PAQUETES",
             nil, nil, nil, "Factura", "VALOR FACTURA", "CANTIDAD PAQUETES", nil, "Clientes", "VALOR FACTURA", "CANTIDAD PAQUETES"]
      ws.add_row(hdr, style: hdr.map { |v| v ? st[:pivot_hdr] : nil })

      alto.times do |i|
        vals = Array.new(19, nil); estilos = Array.new(19, nil)
        [[izq_fac, 2], [izq_cli, 6], [der_fac, 12], [der_cli, 16]].each do |bloque, col|
          fila = bloque[i]
          next unless fila
          vals[col, 3] = fila
          total = fila[0] == "Total general"
          estilos[col]     = total ? st[:pivot_hdr] : nil
          estilos[col + 1] = total ? st[:pivot_hdr_money] : st[:money]
          estilos[col + 2] = total ? st[:pivot_hdr] : nil
        end
        ws.add_row(vals, style: estilos, types: vals.map { |v| v.is_a?(String) ? :string : nil })
      end
      ws.merge_cells("C2:I2")
      ws.merge_cells("M2:S2")
      ws.column_widths(1, 4, 12.6, 15.7, 20.1, 5.1, 25.6, 17.3, 20.1, 4.1, 1, 3.9, 12.6, 17.3, 20.1, 6.7, 46.1, 17.3, 20.1)
    end
  end

  # [[etiqueta, Σ valor, paquetes], …, ["Total general", Σ, n]]
  #
  # Como la tabla dinámica de Excel, agrupa SIN distinguir mayúsculas:
  # "DE PELOS HORAS" y "De Pelos Horas" son un solo cliente. Se muestra la
  # escritura más frecuente del grupo.
  def pivote(filas, campo)
    g = Hash.new { |h, k| h[k] = { valor: 0.0, n: 0, nombres: Hash.new(0) } }
    filas.each do |r|
      nombre = r[campo].to_s
      a = g[nombre.downcase]
      a[:valor] += r["valor_cobrado"].to_f
      a[:n] += 1
      a[:nombres][nombre] += 1
    end
    out = g.values.map { |a| [a[:nombres].max_by { |nom, c| [c, nom] }[0], a[:valor].round(2), a[:n]] }
    out.sort_by! { |f| campo == "factura" ? orden_factura(f[0]) : [clave_excel(f[0]), f[0]] }
    out << ["Total general", g.values.sum { |a| a[:valor] }.round(2), g.values.sum { |a| a[:n] }]
  end

  # ── 2. Informe General (facturado) ───────────────────────────────────────
  def hoja_informe(wb, st)
    wb.add_worksheet(name: "Informe General (facturado)") do |ws|
      ws.add_row(COLS_INFORME.map(&:first), style: st[:hdr])
      tipos = COLS_INFORME.map { |c| c[2] == "valor_cobrado" ? :float : :string }
      @actuales.each do |r|
        ws.add_row(COLS_INFORME.map { |c| valor_informe(r, c[2]) }, types: tipos)
      end
      ws.auto_filter = "A1:T#{[@actuales.size + 1, 2].max}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
      ws.column_widths(*COLS_INFORME.map { |c| c[1] })
    end
  end

  # Igual que salía del portal en el 2T: fechas de servicio ISO, la de
  # facturación DD/MM/AAAA, todo texto salvo el valor.
  def valor_informe(r, campo)
    v = r[campo]
    case campo
    when "valor_cobrado"     then v.to_f
    when "fecha_facturacion" then (d = fecha(v)) ? d.strftime("%d/%m/%Y") : ""
    else v.to_s
    end
  end

  # ── 3. Historico ──────────────────────────────────────────────────────────
  def hoja_historico(wb, st)
    wb.add_worksheet(name: "Historico") do |ws|
      ws.add_row(COLS_HISTORICO.map(&:first), style: st[:hist_hdr])
      estilos = COLS_HISTORICO.map do |c|
        if c[2] == "valor_cobrado" then st[:hist_money]
        elsif c[2].start_with?("fecha_") then st[:hist_fecha]
        else st[:hist]
        end
      end
      @historico.each do |r|
        vals = COLS_HISTORICO.map { |c| valor_historico(r, c[2]) }
        ws.add_row(vals, style: estilos, types: vals.map { |v| v.is_a?(String) ? :string : nil })
      end
      ws.auto_filter = "A1:S#{[@historico.size + 1, 2].max}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
      ws.column_widths(*COLS_HISTORICO.map { |c| c[1] })
    end
  end

  # La hoja heredada guarda NIT, códigos postales y peso como número y las
  # fechas como fecha de Excel; se respeta para que filtre y ordene igual.
  def valor_historico(r, campo)
    v = r[campo]
    case campo
    when "valor_cobrado" then v.to_f
    when /\Afecha_/      then fecha(v)
    when "nit", "cp_origen", "cp_destino", "peso_kg"
      s = v.to_s
      s.match?(/\A-?\d{1,15}\z/) ? s.to_i : s
    else v.to_s
    end
  end

  # ── 4. Reconciliacion ────────────────────────────────────────────────────
  def hoja_reconciliacion(wb, st)
    por_fac = @actuales.group_by { |r| r["factura"].to_s }
    wb.add_worksheet(name: "Reconciliacion") do |ws|
      hdr = ["Factura", "Cliente", "Periodo", "Paquetes", "Valor Cobrado (calc)", "Total Pagar (factura)", "Diff", "Cuadra", "Cruzó"]
      ws.add_row(hdr, style: st[:hdr])
      @facturas.each do |f|
        filas = por_fac[f["Numero_Factura"].to_s] || []
        calc  = filas.sum { |r| r["valor_cobrado"].to_f }.round(2)
        total = f["Total_Pagar"].to_f
        diff  = (calc - total).round(2)
        ws.add_row([f["Numero_Factura"].to_s, f["Cliente"].to_s,
                    "#{f['Fecha_Inicio_Periodo']}→#{f['Fecha_Fin_Periodo']}",
                    filas.size, calc, total, diff,
                    filas.any? && diff.abs < 0.5 ? "SÍ" : "NO", filas.any? ? "SÍ" : "NO"],
                   style: [nil, nil, nil, nil, st[:money], st[:money], st[:money], nil, nil],
                   types: [:string, :string, :string, :integer, :float, :float, :float, :string, :string])
      end
      ws.auto_filter = "A1:I#{[@facturas.size + 1, 2].max}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
      ws.column_widths(12, 33.3, 22.7, 13.9, 24.9, 24.9, 10.3, 11.7, 10.6)
    end
  end

  # ── utilidades ───────────────────────────────────────────────────────────

  # Orden de texto como el de Excel: sin mayúsculas ni tildes, los símbolos
  # (⚡) antes que las letras y los emojis de 4 bytes (📦 🛻) al final. Así el
  # listado de clientes sale en el mismo orden que la tabla dinámica del 2T.
  def clave_excel(s)
    s.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "").downcase.each_char.map do |c|
      if c.ord > 0xFFFF then "\u{10FFFF}"
      elsif c.match?(/[\p{L}\p{N}\p{Space}]/) || c.ascii_only? then c
      else "!"
      end
    end.join
  end

  # EXP99 antes que EXP100: por longitud y después alfabético.
  def orden_factura(num)
    s = num.to_s
    [s.length, s]
  end

  def fecha(v)
    case v
    when Date then v
    when %r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z} then Date.new($3.to_i, $2.to_i, $1.to_i)
    when /\A\d{4}-\d{2}-\d{2}/ then Date.parse(v.to_s[0, 10])
    end
  rescue ArgumentError
    nil
  end
end
