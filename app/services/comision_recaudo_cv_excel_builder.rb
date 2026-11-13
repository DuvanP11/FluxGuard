# app/services/comision_recaudo_cv_excel_builder.rb
# Informe "Comisión por Recaudo CV" — 2 hojas, réplica de la plantilla
# "Informe Comisión por Recaudo Cruz Verde - Marzo.xlsx".
#
# Hoja 1 "Informe Comisión Recaudo" — data de la query + 5 columnas de fórmulas.
# Hoja 2 "Resumen"                  — logo Pibox + título + tabla de facturación.
#
# ─────────────────────────────────────────────────────────────────────────
# ⚠️ IDIOMA Y SEPARADORES DE LAS FÓRMULAS
# ─────────────────────────────────────────────────────────────────────────
# El pedido es que en Excel se vean en español y con `;`:
#
#   =SI(O(D2<=150000;D2>1500000);0%;0,2%)
#   =SUMA('Informe Comisión Recaudo'!G:G)
#   =CONCAT("Período";" ";TEXTO('Informe Comisión Recaudo'!B2;"mmmm"))
#
# Y así se van a ver. Pero el .xlsx NO guarda las fórmulas en el idioma del
# usuario: el formato de archivo las almacena SIEMPRE en inglés y con coma, y es
# Excel el que las traduce al abrir según la configuración regional. Escribir
# `SI(...;...)` dentro del archivo produce una fórmula corrupta que Excel
# rechaza al abrir.
#
# No es una interpretación: la plantilla del usuario, hecha a mano en su propio
# Excel en español, guarda internamente `=SUM(...)`, `=TEXT(...,"mmmm")` y
# `=_xlfn.CONCAT(...)`. Acá se escribe lo mismo, y con la configuración regional
# de Colombia se lee exactamente como se pidió.
#
# CONCAT lleva el prefijo `_xlfn.` — es una función posterior a 2007 y así la
# guarda el propio Excel (verificado en la plantilla).
#
# Los literales `0%`, `0,2%` y `19%` sí sobreviven como operador de porcentaje:
# se guardan `0%`, `0.2%` y `19%` (punto decimal) y Excel los muestra con coma.
#
# ─────────────────────────────────────────────────────────────────────────
# ⚠️ LA COLUMNA FECHA VA COMO FECHA, NO COMO TEXTO
# ─────────────────────────────────────────────────────────────────────────
# La query devuelve `fecha` como texto dd/mm/yyyy. Si se escribiera así,
# `TEXTO('Informe Comisión Recaudo'!B2;"mmmm")` de la hoja Resumen devolvería
# "01/03/2026" en vez de "marzo", porque TEXTO sobre un texto lo deja igual.
# Por eso acá se reconvierte a Date y se le aplica el formato `d/mm/yyyy`: se
# sigue viendo DD/MM/AAAA y además el período se calcula solo. Es lo que hace la
# plantilla, donde B2 es un datetime real.

require "caxlsx"

