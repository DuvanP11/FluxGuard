# app/services/rent_corporativo_excel_builder.rb
# Facturación Rent Corporativo — Excel de 4 hojas, réplica de la plantilla
# "Facturación Rent Corporativo Julio.xlsx" que generaba el script Python:
#
#   1. "Data <Mes>"             → 30 columnas, una fila por servicio
#   2. "Cupo"                   → _id · name · max_wallet_negative_dollars
#   3. "Data Pilotos Rent B2B"  → pivote Driver → Booking (GMV, ganancia corp., ingreso piloto)
#   4. "Resumen"                → un cuadro por Payment Type (Company Wallet, Credit Card…)
#                                 con Nombre Compañía · Company ID · Suma de GMV · Cupo
#
# La plantilla resolvía el Cupo con `XLOOKUP` contra la hoja Cupo. Acá el valor
# va escrito, que abre igual en cualquier Excel (XLOOKUP pide 365) y deja la
# hoja Cupo como respaldo para cruzar a mano si hace falta.
#
# ⚠️ Los formatos de moneda llevan `&quot;` a propósito: caxlsx escribe el
# formatCode crudo en un atributo XML y una comilla literal rompe styles.xml.

require "caxlsx"

class RentCorporativoExcelBuilder
  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze

  MORADO = "7030A0".freeze
  BLANCO = "FFFFFF".freeze
  GRIS   = "D9D9D9".freeze

  FMT_MONEDA     = '&quot;$&quot;\ #,##0;[Red]\-&quot;$&quot;\ #,##0'.freeze
  FMT_MONEDA_DEC = '&quot;$&quot;\ #,##0.00;[Red]\-&quot;$&quot;\ #,##0.00'.freeze
  FMT_FECHA_HORA = "d/mm/yyyy h:mm".freeze
  FMT_FECHA      = "d/mm/yyyy".freeze
  FMT_NUM        = "#,##0.0".freeze

  HEADERS_PILOTOS = [
    "Driver ID", "Nombre Driver", "COD Identification", "Booking_ID",
    "Suma de GMV", "Suma de Ganancia corporativa", "Suma de Ingreso del Piloto",
  ].freeze

  def self.build(informe)
    new(informe).call
  end

  def initialize(informe)
    @inf = informe
  end

  def call
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb  = pkg.workbook
    wb.escape_formulas = false

    @s = build_styles(wb)

    write_resumen(wb)
    write_data(wb)
    write_pilotos(wb)
    write_cupo(wb)

    { data: pkg.to_stream.read, filename: nombre_archivo, mimetype: XLSX_MIME }
  end

  private

  # "Facturación Rent Corporativo Julio 2026.xlsx" con un mes completo;
  # con otro rango va el rango.
  def nombre_archivo
    "Facturación Rent Corporativo #{@inf[:periodo].to_s.strip.empty? ? "#{@inf[:desde]} a #{@inf[:hasta]}" : @inf[:periodo]}.xlsx"
  end

  # Nombre de hoja: máx. 31 caracteres y sin / \ ? * [ ] :
  def nombre_hoja_data
    base = @inf[:periodo].to_s.strip
    base = "#{@inf[:desde]} a #{@inf[:hasta]}" if base.empty?
    ("Data " + base.gsub(%r{[/\\?*\[\]:]}, "-"))[0, 31]
  end

  def build_styles(wb)
    st    = wb.styles
    borde = { style: :thin, color: "000000" }
    cal   = { font_name: "Calibri", sz: 11 }
    {
      hdr_gris:   st.add_style(**cal, b: true, bg_color: GRIS, border: borde,
                               alignment: { horizontal: :center, vertical: :center, wrap_text: true }),
      hdr_morado: st.add_style(**cal, b: true, fg_color: BLANCO, bg_color: MORADO, border: borde,
                               alignment: { horizontal: :center, vertical: :center }),
      total:      st.add_style(**cal, b: true, fg_color: BLANCO, bg_color: MORADO, border: borde,
                               alignment: { horizontal: :center, vertical: :center }),
      total_din:  st.add_style(**cal, b: true, fg_color: BLANCO, bg_color: MORADO, border: borde,
                               format_code: FMT_MONEDA_DEC,
                               alignment: { horizontal: :center, vertical: :center }),
      texto:      st.add_style(**cal),
      centro:     st.add_style(**cal, border: borde, alignment: { horizontal: :center, vertical: :center }),
      dinero_c:   st.add_style(**cal, border: borde, format_code: FMT_MONEDA,
                               alignment: { horizontal: :center, vertical: :center }),
      dinero_dc:  st.add_style(**cal, border: borde, format_code: FMT_MONEDA_DEC,
                               alignment: { horizontal: :center, vertical: :center }),
      fecha_hora: st.add_style(**cal, format_code: FMT_FECHA_HORA),
      fecha:      st.add_style(**cal, format_code: FMT_FECHA),
      dinero:     st.add_style(**cal, format_code: FMT_MONEDA),
      num:        st.add_style(**cal, format_code: FMT_NUM),
      entero:     st.add_style(**cal, format_code: "0"),
      etiqueta:   st.add_style(**cal, b: true),
      vacio:      st.add_style(**cal),
    }
  end

  # ──────────────────────────────────────────────────────────────────────
  # Hoja "Resumen" — mismas posiciones que la plantilla (bloques desde E4)
  # ──────────────────────────────────────────────────────────────────────

  def write_resumen(wb)
    wb.add_worksheet(name: "Resumen") do |ws|
      v    = @s[:vacio]
      fila = 0
      add  = lambda do |valores, estilos|
        ws.add_row(valores, style: estilos)
        fila += 1
      end
      pad = ->(arr) { Array.new(4) + arr }             # columnas A-D vacías
      pad_s = ->(arr) { Array.new(4, v) + arr }

      3.times { add.call(Array.new(8), Array.new(8, v)) }

      bloques = @inf[:resumen] || []
      if bloques.empty?
        add.call(pad.call(["Sin servicios Company Wallet / Credit Card en el período."]),
                 pad_s.call([@s[:etiqueta]]))
      end

      bloques.each_with_index do |b, idx|
        2.times { add.call(Array.new(8), Array.new(8, v)) } if idx > 0

        # Fila "Payment Type | <tipo>"
        add.call(pad.call(["Payment Type", b[:payment_type]]),
                 pad_s.call([@s[:hdr_morado], @s[:hdr_morado]]))
        add.call(Array.new(8), Array.new(8, v))

        # Encabezado de la tabla
        add.call(pad.call(["Nombre Compañia", "Company ID", "Suma de GMV", "Cupo"]),
                 pad_s.call(Array.new(4, @s[:hdr_morado])))

        b[:companias].each do |c|
          add.call(pad.call([c[:nombre], c[:company_id], c[:gmv].to_f, c[:cupo]&.to_f]),
                   pad_s.call([@s[:centro], @s[:centro], @s[:dinero_c], @s[:dinero_c]]))
        end

        add.call(pad.call(["Total general", nil, b[:total_gmv].to_f, b[:total_cupo].to_f]),
                 pad_s.call([@s[:total], @s[:total], @s[:total_din], @s[:total_din]]))
      end

      # Nota sobre Cash, fuera de los cuadros: es lo que NO se factura.
      cash = @inf[:cash] || {}
      if cash[:servicios].to_i > 0
        2.times { add.call(Array.new(8), Array.new(8, v)) }
        add.call(pad.call(["Servicios Cash (pago al piloto, no facturables): " \
                           "#{cash[:servicios]} servicios · #{cash[:companias]} compañías"]),
                 pad_s.call([@s[:texto]]))
        add.call(pad.call([nil, nil, cash[:gmv].to_f]), pad_s.call([v, v, @s[:dinero]]))
      end

      ws.column_widths(1.5, 11.5, 17, 17, 37.33, 25.33, 15.5, 21.5)
    end
  end

  # ──────────────────────────────────────────────────────────────────────
  # Hoja "Data <Mes>" — las 30 columnas
  # ──────────────────────────────────────────────────────────────────────

  def write_data(wb)
    filas = @inf[:filas] || []
    wb.add_worksheet(name: nombre_hoja_data) do |ws|
      ws.add_row(RentCorporativoService::HEADERS, style: Array.new(30, @s[:hdr_gris]))

      estilos = [
        @s[:texto], @s[:texto], @s[:fecha_hora], @s[:fecha], @s[:texto],
        @s[:texto], @s[:texto], @s[:texto], @s[:texto],
        @s[:num], @s[:num], @s[:num],
        @s[:entero], @s[:dinero], @s[:dinero], @s[:dinero],
        @s[:texto], @s[:dinero], @s[:dinero], @s[:dinero],
        @s[:texto], @s[:texto], @s[:texto], @s[:texto], @s[:texto],
        @s[:dinero], @s[:dinero],
        @s[:texto], @s[:texto], @s[:texto],
      ]

      filas.each do |r|
        ws.add_row(
          [
            r[:booking_id], r[:company_id],
            parse_datetime(r[:date_time]), parse_date(r[:scheduled_time]),
            r[:ciudad], r[:nombre_compania], r[:usuario_tienda],
            r[:direccion_salida], r[:direccion_entrega],
            r[:distancia_recorrida], r[:estimated_traveled_distance], r[:traveled_distance],
            r[:traveled_time], r[:final_service_cost], r[:valor_final_con_ajuste], r[:gmv],
            r[:company], r[:ganancia_piloto], r[:ganancia_corporativo], r[:ganancia_total],
            r[:kam], r[:driver_id], r[:nombre_driver], r[:document_type], r[:cod_identification],
            r[:val_amount_booking_driver_payment], r[:val_amount_commission_company_payment],
            r[:vt_name_es], r[:payment_type], r[:business_type],
          ],
          style: estilos,
        )
      end

      ws.column_widths(26.5, 26.5, 15.7, 12.5, 12, 30, 24, 34.7, 34.7,
                       14, 14, 14, 11, 14, 14, 14, 30, 14, 14, 14,
                       14, 26.5, 30, 10, 16, 16, 16, 12, 16, 12)
      begin
        ws.auto_filter = "A1:AD#{filas.size + 1}" if filas.any?
      rescue
        nil
      end
      ws.sheet_view.pane do |p|
        p.state = :frozen
        p.y_split = 1
        p.top_left_cell = "A2"
      end
    end
  end

  # ──────────────────────────────────────────────────────────────────────
  # Hoja "Data Pilotos Rent B2B" — pivote por piloto
  # ──────────────────────────────────────────────────────────────────────

  def write_pilotos(wb)
    pilotos = @inf[:pilotos] || []
    wb.add_worksheet(name: "Data Pilotos Rent B2B") do |ws|
      v = @s[:vacio]
      ws.add_row(Array.new(8), style: Array.new(8, v))
      ws.add_row([nil, "Payment Type", "(Todas)"],     style: [v, @s[:etiqueta], @s[:texto]])
      ws.add_row([nil, "Nombre Compañia", "(Todas)"],  style: [v, @s[:etiqueta], @s[:texto]])
      ws.add_row(Array.new(8), style: Array.new(8, v))
      ws.add_row([nil] + HEADERS_PILOTOS, style: [v] + Array.new(7, @s[:hdr_morado]))

      pilotos.each do |p|
        ws.add_row(
          [nil, p[:driver_id], p[:nombre_driver], p[:cod_identification], p[:booking_id],
           p[:gmv].to_f, p[:ganancia_corporativa].to_f, p[:ingreso_piloto].to_f],
          style: [v, @s[:centro], @s[:centro], @s[:centro], @s[:centro],
                  @s[:dinero_dc], @s[:dinero_dc], @s[:dinero_dc]],
        )
      end

      ws.add_row(
        [nil, "Total general", nil, nil, nil,
         pilotos.sum { |p| p[:gmv].to_f }, pilotos.sum { |p| p[:ganancia_corporativa].to_f },
         pilotos.sum { |p| p[:ingreso_piloto].to_f }],
        style: [v, @s[:total], @s[:total], @s[:total], @s[:total],
                @s[:total_din], @s[:total_din], @s[:total_din]],
      )

      ws.column_widths(2, 27, 34, 18, 27, 16, 26, 24)
    end
  end

  # ──────────────────────────────────────────────────────────────────────
  # Hoja "Cupo" — = query2.sql para las compañías del informe
  # ──────────────────────────────────────────────────────────────────────

  def write_cupo(wb)
    wb.add_worksheet(name: "Cupo") do |ws|
      ws.add_row(["_id", "name", "max_wallet_negative_dollars"], style: Array.new(3, @s[:hdr_gris]))
      (@inf[:cupo] || []).each do |c|
        ws.add_row([c["_id"].to_s, c["name"].to_s, c["max_wallet_negative_dollars"].to_f],
                   style: [@s[:texto], @s[:texto], @s[:dinero]])
      end
      ws.column_widths(27, 40, 26)
    end
  end

  def parse_datetime(s)
    DateTime.strptime(s.to_s, "%Y-%m-%d %H:%M:%S")
  rescue ArgumentError
    s.to_s
  end

  def parse_date(s)
    Date.strptime(s.to_s, "%Y-%m-%d")
  rescue ArgumentError
    s.to_s
  end
end
