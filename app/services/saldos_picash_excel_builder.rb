# app/services/saldos_picash_excel_builder.rb
# Excel "SALDOS-01-31 <MES> <AÑO>.xlsx" — Informes → Saldos Picash.
#
# Se arma SOBRE la plantilla oficial (lib/templates/saldos_picash_plantilla.xlsx,
# el archivo de agosto 2026 tal cual) editando el paquete OOXML. Port del generador
# de Python con el que se validó agosto 2026 (489/489 validaciones, tablas
# dinámicas refrescadas en Microsoft Excel sin reparación). Qué se toca:
#   * BASE: se reemplazan las filas de datos con los estilos de la plantilla por
#     columna; P, Q, S y T van como fórmula con su valor calculado:
#       P RESULTADO = IFERROR(VLOOKUP(I,Tabla1[],3,0),"NO ENCONTRADO")
#       Q VALORES   = IF(G>=0,"POSITIVO","NEGATIVO")
#       S CRUCE     = VLOOKUP(I,[1]BASE!$A:$C,3,FALSE) solo si el corte viene del
#                     Excel oficial (cruce_modo "vinculo_externo"); si no, valor.
#       T KEY       = B=S
#     Celdas que en el oficial están escritas a mano (columna `literales`) van como valor.
#   * Caché de tablas dinámicas con origen BASE!A1:T…: elementos y registros nuevos,
#     refreshOnLoad="1" (Excel la vuelve a calcular al abrir).
#   * Las 12 tablas vigentes: elementos (se conservan por NOMBRE los ocultos y
#     contraídos), filas, ubicación y las celdas visibles de la hoja.
#   * Libro: rangos con nombre de BASE, fullCalcOnLoad, sin calcChain.xml.
#   * Todo lo demás (HOMOLOGACIÓN/Tabla1, Power Query, conexiones, vínculo externo,
#     hojas y cachés heredadas) se copia sin cambios.
# Compatible con Ruby 2.6.

require "zip"
require "stringio"