class ComisionRecaudoCvExcelBuilder
  XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet".freeze

  MORADO = "7030A0".freeze
  BLANCO = "FFFFFF".freeze
  NEGRO  = "000000".freeze

  # Formatos tomados de la plantilla, celda por celda.
  #
  # ⚠️ Las comillas van escapadas como `&quot;` a propósito. caxlsx escribe el
  # `formatCode` crudo dentro de un atributo XML sin escaparlo, así que un `"`
  # literal corta el atributo y deja un styles.xml inválido — comprobado con las
  # versiones 4.4.2 (la que usa producción) y 4.5.0. Excel decodifica la entidad
  # y el formato se ve igual.
  FMT_MONEDA_MILES = '_-&quot;$&quot;\ * #,##0_-;\-&quot;$&quot;\ * #,##0_-;' \
                     '_-&quot;$&quot;\ * &quot;-&quot;_-;_-@_-'.freeze
  FMT_MONEDA_DEC   = '&quot;$&quot;#,##0.00_);[Red]\(&quot;$&quot;#,##0.00\)'.freeze
  FMT_PCT          = "0.00%".freeze
  FMT_FECHA        = "d/mm/yyyy".freeze

  HEADERS = [
    "Compañía", "Fecha", "Id Servicio", "Recaudo", "% Comisión Recaudo",
    "Valor Comisión (TOTAL)", "Antes de IVA", "IVA", "VALIDACIÓN",
  ].freeze

  MESES_ES = {
    1 => "enero", 2 => "febrero", 3 => "marzo", 4 => "abril",
    5 => "mayo", 6 => "junio", 7 => "julio", 8 => "agosto",
    9 => "septiembre", 10 => "octubre", 11 => "noviembre", 12 => "diciembre",
  }.freeze

  def self.build(desde:, hasta:, filas:, compania: "CRUZ VERDE")
    new(desde, hasta, filas, compania).call
  end

  def initialize(desde, hasta, filas, compania)
    @desde    = desde
    @hasta    = hasta
    @filas    = filas || []
    @compania = compania.to_s.strip.empty? ? "CRUZ VERDE" : compania.to_s.strip.upcase
  end

  def call
    pkg = Axlsx::Package.new
    pkg.use_shared_strings = true
    wb  = pkg.workbook
    # Sin esto caxlsx 4.x escapa las fórmulas y quedan como texto literal.
    wb.escape_formulas = false

    @styles = build_styles(wb)

    write_hoja_datos(wb)
    write_hoja_resumen(wb)

    {
      data:     pkg.to_stream.read,
      filename: nombre_archivo,
      mimetype: XLSX_MIME,
    }
  end

  private

  def nombre_archivo
    "Informe Comisión por Recaudo #{@compania.split.map(&:capitalize).join(' ')} - #{mes_texto}.xlsx"
  end

  # "Marzo" con un solo mes; "Marzo a Agosto 2026" cuando el rango abarca varios.
  # Si la query no devolvió nada, se cae a la ventana pedida.
  def mes_texto
    fechas = fechas_validas
    if fechas.empty?
      d = (Date.parse(@desde) rescue nil)
      return d ? MESES_ES[d.month].to_s.capitalize : ""
    end

    ini, fin = fechas.first, fechas.last
    if [ini.year, ini.month] == [fin.year, fin.month]
      MESES_ES[ini.month].to_s.capitalize
    elsif ini.year == fin.year
      "#{MESES_ES[ini.month].to_s.capitalize} a #{MESES_ES[fin.month].to_s.capitalize} #{ini.year}"
    else
      "#{MESES_ES[ini.month].to_s.capitalize} #{ini.year} a #{MESES_ES[fin.month].to_s.capitalize} #{fin.year}"
    end
  end

  def fechas_validas
    @fechas_validas ||= @filas.map { |r| parse_fecha(r["fecha"]) }.compact.sort
  end

  # La query entrega dd/mm/yyyy. Se acepta también ISO por si algún día cambia.
  def parse_fecha(valor)
    s = valor.to_s.strip
    return nil if s.empty?
    if (m = s.match(%r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z}))
      Date.new(m[3].to_i, m[2].to_i, m[1].to_i) rescue nil
    else
      Date.parse(s) rescue nil
    end
  end

  def build_styles(wb)
    s = wb.styles
    borde = { style: :thin, color: "000000" }
    todos = { border: { style: :thin, color: "000000" } }

    {
      # ── Hoja 1 ──
      header:     s.add_style(b: true, font_name: "Calibri", sz: 11,
                              bg_color: "D9D9D9", border: borde, alignment: { horizontal: :center, vertical: :center, wrap_text: true }),
      texto:      s.add_style(font_name: "Calibri", sz: 11),
      fecha:      s.add_style(font_name: "Calibri", sz: 11, format_code: FMT_FECHA),
      dinero:     s.add_style(font_name: "Calibri", sz: 11, format_code: FMT_MONEDA_MILES),
      pct:        s.add_style(font_name: "Calibri", sz: 11, format_code: FMT_PCT),

      # ── Hoja 2 ──
      titulo:     s.add_style(b: true, font_name: "Calibri", sz: 16, fg_color: MORADO,
                              alignment: { horizontal: :center, vertical: :center }),
      compania:   s.add_style(b: true, i: true, font_name: "Calibri", sz: 11, fg_color: BLANCO,
                              bg_color: MORADO, border: borde,
                              alignment: { horizontal: :center, vertical: :center }),
      periodo:    s.add_style(b: true, font_name: "Calibri", sz: 11, fg_color: NEGRO,
                              border: borde,
                              alignment: { horizontal: :center, vertical: :center }),
      etiqueta:   s.add_style(font_name: "Calibri", sz: 11, fg_color: NEGRO, border: borde,
                              alignment: { horizontal: :left, vertical: :center }),
      valor:      s.add_style(font_name: "Calibri", sz: 11, fg_color: NEGRO, border: borde,
                              format_code: FMT_MONEDA_DEC,
                              alignment: { horizontal: :right, vertical: :center }),
      etiqueta_t: s.add_style(b: true, i: true, font_name: "Calibri", sz: 12, fg_color: NEGRO,
                              border: borde,
                              alignment: { horizontal: :center, vertical: :center, wrap_text: true }),
      valor_t:    s.add_style(b: true, i: true, font_name: "Calibri", sz: 12, fg_color: NEGRO,
                              border: borde, format_code: FMT_MONEDA_DEC,
                              alignment: { horizontal: :right, vertical: :center }),
      mensaje:    s.add_style(font_name: "Calibri", sz: 11, fg_color: NEGRO,
                              alignment: { horizontal: :center, vertical: :center, wrap_text: true }),
      vacio:      s.add_style(font_name: "Calibri", sz: 11),
    }.tap { |h| h[:_todos] = todos }
  end

  # ──────────────────────────────────────────────────────────────────────
  # Hoja 1: "Informe Comisión Recaudo"
  # ──────────────────────────────────────────────────────────────────────

  def write_hoja_datos(wb)
    wb.add_worksheet(name: "Informe Comisión Recaudo") do |ws|
      ws.add_row(HEADERS, style: Array.new(HEADERS.size, @styles[:header]))

      filas_ordenadas.each_with_index do |fila, i|
        r = i + 2  # fila 1 = encabezados

        ws.add_row(
          [
            fila["compania"].to_s,
            parse_fecha(fila["fecha"]),
            fila["id_servicio"].to_s,
            fila["recaudo"].to_f,
            # Las 5 fórmulas van EXACTAMENTE con la lógica pedida. Se guardan en
            # inglés con coma porque así lo exige el formato .xlsx; Excel en
            # español las muestra como SI/O y con `;`.
            "=IF(OR(D#{r}<=150000,D#{r}>1500000),0%,0.2%)",
            "=D#{r}*E#{r}",
            "=F#{r}/1.19",
            "=G#{r}*19%",
            "=F#{r}-G#{r}-H#{r}",
          ],
          style: [
            @styles[:texto], @styles[:fecha], @styles[:texto], @styles[:dinero],
            @styles[:pct], @styles[:dinero], @styles[:dinero], @styles[:dinero],
            @styles[:dinero],
          ],
        )
      end

      # Anchos de la plantilla.
      ws.column_widths(28.83, 11.33, 26.5, 14.33, 26.5, 26.83, 15.33, 11.5, 14.5)

      # Filtro y panel congelado: la hoja puede traer miles de filas.
      begin
        ws.auto_filter = "A1:I#{filas_ordenadas.size + 1}" if filas_ordenadas.any?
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
  # Orden y agrupación por mes
  # ──────────────────────────────────────────────────────────────────────
  #
  # El detalle se ordena por fecha para que cada mes quede en un bloque de filas
  # CONTIGUO. Eso es lo que permite que el resumen de cada mes sume con un rango
  # (`=SUMA(...!G5:G120)`) en vez de tener que recurrir a SUMAR.SI.CONJUNTO, y
  # mantiene la fórmula tan parecida como se pueda a la de la plantilla.

  def filas_ordenadas
    @filas_ordenadas ||= @filas.sort_by do |r|
      [parse_fecha(r["fecha"]) || Date.new(1900, 1, 1), r["id_servicio"].to_s]
    end
  end

  # [{ clave: [año, mes], fecha: Date, ini: fila_excel, fin: fila_excel }, …]
  # La fila 1 son los encabezados, así que el índice i vive en la fila i + 2.
  def grupos_mes
    @grupos_mes ||= begin
      grupos = []
      filas_ordenadas.each_with_index do |fila, i|
        d     = parse_fecha(fila["fecha"])
        clave = d ? [d.year, d.month] : [0, 0]
        if grupos.empty? || grupos.last[:clave] != clave
          grupos << { clave: clave, fecha: d, ini: i + 2, fin: i + 2 }
        else
          grupos.last[:fin] = i + 2
        end
      end
      grupos
    end
  end

  # ──────────────────────────────────────────────────────────────────────
  # Hoja 2: "Resumen" (informe de facturación)
  # ──────────────────────────────────────────────────────────────────────
  #
  # Un cuadro por cada mes del rango, apilados. Con un solo mes la hoja queda
  # idéntica a la plantilla, incluidas las fórmulas de columna completa
  # (`=SUMA(...!G:G)`); con varios, cada cuadro suma SÓLO el rango de filas de su
  # mes y al final se agrega un cuadro con el total del período.

  def write_hoja_resumen(wb)
    grupos   = grupos_mes
    un_mes   = grupos.size <= 1
    merges   = []

    wb.add_worksheet(name: "Resumen") do |ws|
      v = @styles[:vacio]
      fila_actual = 0
      add = lambda do |valores, estilos|
        ws.add_row(valores, style: estilos)
        fila_actual += 1
      end

      # Fila 1: vacía (área del logo A1:B3)
      add.call(Array.new(7), Array.new(7, v))

      # Fila 2: título en C2:G2
      add.call([nil, nil, "Informe facturación (Costo de Comisión por Recaudo)", nil, nil, nil, nil],
               [v, v] + Array.new(5, @styles[:titulo]))
      ws.rows.last.height = 21

      # Filas 3 y 4: vacías
      2.times { add.call(Array.new(7), Array.new(7, v)) }

      # ── Un cuadro por mes ──
      celdas_total = []
      grupos.each_with_index do |g, idx|
        add.call(Array.new(3), Array.new(3, v)) if idx > 0  # separador

        r_comp = fila_actual + 1
        add.call([nil, @compania, nil], [v, @styles[:compania], @styles[:compania]])
        merges << "B#{r_comp}:C#{r_comp}"

        # El mes se lee de la primera fila del bloque, así que se calcula solo.
        r_per = fila_actual + 1
        add.call([nil,
                  %{=_xlfn.CONCAT("Período"," ",TEXT('Informe Comisión Recaudo'!B#{g[:ini]},"mmmm"))},
                  nil],
                 [v, @styles[:periodo], @styles[:periodo]])
        merges << "B#{r_per}:C#{r_per}"

        rango_g = un_mes ? "G:G" : "G#{g[:ini]}:G#{g[:fin]}"
        rango_h = un_mes ? "H:H" : "H#{g[:ini]}:H#{g[:fin]}"

        r_sin_iva = fila_actual + 1
        add.call([nil, "Comisión recaudo sin IVA:", "=SUM('Informe Comisión Recaudo'!#{rango_g})"],
                 [v, @styles[:etiqueta], @styles[:valor]])

        r_iva = fila_actual + 1
        add.call([nil, "IVA:", "=SUM('Informe Comisión Recaudo'!#{rango_h})"],
                 [v, @styles[:etiqueta], @styles[:valor]])

        add.call([nil, "Valor total + IVA de la factura:", "=SUM(C#{r_sin_iva}:C#{r_iva})"],
                 [v, @styles[:etiqueta_t], @styles[:valor_t]])
        ws.rows.last.height = 17

        celdas_total << { sin_iva: r_sin_iva, iva: r_iva }
      end

      # ── Total del período (sólo si hay más de un mes) ──
      unless un_mes
        add.call(Array.new(3), Array.new(3, v))

        r_tot_hdr = fila_actual + 1
        add.call([nil, "TOTAL DEL PERÍODO", nil], [v, @styles[:compania], @styles[:compania]])
        merges << "B#{r_tot_hdr}:C#{r_tot_hdr}"

        # Columna completa = todos los meses juntos, que es exactamente el total.
        r_t_sin = fila_actual + 1
        add.call([nil, "Comisión recaudo sin IVA:", "=SUM('Informe Comisión Recaudo'!G:G)"],
                 [v, @styles[:etiqueta], @styles[:valor]])

        r_t_iva = fila_actual + 1
        add.call([nil, "IVA:", "=SUM('Informe Comisión Recaudo'!H:H)"],
                 [v, @styles[:etiqueta], @styles[:valor]])

        add.call([nil, "Valor total + IVA de la factura:", "=SUM(C#{r_t_sin}:C#{r_t_iva})"],
                 [v, @styles[:etiqueta_t], @styles[:valor_t]])
        ws.rows.last.height = 17
      end

      # ── Mensaje final, 6 filas combinadas ──
      add.call(Array.new(3), Array.new(3, v))
      r_msg = fila_actual + 1
      add.call([nil,
                "El plazo para dar el OK o para pedir ajustes es de 3 días y de esta " \
                "manera evitar demoras en el proceso de facturación",
                nil],
               [v, @styles[:mensaje], @styles[:mensaje]])
      ws.rows.last.height = 15
      5.times { add.call(Array.new(3), [v, @styles[:mensaje], @styles[:mensaje]]) }
      merges << "B#{r_msg}:C#{r_msg + 5}"

      ws.merge_cells "A1:B3"
      ws.merge_cells "C2:G2"
      merges.each { |m| ws.merge_cells m }

      ws.column_widths(3.5, 27.33, 12.5, 11.66, nil, 18.5, nil)

      insertar_logo(ws)
    end
  end

  def insertar_logo(ws)
    path = logo_path
    return unless path

    ws.add_image(image_src: path, noSelect: true, noMove: false) do |img|
      # La plantilla deja el logo dentro de A1:B3. El PNG es apaisado (~1.9:1),
      # así que se fija el ancho y la altura se deriva para no deformarlo.
      img.width  = 150
      img.height = 79
      img.start_at(0, 0)
    end
  rescue => e
    Rails.logger.warn("[ComisionRecaudoCvExcelBuilder] No se pudo insertar el logo: #{e.message}")
  end

  def logo_path
    [
      Rails.root.join("public", "images", "pibox_logo.png"),
      Rails.root.join("app", "assets", "images", "pibox_logo.png"),
    ].find { |p| File.exist?(p) }&.to_s
  rescue
    nil
  end
end
