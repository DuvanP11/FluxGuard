# app/services/extractos_picash_pdf_builder.rb
# v3.3.166 — PDF del Extracto Picash, generado en el servidor SIN gemas.
#
# Por qué a mano: el portal no tiene prawn/wicked_pdf ni Chrome en el contenedor,
# y el "Imprimir / PDF" del navegador depende del diálogo de impresión (y salía
# en blanco por una media query). Un PDF 1.4 con fuentes estándar (Helvetica /
# Courier, WinAnsi) y un JPEG embebido alcanza para un extracto: texto, líneas,
# rectángulos y paginación. El mismo archivo se usa para la descarga y para el
# adjunto del email.
#
# Unidades: puntos PostScript (A4 = 595.28 × 841.89). El origen está abajo a la
# izquierda; `y` se maneja como "cursor desde arriba" y se convierte al escribir.
class ExtractosPicashPdfBuilder
  PAGE_W = 595.28
  PAGE_H = 841.89
  MARGEN = 40.0
  ANCHO  = PAGE_W - 2 * MARGEN

  MORADO    = [0.592, 0.149, 0.843].freeze   # #9726d7
  MORADO_DK = [0.357, 0.102, 0.510].freeze   # #5b1a82
  TINTA     = [0.118, 0.102, 0.169].freeze   # #1e1a2b
  TINTA_2   = [0.373, 0.345, 0.463].freeze   # #5f5876
  LINEA     = [0.812, 0.784, 0.863].freeze   # #cfc8dc
  GRIS      = [0.953, 0.941, 0.973].freeze   # #f3f0f8
  VERDE     = [0.118, 0.478, 0.275].freeze   # #1e7a46
  ROJO      = [0.706, 0.137, 0.094].freeze   # #b42318
  BLANCO    = [1, 1, 1].freeze

  # Anchos AFM de Helvetica (por 1000 em) para los caracteres ASCII 32..126.
  # Sirven para truncar y para alinear a la derecha. Lo que no esté acá se
  # asume 556 (el ancho de una cifra).
  HELV = {
    " " => 278, "!" => 278, '"' => 355, "#" => 556, "$" => 556, "%" => 889, "&" => 667, "'" => 191, "(" => 333, ")" => 333,
    "*" => 389, "+" => 584, "," => 278, "-" => 333, "." => 278, "/" => 278, "0" => 556, "1" => 556, "2" => 556, "3" => 556,
    "4" => 556, "5" => 556, "6" => 556, "7" => 556, "8" => 556, "9" => 556, ":" => 278, ";" => 278, "<" => 584, "=" => 584,
    ">" => 584, "?" => 556, "@" => 1015, "A" => 667, "B" => 667, "C" => 722, "D" => 722, "E" => 667, "F" => 611, "G" => 778,
    "H" => 722, "I" => 278, "J" => 500, "K" => 667, "L" => 556, "M" => 833, "N" => 722, "O" => 778, "P" => 667, "Q" => 778,
    "R" => 722, "S" => 667, "T" => 611, "U" => 722, "V" => 667, "W" => 944, "X" => 667, "Y" => 667, "Z" => 611, "[" => 278,
    "\\" => 278, "]" => 278, "^" => 469, "_" => 556, "`" => 333, "a" => 556, "b" => 556, "c" => 500, "d" => 556, "e" => 556,
    "f" => 278, "g" => 556, "h" => 556, "i" => 222, "j" => 222, "k" => 500, "l" => 222, "m" => 833, "n" => 556, "o" => 556,
    "p" => 556, "q" => 556, "r" => 333, "s" => 500, "t" => 278, "u" => 556, "v" => 500, "w" => 722, "x" => 500, "y" => 500,
    "z" => 500, "{" => 334, "|" => 260, "}" => 334, "~" => 584,
    "á" => 556, "é" => 556, "í" => 278, "ó" => 556, "ú" => 556, "ñ" => 556, "Á" => 667, "É" => 667, "Í" => 278, "Ó" => 778,
    "Ú" => 722, "Ñ" => 722, "ü" => 556, "·" => 278, "→" => 584, "–" => 556, "—" => 1000,
  }.freeze

  def self.build(datos:, edicion:, logo_path: nil)
    new(datos, edicion, logo_path).call
  end

  def initialize(datos, edicion, logo_path)
    @d = datos.deep_symbolize_keys
    @e = (edicion || {}).to_h.deep_symbolize_keys
    @logo_path = logo_path || Rails.root.join("public", "extractos-picash", "picap-logo.jpg").to_s
    @paginas = []      # cada una: String con operadores del content stream
    @y = 0.0
  end

  # ────────────────────────────────────────────────────────────── layout ──
  def call
    nueva_pagina
    cabecera
    bloque_titular
    bloque_resumen
    tabla_rrhh
    tabla_movimientos
    pie_de_paginas
    serializar
  end

  private

  def v(k, fallback = "")
    val = @e[k]
    val.nil? || val.to_s.strip.empty? ? fallback.to_s : val.to_s
  end

  def periodo
    p = @d[:periodo] || {}
    [v(:desde, p[:desde]), v(:hasta, p[:hasta])]
  end

  def movs_periodo
    desde, hasta = periodo
    (@d[:movimientos] || []).select do |m|
      f = m[:fecha].to_s[0, 10]
      (desde.empty? || f >= desde) && (hasta.empty? || f <= hasta)
    end
  end

  def vale?(m)
    !m[:valor].nil? && m[:moneda] == "COP" && m[:estado] != -1
  end

  def cabecera
    # Logo (JPEG) arriba a la izquierda. 110 pt de ancho, proporción 577×333.
    logo_w = 110.0
    logo_h = logo_w * 333.0 / 577.0
    imagen(MARGEN, @y, logo_w, logo_h)

    # Empresa debajo del logo.
    yy = @y + logo_h + 10
    texto(MARGEN, yy, v(:empresa, "DIGITAL PLATFORMS COLOMBIA S.A.S"), 9.5, :bold, TINTA); yy += 12
    texto(MARGEN, yy, "NIT #{v(:nit, '901381198')}", 8.5, :reg, TINTA_2); yy += 11
    texto(MARGEN, yy, v(:direccion), 8.5, :reg, TINTA_2); yy += 11
    texto(MARGEN, yy, "#{v(:ciudad)} · Tel. #{v(:telefono)}", 8.5, :reg, TINTA_2); yy += 11
    texto(MARGEN, yy, v(:email), 8.5, :reg, TINTA_2); yy += 11
    fin_izq = yy

    # Caja "ESTADO DE CUENTA" a la derecha.
    c = @d[:cuenta] || {}
    desde, hasta = periodo
    caja_w = 230.0
    x0 = PAGE_W - MARGEN - caja_w
    filas = [
      [:centro, "ESTADO DE CUENTA", 11, :bold],
      [:par, "DESDE:", fecha_corta(desde), "HASTA:", fecha_corta(hasta)],
      [:izq, "CUENTA PICASH", 9, :bold],
      [:kv, "NÚMERO", v(:numero, c[:numero]), :mono],
      [:izq, "#{v(:banco, c[:banco])} · #{v(:tipo, c[:tipo])}", 8.5, :reg],
      [:kv, "GENERADO:", fecha_larga(v(:generacion, Date.today.strftime('%Y-%m-%d'))), :bold],
    ]
    alto = 14 * filas.size + 12
    rect(x0, @y, caja_w, alto, nil, TINTA, 1.2)
    yy = @y + 8
    filas.each do |f|
      case f[0]
      when :centro then texto_centrado(x0 + caja_w / 2, yy + 9, f[1], f[2], f[3], TINTA)
      when :izq    then texto(x0 + 10, yy + 9, f[1], f[2], f[3], TINTA)
      when :kv
        texto(x0 + 10, yy + 9, f[1], 8.5, :reg, TINTA_2)
        texto(x0 + 10 + ancho_texto(f[1] + "  ", 8.5), yy + 9, f[2], 9, f[3] == :mono ? :mono : :bold, TINTA)
      when :par
        texto(x0 + 10, yy + 9, f[1], 8.5, :reg, TINTA_2)
        texto(x0 + 10 + ancho_texto("DESDE:  ", 8.5), yy + 9, f[2], 9, :bold, TINTA)
        texto(x0 + 120, yy + 9, f[3], 8.5, :reg, TINTA_2)
        texto(x0 + 120 + ancho_texto("HASTA:  ", 8.5), yy + 9, f[4], 9, :bold, TINTA)
      end
      yy += 14
    end
    linea(x0 + 8, @y + alto - 18, x0 + caja_w - 8, @y + alto - 18, LINEA, 0.5)
    @y = [fin_izq, @y + alto].max + 14
  end

  def bloque_titular
    t = @d[:titular] || {}
    celdas = [
      ["NOMBRE", v(:nombre, t[:nombre])], ["DOCUMENTO", v(:documento, t[:documento])], ["CARGO", v(:cargo, "—")],
      ["FECHA DE INGRESO", @e[:ingreso].to_s.empty? ? "—" : fecha_larga(@e[:ingreso])],
      ["SALARIO BÁSICO", dinero_o_guion(@e[:salario_basico])], ["SALARIO PICASH", dinero_o_guion(@e[:salario_picash])],
    ]
    alto = 2 * 26 + 10
    rect(MARGEN, @y, ANCHO, alto, GRIS, LINEA, 0.5)
    col_w = ANCHO / 3
    celdas.each_with_index do |(l, val), i|
      x = MARGEN + 10 + (i % 3) * col_w
      yy = @y + 8 + (i / 3) * 26
      texto(x, yy + 7, l, 7, :reg, TINTA_2)
      texto(x, yy + 19, truncar(val, 9, col_w - 20), 9, :bold, TINTA)
    end
    @y += alto + 14
  end

  def bloque_resumen
    r = @d[:resumen] || {}
    c = @d[:cuenta] || {}
    ur = c[:ultimo_retiro] || {}
    banda("RESUMEN")
    izq = [
      ["SALDO ANTERIOR", dinero(r[:saldo_anterior]), TINTA],
      ["TOTAL ABONOS (#{r.dig(:abonos, :cantidad)})", dinero(r.dig(:abonos, :valor)), VERDE],
      ["TOTAL CARGOS (#{r.dig(:cargos, :cantidad)})", dinero(r.dig(:cargos, :valor)), ROJO],
      ["SALDO SEGÚN MOVIMIENTOS", dinero(r[:saldo_final]), TINTA],
    ]
    der = [
      ["MOVIMIENTOS EN EL PERÍODO", r[:movimientos].to_s, TINTA],
      ["PAGOS RRHH (NÓMINA) (#{r.dig(:rrhh, :cantidad)})", dinero(r.dig(:rrhh, :valor)), VERDE],
      ["SALDO ACTUAL EN BILLETERA", dinero(c[:saldo_billetera]), TINTA],
      ["ÚLTIMO RETIRO", ur[:fecha] ? "#{fecha_corta(ur[:fecha])} #{ur[:fecha].to_s[11, 5]} · ##{ur[:consecutivo]}" : "—", TINTA],
    ]
    alto = 4 * 15 + 12
    rect(MARGEN, @y, ANCHO, alto, nil, LINEA, 0.5)
    col_w = ANCHO / 2
    [[izq, MARGEN], [der, MARGEN + col_w]].each do |filas, x0|
      filas.each_with_index do |(l, val, color), i|
        yy = @y + 8 + i * 15
        texto(x0 + 10, yy + 9, l, 7.5, :reg, TINTA_2)
        texto_derecha(x0 + col_w - 12, yy + 9, val, 9, :mono_b, color)
        linea(x0 + 10, yy + 14, x0 + col_w - 12, yy + 14, LINEA, 0.3) if i < 3
      end
    end
    @y += alto + 14
  end

  # Columnas: [título, ancho, alineación]
  # FECHA: "dd/mm/aaaa hh:mm" en Courier 8 pt son 16 × 4,8 = 77 pt + 12 de padding.
  COLS_RRHH = [["FECHA", 92, :izq], ["DESCRIPCIÓN", 241, :izq], ["REFERENCIA", 92, :izq], ["VALOR", 90, :der]].freeze
  COLS_MOVS = [["FECHA", 92, :izq], ["DESCRIPCIÓN", 183, :izq], ["REFERENCIA", 70, :izq], ["VALOR", 85, :der], ["SALDO", 85, :der]].freeze

  def tabla_rrhh
    filas = movs_periodo.select { |m| m[:rrhh] }
    total = filas.select { |m| vale?(m) }.sum { |m| m[:valor].to_f }
    banda("PAGOS REALIZADOS DESDE RRHH")
    encabezado_tabla(COLS_RRHH)
    if filas.empty?
      fila_tabla(COLS_RRHH, [["Sin pagos de RRHH en el período.", TINTA_2, :reg], ["", nil], ["", nil], ["", nil]])
    else
      filas.each do |m|
        fila_tabla(COLS_RRHH, [
          ["#{fecha_corta(m[:fecha])} #{m[:fecha].to_s[11, 5]}", TINTA, :mono],
          [m[:descripcion].to_s, TINTA, :reg, m[:detalle].to_s],
          [m[:referencia].to_s.empty? ? m[:id].to_s[-8..] : m[:referencia].to_s, TINTA_2, :mono],
          [dinero(m[:valor]), m[:valor].to_f >= 0 ? VERDE : ROJO, :mono],
        ], COLS_RRHH)
      end
    end
    fila_total(COLS_RRHH, "TOTAL PAGOS RRHH", "#{filas.size} pago#{filas.size == 1 ? '' : 's'}", dinero(total))
    @y += 14
  end

  def tabla_movimientos
    filas = movs_periodo
    r = @d[:resumen] || {}
    banda("MOVIMIENTOS")
    encabezado_tabla(COLS_MOVS)
    if filas.empty?
      fila_tabla(COLS_MOVS, [["No hay movimientos en el período seleccionado.", TINTA_2, :reg], ["", nil], ["", nil], ["", nil], ["", nil]])
      return
    end
    saldo = r[:saldo_anterior].to_f
    filas.each do |m|
      cuenta = vale?(m)
      saldo += m[:valor].to_f if cuenta
      saldo_txt = !m[:saldo_despues].nil? ? dinero(m[:saldo_despues]) : (cuenta ? dinero(saldo) : "")
      rechazado = m[:estado] == -1
      detalle = m[:detalle].to_s
      detalle = "#{detalle} (#{m[:moneda]})".strip if m[:moneda] != "COP"
      fila_tabla(COLS_MOVS, [
        ["#{fecha_corta(m[:fecha])} #{m[:fecha].to_s[11, 5]}", rechazado ? TINTA_2 : TINTA, :mono],
        [m[:descripcion].to_s, rechazado ? TINTA_2 : TINTA, :reg, detalle],
        [m[:referencia].to_s.empty? ? m[:id].to_s[-8..] : m[:referencia].to_s, TINTA_2, :mono],
        [m[:valor].nil? ? "—" : dinero(m[:valor]), rechazado ? TINTA_2 : (m[:valor].to_f >= 0 ? VERDE : ROJO), :mono],
        [saldo_txt, TINTA, :mono],
      ], COLS_MOVS)
    end
    linea(MARGEN, @y, MARGEN + ANCHO, @y, LINEA, 0.5)
    @y += 10
    texto(MARGEN, @y + 8, truncar(v(:nota), 7.5, ANCHO), 7.5, :reg, TINTA_2)
  end

  # ─────────────────────────────────────────────────────── tablas / banda ──
  def banda(titulo)
    asegurar_espacio(40)
    rect(MARGEN, @y, ANCHO, 15, MORADO, nil)
    texto_centrado(MARGEN + ANCHO / 2, @y + 10.5, titulo, 8.5, :bold, BLANCO)
    @y += 15
  end

  def encabezado_tabla(cols)
    rect(MARGEN, @y, ANCHO, 14, GRIS, LINEA, 0.4)
    x = MARGEN
    cols.each do |(t, w, al)|
      if al == :der then texto_derecha(x + w - 6, @y + 10, t, 7, :bold, TINTA_2)
      else texto(x + 6, @y + 10, t, 7, :bold, TINTA_2)
      end
      x += w
    end
    @y += 14
  end

  # celdas: [texto, color, fuente, detalle_opcional]
  def fila_tabla(cols, celdas, cols_para_continuar = nil)
    con_detalle = celdas.any? { |c| c[3].to_s != "" }
    alto = con_detalle ? 22 : 13
    if @y + alto > PAGE_H - MARGEN - 24
      nueva_pagina
      encabezado_tabla(cols_para_continuar || cols) if cols_para_continuar
    end
    x = MARGEN
    cols.each_with_index do |(_, w, al), i|
      txt, color, fuente, detalle = celdas[i]
      next (x += w) if txt.nil? || color.nil?
      s = truncar(txt, 8, w - 12, fuente)
      if al == :der then texto_derecha(x + w - 6, @y + 9.5, s, 8, fuente, color)
      else texto(x + 6, @y + 9.5, s, 8, fuente, color)
      end
      texto(x + 6, @y + 18.5, truncar(detalle.to_s, 7, w - 12), 7, :reg, TINTA_2) if detalle.to_s != ""
      x += w
    end
    @y += alto
    linea(MARGEN, @y, MARGEN + ANCHO, @y, [0.925, 0.910, 0.953], 0.3)
  end

  def fila_total(cols, etiqueta, n_txt, valor_txt)
    asegurar_espacio(16)
    rect(MARGEN, @y, ANCHO, 14, GRIS, LINEA, 0.4)
    texto(MARGEN + 6, @y + 10, etiqueta, 8, :bold, TINTA)
    x_ref = MARGEN + cols[0][1] + cols[1][1]
    texto(x_ref + 6, @y + 10, n_txt, 8, :bold, TINTA)
    texto_derecha(MARGEN + ANCHO - 6, @y + 10, valor_txt, 8, :mono_b, TINTA)
    @y += 14
  end

  def asegurar_espacio(alto)
    nueva_pagina if @y + alto > PAGE_H - MARGEN - 24
  end

  # ───────────────────────────────────────────────────────── primitivas ──
  def nueva_pagina
    @paginas << String.new(encoding: "BINARY")
    @y = MARGEN
  end

  def pdf_y(y_desde_arriba)
    PAGE_H - y_desde_arriba
  end

  def fuente_key(f)
    case f
    when :bold   then "/F2"
    when :mono   then "/F3"
    when :mono_b then "/F4"
    else "/F1"
    end
  end

  def texto(x, y, s, size, fuente, color)
    s = s.to_s
    return if s.empty?
    @paginas.last << format("BT %s %.1f Tf %.3f %.3f %.3f rg %.2f %.2f Td (%s) Tj ET\n",
                            fuente_key(fuente), size, *color, x, pdf_y(y), escapar(s))
  end

  def texto_derecha(x_der, y, s, size, fuente, color)
    texto(x_der - ancho_texto(s, size, fuente), y, s, size, fuente, color)
  end

  def texto_centrado(x_c, y, s, size, fuente, color)
    texto(x_c - ancho_texto(s, size, fuente) / 2, y, s, size, fuente, color)
  end

  def rect(x, y, w, h, relleno, borde, grosor = 0.5)
    ops = +""
    if relleno
      ops << format("%.3f %.3f %.3f rg %.2f %.2f %.2f %.2f re f\n", *relleno, x, pdf_y(y + h), w, h)
    end
    if borde
      ops << format("%.3f %.3f %.3f RG %.2f w %.2f %.2f %.2f %.2f re S\n", *borde, grosor, x, pdf_y(y + h), w, h)
    end
    @paginas.last << ops
  end

  def linea(x1, y1, x2, y2, color, grosor)
    @paginas.last << format("%.3f %.3f %.3f RG %.2f w %.2f %.2f m %.2f %.2f l S\n", *color, grosor, x1, pdf_y(y1), x2, pdf_y(y2))
  end

  def imagen(x, y, w, h)
    return unless @logo_bytes = (@logo_bytes || (File.binread(@logo_path) rescue nil))
    @paginas.last << format("q %.2f 0 0 %.2f %.2f %.2f cm /Im1 Do Q\n", w, h, x, pdf_y(y + h))
  end

  def pie_de_paginas
    total = @paginas.size
    @paginas.each_with_index do |pg, i|
      y = PAGE_H - MARGEN + 12
      pg << format("BT /F1 7 Tf %.3f %.3f %.3f rg %.2f %.2f Td (%s) Tj ET\n", *TINTA_2, MARGEN, pdf_y(y),
                   escapar("Extracto Picash · #{v(:empresa, 'DIGITAL PLATFORMS COLOMBIA S.A.S')} · generado desde el portal de Monitoreo · #{@d[:wallet_id]}"))
      s = "Página #{i + 1} de #{total}"
      pg << format("BT /F1 7 Tf %.3f %.3f %.3f rg %.2f %.2f Td (%s) Tj ET\n", *TINTA_2, PAGE_W - MARGEN - ancho_texto(s, 7), pdf_y(y), escapar(s))
    end
  end

  # ────────────────────────────────────────────────────────── métricas ──
  def ancho_texto(s, size, fuente = :reg)
    s = s.to_s
    return s.length * 0.6 * size if fuente == :mono || fuente == :mono_b
    factor = fuente == :bold ? 1.06 : 1.0
    s.each_char.sum { |ch| HELV.fetch(ch, 556) } / 1000.0 * size * factor
  end

  def truncar(s, size, max_w, fuente = :reg)
    s = s.to_s
    return s if ancho_texto(s, size, fuente) <= max_w
    corte = s
    while corte.length > 1 && ancho_texto(corte + "…", size, fuente) > max_w
      corte = corte[0..-2]
    end
    corte + "…"
  end

  def dinero(n)
    return "—" if n.nil?
    entero = n.to_f.round.abs.to_i.to_s.reverse.scan(/\d{1,3}/).join(".").reverse
    (n.to_f.round < 0 ? "-$ " : "$ ") + entero
  end

  def dinero_o_guion(x)
    x.to_s.strip.empty? ? "—" : dinero(x)
  end

  def fecha_corta(s)
    s.to_s[0, 10].split("-").reverse.join("/")
  end

  MESES = %w[enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre].freeze
  def fecha_larga(iso)
    y, m, d = iso.to_s[0, 10].split("-").map(&:to_i)
    return iso.to_s if y.nil? || m.nil? || d.nil? || m < 1 || m > 12
    "#{format('%02d', d)} de #{MESES[m - 1]} de #{y}"
  end

  # WinAnsi (CP1252) + escape de los tres caracteres especiales del string PDF.
  # Lo que no exista en CP1252 (→, …) se reemplaza antes por un equivalente ASCII.
  def escapar(s)
    s = s.to_s.gsub("→", "->").gsub("…", "...").gsub("·", "·")
    s.encode("Windows-1252", undef: :replace, invalid: :replace, replace: "?")
     .force_encoding("BINARY").gsub("\\", "\\\\\\\\").gsub("(", "\\(").gsub(")", "\\)")
  end

  # ─────────────────────────────────────────────────────── serializar ──
  def serializar
    objetos = []   # cada uno: String (cuerpo del objeto, sin "N 0 obj")
    # 1 catálogo, 2 pages, 3-6 fuentes, 7 imagen (o placeholder), luego páginas y contenidos.
    objetos << "<< /Type /Catalog /Pages 2 0 R >>"
    objetos << nil # pages, se completa al final
    %w[Helvetica Helvetica-Bold Courier Courier-Bold].each do |f|
      objetos << "<< /Type /Font /Subtype /Type1 /BaseFont /#{f} /Encoding /WinAnsiEncoding >>"
    end
    if @logo_bytes
      objetos << "<< /Type /XObject /Subtype /Image /Width 577 /Height 333 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length #{@logo_bytes.bytesize} >>\nstream\n#{@logo_bytes}\nendstream"
    else
      objetos << "<< >>"
    end
    recursos = "<< /Font << /F1 3 0 R /F2 4 0 R /F3 5 0 R /F4 6 0 R >> /XObject << /Im1 7 0 R >> >>"
    ids_paginas = []
    @paginas.each do |contenido|
      objetos << "<< /Length #{contenido.bytesize} >>\nstream\n#{contenido}\nendstream"
      id_contenido = objetos.size
      objetos << "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 #{PAGE_W} #{PAGE_H}] /Resources #{recursos} /Contents #{id_contenido} 0 R >>"
      ids_paginas << objetos.size
    end
    objetos[1] = "<< /Type /Pages /Kids [#{ids_paginas.map { |i| "#{i} 0 R" }.join(' ')}] /Count #{ids_paginas.size} >>"

    out = +"%PDF-1.4\n%\xE2\xE3\xCF\xD3\n".force_encoding("BINARY")
    offsets = []
    objetos.each_with_index do |cuerpo, i|
      offsets << out.bytesize
      out << "#{i + 1} 0 obj\n".b << cuerpo.b << "\nendobj\n".b
    end
    xref = out.bytesize
    out << "xref\n0 #{objetos.size + 1}\n0000000000 65535 f \n".b
    offsets.each { |o| out << format("%010d 00000 n \n", o).b }
    out << "trailer\n<< /Size #{objetos.size + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n".b
    out
  end
end