class SaldosPicashExcelBuilder
  COLUMNAS = %w[TYPE PICASH_TYPE TRANSACTION_TYPE TRANSACTION_ID ULTIMA_TX SALDO SALDO_ACTUAL CURRENCY USER_ID
                NAME COMPANY_NAME ID_COMPANY FECHA SERVICIOS TYPE_USER RESULTADO VALORES Empleados? CRUCE KEY].freeze
  NUMERICAS = %w[ULTIMA_TX SALDO SALDO_ACTUAL FECHA SERVICIOS].freeze
  FORMULAS = {
    "RESULTADO" => 'IFERROR(VLOOKUP(I%<r>d,Tabla1[],3,0),"NO ENCONTRADO")',
    "VALORES"   => 'IF(G%<r>d>=0,"POSITIVO","NEGATIVO")',
    "KEY"       => "B%<r>d=S%<r>d",
  }.freeze
  FORMULA_CRUCE_VINCULO = "VLOOKUP(I%<r>d,[1]BASE!$A:$C,3,FALSE)".freeze
  MESES = %w[ENERO FEBRERO MARZO ABRIL MAYO JUNIO JULIO AGOSTO SEPTIEMBRE OCTUBRE NOVIEMBRE DICIEMBRE].freeze
  EPOCA = Time.utc(1899, 12, 30)
  CTRL      = /[\x00-\x08\x0b\x0c\x0e-\x1f]/.freeze
  CTRL_ATTR = /[\x00-\x1f]/.freeze
  HOJA_BASE = "BASE".freeze

  # filas: Arrays de 20 valores (orden COLUMNAS; FECHA como serial de Excel, KEY true/false/"#N/A")
  # literales: Set/Array de [indice_fila, "COLUMNA"] escritas a mano (sin fórmula)
  # → { data:, filename:, pivots: [{hoja:, nombre:, filas:, total:}] }
  def self.build(filas, mes, cruce_modo: "valor", literales: [], plantilla: SaldosPicashPlantilla.instancia)
    new(filas, mes, cruce_modo, literales, plantilla).build
  end

  def self.nombre_archivo(mes)
    anio, m = mes.split("-").map(&:to_i)
    ultimo = Date.new(anio, m, -1).day
    format("SALDOS-01-%02d %s %d.xlsx", ultimo, MESES[m - 1], anio)
  end

  def initialize(filas, mes, cruce_modo, literales, plantilla)
    @filas = filas
    @mes = mes
    @cruce_modo = cruce_modo
    @literales = {}
    literales.each { |i, c| @literales[[i, c]] = true }
    @pl = plantilla
  end

  def build
    cambios = {}
    info = { pivots: [] }
    Zip::File.open(@pl.ruta) do |z|
      @ss = Cadenas.new(@pl.leer_de(z, "xl/sharedStrings.xml"))
      hojas = @pl.hojas
      base = hojas.find { |h| h[:nombre] == HOJA_BASE }
      idx_base = hojas.index(base)

      xml_base, ultima = escribir_base(@pl.leer_de(z, base[:parte]))
      cambios[base[:parte]] = xml_base

      @pl.caches_base.each do |parte_cache|
        x = @pl.leer_de(z, parte_cache)
        nombres, = SaldosPicashPlantilla.cache_items(x)
        raise "La caché #{parte_cache} tiene #{nombres.size} campos; BASE tiene #{COLUMNAS.size}" if nombres.size != COLUMNAS.size
        @xml_cache_tpl = x
        xml_def, xml_regs, compartidos = regenerar_cache(x, nombres, ultima)
        cambios[parte_cache] = xml_def
        parte_regs = @pl.rels(z, parte_cache).values.find { |ty, _, _| ty == "pivotCacheRecords" }[1]
        cambios[parte_regs] = xml_regs

        por_hoja = {}
        @pl.pivots.select { |p| p.cache_parte == parte_cache }.each do |p|
          render, total = SaldosPicashPivots.renderizar(@filas, p)
          cambios[p.parte] = regenerar_pivot(p, compartidos, render)
          (por_hoja[p.parte_hoja] ||= []) << [p, render, total]
          info[:pivots] << { hoja: p.hoja, nombre: p.nombre, filas: render, total: total }
        end
        por_hoja.each { |parte_hoja, lista| cambios[parte_hoja] = escribir_celdas_pivots(@pl.leer_de(z, parte_hoja), lista) }
      end

      wb = @pl.leer_de(z, "xl/workbook.xml")
      wb = wb.gsub(%r{<definedName [^>]*localSheetId="#{idx_base}"[^>]*>#{Regexp.escape(HOJA_BASE)}![^<]*</definedName>}) do |m|
        m.gsub(/(:\$[A-Z]+\$)\d+/) { "#{$1}#{ultima}" }
      end
      wb = wb.sub(/<calcPr\b([^>]*?)\/>/) { "<calcPr#{$1.gsub(/\s*fullCalcOnLoad="\d"/, '')} fullCalcOnLoad=\"1\"/>" }
      cambios["xl/workbook.xml"] = wb
      if z.find_entry("xl/calcChain.xml")
        cambios["xl/calcChain.xml"] = nil
        cambios["xl/_rels/workbook.xml.rels"] = @pl.leer_de(z, "xl/_rels/workbook.xml.rels").gsub(/<Relationship [^>]*Target="calcChain.xml"[^>]*\/>/, "")
        cambios["[Content_Types].xml"] = @pl.leer_de(z, "[Content_Types].xml").gsub(%r{<Override [^>]*PartName="/xl/calcChain.xml"[^>]*/>}, "")
      end
      cambios["xl/sharedStrings.xml"] = @ss.serializar

      buffer = Zip::OutputStream.write_buffer(StringIO.new) do |zos|
        z.entries.each do |e|
          next if e.directory?
          if cambios.key?(e.name)
            next if cambios[e.name].nil?
            zos.put_next_entry(e.name, nil, nil, Zip::Entry::DEFLATED, Zlib::DEFAULT_COMPRESSION)
            zos.write(cambios[e.name].b)
          else
            zos.copy_raw_entry(e)
          end
        end
      end
      info[:data] = buffer.string
    end
    info[:filename] = self.class.nombre_archivo(@mes)
    info[:filas_base] = @filas.size
    info
  end

  # ── escape y números ───────────────────────────────────────────────
  def esc(s, attr = false)
    s = s.to_s.gsub(/_(x[0-9A-Fa-f]{4}_)/, '_x005F_\1')
    s = s.gsub(attr ? CTRL_ATTR : CTRL) { |c| format("_x%04X_", c.ord) }
    s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
  end

  def num(v)
    f = v.to_f
    return "0" if f == 0
    (f % 1).zero? && f.abs < 1e15 ? f.to_i.to_s : f.to_s
  end

  def iso(serial)
    (EPOCA + (serial.to_f * 86_400).round).strftime("%Y-%m-%dT%H:%M:%S")
  end

  def tipo_valor(v)
    return "b" if v == true || v == false
    return "n" if v.is_a?(Numeric)
    return "e" if v.is_a?(String) && v.start_with?("#")
    "s"
  end

  # ── BASE ───────────────────────────────────────────────────────────
  def escribir_base(xml)
    sd = xml.match(%r{<sheetData>(.*)</sheetData>}m)
    fila1 = sd[1][%r{<row r="1"[ >].*?</row>}m]
    fila2 = sd[1][%r{<row r="2"[ >].*?</row>}m]
    attrs_fila = fila2[/\A<row r="2"([^>]*)>/, 1]
    estilos = {}
    fila2.scan(/<c r="([A-Z]+)2"(?: s="(\d+)")?/) { |col, s| estilos[col] = s }
    letras = (1..COLUMNAS.size).map { |i| SaldosPicashPlantilla.num_a_col(i) }
    partes = [fila1]
    @filas.each_with_index do |f, i|
      r = i + 2
      celdas = +""
      letras.each_with_index do |letra, j|
        col = COLUMNAS[j]
        ref = "#{letra}#{r}"
        st  = estilos[letra] ? " s=\"#{estilos[letra]}\"" : ""
        v   = f[j]
        literal = @literales.key?([i, col])
        formula = if literal then nil
                  elsif FORMULAS.key?(col) then format(FORMULAS[col], r: r)
                  elsif col == "CRUCE" && @cruce_modo == "vinculo_externo" then format(FORMULA_CRUCE_VINCULO, r: r)
                  end
        if formula || (col == "CRUCE" && v.to_s.start_with?("#"))
          celdas << celda_formula(ref, st, formula, v)
        elsif NUMERICAS.include?(col) && !literal
          celdas << "<c r=\"#{ref}\"#{st}><v>#{num(v)}</v></c>"
        else
          celdas << "<c r=\"#{ref}\"#{st} t=\"s\"><v>#{@ss.get(v.nil? ? '' : v.to_s)}</v></c>"
        end
      end
      partes << "<row r=\"#{r}\"#{attrs_fila}>#{celdas}</row>"
    end
    ultima = @filas.size + 1
    xml = sd.pre_match + "<sheetData>" + partes.join + "</sheetData>" + sd.post_match
    xml = xml.sub(/<dimension ref="[^"]*"\/>/, "<dimension ref=\"A1:T#{ultima}\"/>")
    xml = xml.gsub(/(<autoFilter ref="A1:)[A-Z]+\d+"/) { "#{$1}T#{ultima}\"" }
    [xml, ultima]
  end

  def celda_formula(ref, st, formula, valor)
    f = formula ? "<f>#{esc(formula)}</f>" : ""
    case tipo_valor(valor)
    when "b" then "<c r=\"#{ref}\"#{st} t=\"b\">#{f}<v>#{valor ? 1 : 0}</v></c>"
    when "e" then "<c r=\"#{ref}\"#{st} t=\"e\">#{f}<v>#{esc(valor)}</v></c>"
    when "n" then "<c r=\"#{ref}\"#{st}>#{f}<v>#{num(valor)}</v></c>"
    else "<c r=\"#{ref}\"#{st} t=\"str\">#{f}<v>#{esc(valor)}</v></c>"
    end
  end

  # ── caché ──────────────────────────────────────────────────────────
  def regenerar_cache(xml_def, nombres, ultima)
    _, shared_tpl, = SaldosPicashPlantilla.cache_items(xml_def)
    compartidos = {}
    campos_xml = []
    bloques = xml_def.to_enum(:scan, %r{<cacheField\b(.*?)(?:/>|>(.*?)</cacheField>)}m).map { Regexp.last_match }
    bloques.each_with_index do |m, i|
      serie = @filas.map { |f| f[i] }
      cab = m[2].nil? ? "<cacheField#{m[1]}>" : m[0][/\A<cacheField\b[^>]*>/]
      si =
        if shared_tpl[i]
          vals = serie.uniq
          compartidos[i] = vals
          cuerpo = vals.map { |v| tipo_valor(v) == "s" ? "<s v=\"#{esc(v, true)}\"/>" : "<n v=\"#{num(v)}\"/>" }.join
          "<sharedItems count=\"#{vals.size}\">#{cuerpo}</sharedItems>"
        elsif nombres[i] == "FECHA"
          "<sharedItems containsSemiMixedTypes=\"0\" containsNonDate=\"0\" containsDate=\"1\" containsString=\"0\" " \
            "minDate=\"#{iso(serie.min)}\" maxDate=\"#{iso(serie.max)}\"/>"
        elsif serie.all? { |v| v.is_a?(Numeric) }
          entero = serie.all? { |v| (v.to_f % 1).zero? }
          "<sharedItems containsSemiMixedTypes=\"0\" containsString=\"0\" containsNumber=\"1\"" \
            "#{entero ? ' containsInteger="1"' : ''} minValue=\"#{num(serie.min)}\" maxValue=\"#{num(serie.max)}\"/>"
        else
          nums = serie.select { |v| tipo_valor(v) == "n" }
          nums.empty? ? "<sharedItems/>" :
            "<sharedItems containsMixedTypes=\"1\" containsNumber=\"1\" minValue=\"#{num(nums.min)}\" maxValue=\"#{num(nums.max)}\"/>"
        end
      campos_xml << "#{cab}#{si}</cacheField>"
    end
    xml_def = xml_def.sub(%r{<cacheFields\b[^>]*>.*</cacheFields>}m) { "<cacheFields count=\"#{campos_xml.size}\">#{campos_xml.join}</cacheFields>" }
    ahora = (Time.now.utc - EPOCA) / 86_400.0
    xml_def = xml_def.sub(/recordCount="\d+"/, "recordCount=\"#{@filas.size}\"")
                     .sub(/refreshedDate="[^"]*"/, "refreshedDate=\"#{ahora}\"")
                     .sub(/(<worksheetSource ref=")A1:[A-Z]+\d+"/) { "#{$1}A1:T#{ultima}\"" }
    xml_def = xml_def.sub("<pivotCacheDefinition ", '<pivotCacheDefinition refreshOnLoad="1" ') unless xml_def.include?("refreshOnLoad")

    pos = {}
    compartidos.each { |i, vals| h = {}; vals.each_with_index { |v, k| h[v] = k }; pos[i] = h }
    regs = +""
    @filas.each do |f|
      regs << "<r>"
      f.each_with_index do |v, i|
        if pos[i] then regs << "<x v=\"#{pos[i][v]}\"/>"
        elsif nombres[i] == "FECHA" then regs << "<d v=\"#{iso(v)}\"/>"
        else
          t = tipo_valor(v)
          regs << case t
                  when "n" then "<n v=\"#{num(v)}\"/>"
                  when "b" then "<b v=\"#{v ? 1 : 0}\"/>"
                  else "<#{t} v=\"#{esc(v, true)}\"/>"
                  end
        end
      end
      regs << "</r>"
    end
    cab = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' + "\n" \
          '<pivotCacheRecords xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ' \
          'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" ' \
          'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" mc:Ignorable="xr" ' \
          'xmlns:xr="http://schemas.microsoft.com/office/spreadsheetml/2014/revision" ' \
          "count=\"#{@filas.size}\">"
    [xml_def, cab + regs + "</pivotCacheRecords>", compartidos]
  end

  # ── tablas dinámicas ───────────────────────────────────────────────
  def regenerar_pivot(p, compartidos, render)
    xml = p.xml.dup
    orden_items = {}
    bloque = xml.match(%r{(<pivotFields\b[^>]*>)(.*)(</pivotFields>)}m)
    nuevos = []
    bloque[2].to_enum(:scan, %r{<pivotField\b([^>]*?)(?:/>|>(.*?)</pivotField>)}m).map { Regexp.last_match }.each_with_index do |m, i|
      campo = p.campos[i]
      if campo.valores.empty? || !compartidos.key?(i)
        nuevos << m[0]
        next
      end
      vals = compartidos[i]
      idx = {}
      vals.each_with_index { |v, k| idx[v] = k }
      hay_filtro = !campo.ocultos.empty?
      sd_def = campo.contraidos.size * 2 >= campo.valores.size
      orden = campo.valores.select { |v| idx.key?(v) } + vals.reject { |v| campo.conocidos.include?(v) }
      orden_items[i] = orden
      items = orden.map do |v|
        conocido = campo.conocidos.include?(v)
        h = conocido ? campo.ocultos.include?(v) : hay_filtro
        contraido = conocido ? campo.contraidos.include?(v) : sd_def
        "<item#{h ? ' h="1"' : ''}#{contraido ? ' sd="0"' : ''} x=\"#{idx[v]}\"/>"
      end
      extras = (m[2] || "").scan(/<item\b[^>]*\bt="[^"]*"[^>]*\/>/)
      cuerpo = m[2].sub(%r{<items\b[^>]*>.*?</items>}m) { "<items count=\"#{items.size + extras.size}\">#{items.join}#{extras.join}</items>" }
      nuevos << "<pivotField#{m[1]}>#{cuerpo}</pivotField>"
    end
    xml = bloque.pre_match + bloque[1] + nuevos.join + bloque[3] + bloque.post_match

    n = p.filas.size
    items_xml = []
    previo = []
    render.each do |fila|
      etiquetas = fila[0, n].compact
      comunes = 0
      comunes += 1 while comunes < [previo.size, etiquetas.size].min && previo[comunes] == etiquetas[comunes]
      xs = (comunes...etiquetas.size).map do |nivel|
        v = etiquetas[nivel] == SaldosPicashPlantilla::VACIO ? "" : etiquetas[nivel]
        k = orden_items[p.filas[nivel]].index(v)
        k.zero? ? "<x/>" : "<x v=\"#{k}\"/>"
      end
      items_xml << "<i#{comunes > 0 ? " r=\"#{comunes}\"" : ''}>#{xs.join}</i>"
      previo = etiquetas
    end
    items_xml << '<i t="grand"><x/></i>'
    xml = xml.sub(%r{<rowItems\b[^>]*>.*?</rowItems>}m) { "<rowItems count=\"#{items_xml.size}\">#{items_xml.join}</rowItems>" }

    c0, r0 = p.celda_inicio
    c_fin = SaldosPicashPlantilla.num_a_col(SaldosPicashPlantilla.col_a_num(c0) + n)
    xml = xml.sub(/<location ref="[^"]*"/, "<location ref=\"#{c0}#{r0}:#{c_fin}#{r0 + render.size + 1}\"")

    # Formatos que apuntan a elementos por índice: se reasignan por valor o se quitan.
    # En pivotArea/reference (CT_Index) el atributo v es obligatorio.
    # Posición vieja → valor: se relee del XML de la plantilla (los campos compactos no guardan repetidos).
    viejos = {}
    _, shared_tpl, = SaldosPicashPlantilla.cache_items(@xml_cache_tpl)
    p.xml[%r{<pivotFields\b[^>]*>(.*)</pivotFields>}m, 1].scan(%r{<pivotField\b(?:[^>]*?)(?:/>|>(.*?)</pivotField>)}m).each_with_index do |(cuerpo), fi|
      next unless orden_items.key?(fi)
      h = {}
      (cuerpo || "").scan(/<item\b([^>]*)\/>/).flatten.reject { |a| a =~ /\bt="/ }.each_with_index do |a, k|
        h[k] = shared_tpl[fi] ? shared_tpl[fi][a[/\bx="(\d+)"/, 1].to_i] : nil
      end
      viejos[fi] = h
    end
    fm = xml.match(%r{<formats\b[^>]*>(.*?)</formats>}m)
    if fm
      formatos = fm[1].scan(%r{<format\b.*?</format>}m).map do |f|
        ok = true
        nuevo = f.gsub(%r{<reference field="(\d+)"[^>]*>.*?</reference>}m) do |ref|
          fld = $1.to_i
          next ref unless orden_items.key?(fld)
          ref.gsub(%r{<x(?: v="(\d+)")?/>}) do |xm|
            val = viejos[fld][($1 || "0").to_i]
            k = orden_items[fld].index(val)
            if k.nil?
              ok = false
              xm
            else
              "<x v=\"#{k}\"/>"
            end
          end
        end
        ok ? nuevo : nil
      end.compact
      reemplazo = formatos.empty? ? "" : "<formats count=\"#{formatos.size}\">#{formatos.join}</formats>"
      xml = fm.pre_match + reemplazo + fm.post_match
    end
    xml
  end

  def escribir_celdas_pivots(xml_hoja, lista)
    sd = xml_hoja.match(%r{<sheetData>(.*)</sheetData>|<sheetData/>}m)
    filas = {}
    (sd[1] || "").scan(%r{<row r="(\d+)"([^>]*?)(?:/>|>(.*?)</row>)}m) do |r, attrs, cuerpo|
      celdas = {}
      (cuerpo || "").to_enum(:scan, %r{<c r="([A-Z]+)\d+"[^>]*?(?:/>|>.*?</c>)}m).map { Regexp.last_match }.each { |c| celdas[c[1]] = c[0] }
      filas[r.to_i] = [attrs, celdas]
    end
    attrs_def = filas.empty? ? "" : filas.values.first[0]
    lista.each do |p, render, total|
      c0, r0 = p.celda_inicio
      fin_viejo = p.ubicacion.split(":").last[/\d+/].to_i
      ncols = p.filas.size + 1
      letras = (0...ncols).map { |k| SaldosPicashPlantilla.num_a_col(SaldosPicashPlantilla.col_a_num(c0) + k) }
      estilo = lambda do |fila_n, letra|
        c = (filas[fila_n] || ["", {}])[1][letra].to_s
        c[/ s="(\d+)"/, 1]
      end
      est_dato  = letras.map { |l| estilo.call(r0 + 1, l) }
      est_total = letras.map { |l| estilo.call(fin_viejo, l) }
      ((r0 + 1)..fin_viejo).each { |r| letras.each { |l| filas[r][1].delete(l) } if filas[r] }
      previo = []
      render.each_with_index do |fila, k|
        r = r0 + 1 + k
        etiquetas = fila[0...-1]
        comunes = 0
        comunes += 1 while comunes < previo.size && !etiquetas[comunes].nil? && previo[comunes] == etiquetas[comunes]
        filas[r] ||= [attrs_def, {}]
        celdas = filas[r][1]
        etiquetas.each_with_index do |e, j|
          next if e.nil? || j < comunes
          s = est_dato[j] ? " s=\"#{est_dato[j]}\"" : ""
          celdas[letras[j]] = "<c r=\"#{letras[j]}#{r}\"#{s} t=\"s\"><v>#{@ss.get(e)}</v></c>"
        end
        s = est_dato.last ? " s=\"#{est_dato.last}\"" : ""
        celdas[letras.last] = "<c r=\"#{letras.last}#{r}\"#{s}><v>#{num(fila.last)}</v></c>"
        previo = etiquetas
      end
      r = r0 + 1 + render.size
      filas[r] ||= [attrs_def, {}]
      s = est_total.first ? " s=\"#{est_total.first}\"" : ""
      filas[r][1][letras.first] = "<c r=\"#{letras.first}#{r}\"#{s} t=\"s\"><v>#{@ss.get('Total general')}</v></c>"
      s = est_total.last ? " s=\"#{est_total.last}\"" : ""
      filas[r][1][letras.last] = "<c r=\"#{letras.last}#{r}\"#{s}><v>#{num(total)}</v></c>"
    end
    partes = filas.keys.sort.map do |r|
      attrs, celdas = filas[r]
      cuerpo = celdas.keys.sort_by { |c| SaldosPicashPlantilla.col_a_num(c) }.map { |c| celdas[c] }.join
      if !cuerpo.empty? || attrs.include?("customFormat") || attrs.include?("ht=")
        "<row r=\"#{r}\"#{attrs}>#{cuerpo}</row>"
      else
        "<row r=\"#{r}\"#{attrs}/>"
      end
    end
    sd.pre_match + "<sheetData>" + partes.join + "</sheetData>" + sd.post_match
  end

  # Tabla de cadenas compartidas: las existentes quedan intactas (las usan las demás hojas) y las
  # nuevas se agregan al final, sin repetir entre sí. No se cargan las ~300 mil cadenas existentes
  # para deduplicar contra ellas (memoria); Excel admite cadenas repetidas en la tabla.
  class Cadenas
    def initialize(xml)
      @xml = xml
      @idx = {}
      @n = xml[/uniqueCount="(\d+)"/, 1].to_i
      @nuevas = []
      @usos = 0
    end

    def get(s)
      @usos += 1
      unless @idx.key?(s)
        @idx[s] = @n
        @n += 1
        @nuevas << s
      end
      @idx[s]
    end

    def serializar
      esc = lambda do |s|
        s.gsub(/_(x[0-9A-Fa-f]{4}_)/, '_x005F_\1').gsub(SaldosPicashExcelBuilder::CTRL) { |c| format("_x%04X_", c.ord) }
         .gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
      end
      extra = @nuevas.map { |s| s != s.strip ? "<si><t xml:space=\"preserve\">#{esc.call(s)}</t></si>" : "<si><t>#{esc.call(s)}</t></si>" }.join
      xml = @xml.sub("</sst>", extra + "</sst>")
      xml = xml.sub(/uniqueCount="\d+"/, "uniqueCount=\"#{@n}\"")
      m = xml.match(/<sst\b[^>]*\bcount="(\d+)"/)
      xml = xml.sub(/(<sst\b[^>]*\b)count="\d+"/) { "#{$1}count=\"#{m[1].to_i + @usos}\"" } if m
      xml
    end
  end
end
