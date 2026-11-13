# app/services/storage_smu_excel_builder.rb
# Excel "STORAGE SMU <MES> <AÑO>.xlsx" — Informes → Storage → Storage SMU.
#
# Se arma SOBRE la plantilla manual (lib/templates/storage_smu_plantilla.xlsx,
# el informe de agosto 2026 hecho a mano): se conservan tema, estilos, la tabla
# de Excel `Tabla2` (TableStyleLight13), bordes, anchos, formatos de moneda y
# las fórmulas, y solo se reemplazan los datos. Así el archivo queda igual al
# manual. Fechas y números van como valores nativos de Excel (no texto): con
# configuración regional Colombia se ven 23/07/2026 y $ 1.369, y las fórmulas
# se muestran con ';' (Excel las traduce solo; en el archivo van en inglés).
#
# Hoja RESUMEN:
#   filas 4-8  → un cliente por fila, en el orden de la plantilla (SLOTS).
#                Cada fila conserva los estilos propios de ese cliente.
#   filas 9+   → clientes creados en Bodega Storage SMU (no están en la
#                plantilla): se insertan dentro de Tabla2 copiando el formato
#                de la fila 8 y todo lo de abajo baja esas filas.
#   fila 11+   → detalle de alistamientos de Envios Market (una fila por
#                registro guardado); J5/M5 suman ese rango.
#
# Las tarifas (J..N) se escriben con los valores que calculó y guardó el
# portal. Quedan como fórmula del manual las que son exactamente la regla del
# portal (SMU_CONFIG en storage_smu.js, ver FORMULAS_PLANTILLA): si cambias
# una de esas tarifas allá, cambia también la fórmula en la plantilla.

require "zip"
require "nokogiri"

class StorageSmuExcelBuilder
  PLANTILLA = Rails.root.join("lib/templates/storage_smu_plantilla.xlsx").freeze
  NS        = { "x" => "http://schemas.openxmlformats.org/spreadsheetml/2006/main" }.freeze

  # Fila de la plantilla de cada cliente (mismo orden que el informe manual).
  SLOTS = { "pino_minino" => 4, "envios_market" => 5, "ambrosia" => 6, "pixi" => 7, "cahf" => 8 }.freeze

  POS_COL    = { "alistamientos" => "E", "estivas" => "F", "estantes" => "G", "extras" => "H", "m2" => "I" }.freeze
  TARIFA_COL = { "alistamientos" => "J", "estivas" => "K", "estantes" => "L", "extras" => "M", "impresiones" => "N" }.freeze

  # Tratamiento de IVA de cada fila en la plantilla (Pixie es la única con IVA adicional).
  IVA_PLANTILLA = { 7 => "adicional" }.freeze

  # Tarifas cuya fórmula de la plantilla es exactamente la regla del portal:
  # se deja la fórmula del manual y solo se actualiza el valor calculado.
  #   K4 Pinominino estivas = M2 × 280.000      L5 Envios Market estantes × 315.750
  #   J7 Pixie alistamientos por tramos          K7 Pixie estivas × 259.200   L7 estantes × 189.350
  #   J8 Cahf alistamientos por tramos           K8 Cahf estivas × 190.000   M8 extras (monto digitado)
  FORMULAS_PLANTILLA = %w[K4 L5 J7 K7 L7 J8 K8 M8].freeze

  # Detalle Envios Market (SMU_CONFIG.clientes.envios_market.detalle).
  TARIFA_CROSS = 2023
  TARIFA_TIPO  = { "SIMPLE" => 1369 }.freeze
  TARIFA_OTRO  = 2380   # Especial (la plantilla cobra 2380 a todo lo que no es Simple)
  DETALLE_INI  = 13     # primera fila de datos del detalle en la plantilla
  DETALLE_FIN  = 27     # última fila de datos del detalle en la plantilla
  ULTIMA_FILA_PLANTILLA = 8   # última fila de clientes de Tabla2 en la plantilla

  MESES = %w[ENERO FEBRERO MARZO ABRIL MAYO JUNIO JULIO AGOSTO SEPTIEMBRE OCTUBRE NOVIEMBRE DICIEMBRE].freeze
  EXCEL_EPOCH = Date.new(1899, 12, 30)

  # registros: filas de dashboard_storage_facturacion (con detalle_json y tarifas_json).
  # mes: "YYYY-MM". → { data:, filename: }
  def self.build(registros, mes)
    new(registros, mes).build
  end

  def initialize(registros, mes)
    @reg = Array(registros).index_by { |r| r["cliente_id"].to_s }
    @extra = Array(registros).reject { |r| SLOTS.key?(r["cliente_id"].to_s) }.sort_by { |r| r["cliente"].to_s.downcase }
    @mes = mes
  end

  def build
    partes = {}
    Zip::File.open(PLANTILLA.to_s) do |zip|
      zip.each { |e| partes[e.name] = e.get_input_stream.read unless e.directory? }
    end

    partes["xl/worksheets/sheet1.xml"] = hoja(partes["xl/worksheets/sheet1.xml"])
    ampliar_tabla!(partes) if @extra.any?
    quitar_calc_chain!(partes)

    io = Zip::OutputStream.write_buffer do |out|
      partes.each do |nombre, datos|
        out.put_next_entry(nombre)
        out.write(datos)
      end
    end
    { data: io.string, filename: nombre_archivo }
  end

  def nombre_archivo
    anio, m = @mes.split("-").map(&:to_i)
    "STORAGE SMU #{MESES[m - 1]} #{anio}.xlsx"
  end

  private

  # ── Hoja RESUMEN ────────────────────────────────────────────────────────
  def hoja(xml)
    @doc = Nokogiri::XML(xml)
    SLOTS.each { |id, fila| llenar_cliente(fila, @reg[id]) }
    ultima = llenar_detalle(detalle_envios)
    ultima = insertar_extras(ultima) if @extra.any?
    @doc.at_xpath("//x:dimension", NS)&.set_attribute("ref", "B2:S#{[ultima, 8].max}")
    @doc.to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XML)
  end

  def llenar_cliente(fila, r)
    unless r
      # Sin facturación guardada en el mes: la fila queda en cero, con su nombre.
      (%w[E F G H I J K L M N O P Q]).each { |col| numero(celda("#{col}#{fila}"), 0) }
      texto(celda("R#{fila}"), "SIN FACTURACIÓN GUARDADA")
      texto(celda("S#{fila}"), "")
      return
    end

    texto(celda("B#{fila}"), r["cliente"])
    texto(celda("C#{fila}"), r["kam"])
    texto(celda("D#{fila}"), r["ciudad"])
    POS_COL.each { |pos, col| numero(celda("#{col}#{fila}"), r[pos]) }
    # En Envios Market la posición "extras" del portal es el Cross (automático):
    # en el informe manual la posición EXTRAS va en 0 y el Cross solo aparece
    # en la tarifa (M5 = suma del detalle).
    numero(celda("H#{fila}"), 0) if fila == SLOTS["envios_market"] && parse_json(r["detalle_json"]).any?

    tarifas = parse_json(r["tarifas_json"]).index_by { |t| t["pos"].to_s }
    TARIFA_COL.each do |pos, col|
      ref   = "#{col}#{fila}"
      valor = tarifas.dig(pos, "valor").to_f
      if FORMULAS_PLANTILLA.include?(ref)
        cachear(celda(ref), valor)
      else
        numero(celda(ref), valor)
      end
    end

    iva_p = (r["iva_porcentaje"].presence || 19).to_i
    if r["iva_tratamiento"] == IVA_PLANTILLA.fetch(fila, "incluido") && iva_p == 19
      # Mismo tratamiento que en el manual: se dejan sus fórmulas tal cual.
      { "O" => r["subtotal"], "P" => r["iva"], "Q" => r["total"] }.each { |col, v| cachear(celda("#{col}#{fila}"), v) }
    else
      formulas_iva(fila, r, iva_p)
    end

    texto(celda("R#{fila}"), r["observacion"])
    texto(celda("S#{fila}"), { "incluido" => "IVA INCLUIDO", "adicional" => "IVA ADICIONAL" }[r["iva_tratamiento"]].to_s)
  end

  def formulas_iva(fila, r, iva_p)
    suma  ="+Tabla2[[#This Row],[IMPRESIONES]]+Tabla2[[#This Row],[ EXTRAS]]+Tabla2[[#This Row],[ESTANTE ]]+Tabla2[[#This Row],[ESTIBA]]+Tabla2[[#This Row],[ALISTAMIENTO]]"
    if r["iva_tratamiento"] == "adicional"
      # Como Pixie en la plantilla: subtotal = suma de tarifas, total = subtotal + IVA.
      formula(celda("O#{fila}"), suma, r["subtotal"])
      formula(celda("P#{fila}"), "+Tabla2[[#This Row],[SUBTOTAL]]*#{iva_p}%", r["iva"])
      formula(celda("Q#{fila}"), "+Tabla2[[#This Row],[IVA ]]+Tabla2[[#This Row],[SUBTOTAL]]", r["total"])
    else
      # IVA incluido: total = suma de tarifas, subtotal = total / 1,19.
      formula(celda("O#{fila}"), "+(Tabla2[[#This Row],[TOTAL]]*100)/#{100 + iva_p}", r["subtotal"])
      formula(celda("P#{fila}"), "+Tabla2[[#This Row],[SUBTOTAL]]*#{iva_p}%", r["iva"])
      formula(celda("Q#{fila}"), suma, r["total"])
    end
  end

  # Clientes fuera de la plantilla: filas 9.. dentro de Tabla2. Lo que estaba
  # de la fila 9 hacia abajo (detalle de Envios Market) baja @extra.size filas,
  # con sus fórmulas y celdas combinadas.
  def insertar_extras(ultima)
    n = @extra.size
    @doc.xpath("//x:sheetData/x:row", NS).select { |row| row["r"].to_i > ULTIMA_FILA_PLANTILLA }.each do |row|
      nr = row["r"].to_i + n
      row["r"] = nr.to_s
      row.xpath("x:c", NS).each { |c| c["r"] = c["r"].sub(/\d+\z/, nr.to_s) }
    end
    @doc.xpath("//x:sheetData/x:row/x:c/x:f", NS).each { |f| f.content = desplazar(f.content, n) }
    @doc.xpath("//x:mergeCell", NS).each { |m| m["ref"] = desplazar(m["ref"], n) }

    molde = fila_xml(ULTIMA_FILA_PLANTILLA)
    ancla = molde
    @extra.each_with_index do |r, i|
      fila = ULTIMA_FILA_PLANTILLA + 1 + i
      row = molde.dup
      row["r"] = fila.to_s
      row.xpath("x:c", NS).each { |c| c["r"] = c["r"].sub(/\d+\z/, fila.to_s) }
      ancla.add_next_sibling(row)
      ancla = row
      llenar_cliente(fila, r)
    end
    ultima + n
  end

  # Tabla2 y el filtro del detalle (definedName) crecen con las filas nuevas.
  def ampliar_tabla!(partes)
    n = @extra.size
    tabla = partes.keys.find { |k| k.start_with?("xl/tables/") && partes[k].include?('name="Tabla2"') }
    partes[tabla] = partes[tabla].sub(/ref="B3:S#{ULTIMA_FILA_PLANTILLA}"/, %(ref="B3:S#{ULTIMA_FILA_PLANTILLA + n}")) if tabla
    partes["xl/workbook.xml"] = partes["xl/workbook.xml"].gsub(%r{(<definedName[^>]*>)([^<]*)(</definedName>)}) do
      "#{$1}#{desplazar($2, n)}#{$3}"
    end
  end

  # Corre n filas las referencias A1 que apuntan debajo de la tabla original
  # (D13, $B$11, I13:I30…). Las referencias estructuradas (Tabla2[[#This Row],…])
  # no llevan número de fila y no se tocan.
  def desplazar(txt, n)
    txt.gsub(/(?<![A-Za-z0-9_])(\$?[A-Z]{1,3}\$?)(\d+)(?![\d(])/) do
      fila = $2.to_i
      fila > ULTIMA_FILA_PLANTILLA ? "#{$1}#{fila + n}" : $&
    end
  end

  def detalle_envios
    parse_json(@reg["envios_market"]&.dig("detalle_json"))
  end

  # Reemplaza las filas 13-27 de la plantilla por una fila por registro.
  # Cada fila copia el formato de la misma posición en la plantilla (el
  # manual tiene pequeñas variaciones fila a fila); la última siempre toma la
  # fila 27 (borde inferior grueso) y, pasadas las 15, se repite la fila 26.
  # Devuelve la última fila usada.
  def llenar_detalle(filas)
    molde = (DETALLE_INI..DETALLE_FIN).to_h { |n| [n, fila_xml(n)] }

    if filas.empty?
      # Sin detalle: se quita el bloque "Envios market" y J5/M5 quedan en valor.
      molde.each_value(&:remove)
      [10, 11, 12].each { |n| fila_xml(n)&.remove }
      @doc.xpath("//x:mergeCell", NS).each { |m| m.remove if m["ref"] =~ /\A[B-I]1[12]:/ }
      actualizar_conteo_merges
      return 9
    end

    # Se clona mientras los moldes siguen dentro del documento: si se sacan
    # antes, Nokogiri pierde el namespace de x14ac:dyDescent y Excel pide
    # "reparar" el archivo.
    ultima = DETALLE_INI + filas.size - 1
    ancla  = fila_xml(DETALLE_INI - 1)
    nuevas = filas.each_index.map do |i|
      base = if i == filas.size - 1           then molde[DETALLE_FIN]
             elsif DETALLE_INI + i < DETALLE_FIN then molde[DETALLE_INI + i]
             else                                    molde[DETALLE_FIN - 1]
             end
      n   = DETALLE_INI + i
      row = base.dup
      row["r"] = n.to_s
      row.xpath("x:c", NS).each { |c| c["r"] = c["r"].sub(/\d+\z/, n.to_s) }
      row
    end
    molde.each_value(&:remove)
    nuevas.reverse_each { |row| ancla.add_next_sibling(row) }

    filas.each_with_index do |d, i|
      n = DETALLE_INI + i

      fecha(celda("B#{n}"), d["recibido"])
      fecha(celda("C#{n}"), d["salida"])
      dias = d["dias"].to_s.strip
      dias.match?(/\A\d+\z/) ? numero(celda("D#{n}"), dias.to_i) : texto(celda("D#{n}"), dias)
      texto(celda("E#{n}"), d["piloto"])
      texto(celda("F#{n}"), d["tipo"])
      texto(celda("G#{n}"), d["descripcion"])
      formula(celda("H#{n}"), "+D#{n}*#{TARIFA_CROSS}", dias.to_i * TARIFA_CROSS)
      formula(celda("I#{n}"), %(IFERROR(IF(F#{n}="SIMPLE",#{TARIFA_TIPO["SIMPLE"]},#{TARIFA_OTRO}),"REVISAR")),
              TARIFA_TIPO.fetch(d["tipo"].to_s.upcase, TARIFA_OTRO))
    end

    if @reg["envios_market"]
      formula(celda("J5"), "SUM(I#{DETALLE_INI}:I#{ultima})", celda_valor("J5"))
      formula(celda("M5"), "SUM(H#{DETALLE_INI}:H#{ultima})", celda_valor("M5"))
    end
    ultima
  end

  # ── Celdas ──────────────────────────────────────────────────────────────
  def fila_xml(n) = @doc.at_xpath("//x:sheetData/x:row[@r='#{n}']", NS)

  def celda(ref)
    @doc.at_xpath("//x:sheetData/x:row/x:c[@r='#{ref}']", NS) or raise "Celda #{ref} no existe en la plantilla"
  end

  def celda_valor(ref) = celda(ref).at_xpath("x:v", NS)&.text.to_f

  def limpiar(c)
    c.children.remove
    c.remove_attribute("t")
    c
  end

  def numero(c, v)
    limpiar(c).add_child(nodo("v", fmt(v)))
  end

  def texto(c, s)
    limpiar(c)
    return if s.to_s.empty?
    c["t"] = "inlineStr"
    is = nodo("is")
    t  = nodo("t", s.to_s)
    t["xml:space"] = "preserve"
    is.add_child(t)
    c.add_child(is)
  end

  # Deja la fórmula de la plantilla y solo actualiza el valor calculado.
  def cachear(c, cache)
    v = c.at_xpath("x:v", NS) || c.add_child(nodo("v"))
    v.content = fmt(cache)
  end

  def formula(c, f, cache)
    limpiar(c)
    c.add_child(nodo("f", f))
    c.add_child(nodo("v", fmt(cache)))
  end

  # "DD/MM/AAAA" → número de serie de Excel (el estilo de la plantilla es
  # fecha corta: en Colombia se ve 23/07/2026).
  def fecha(c, txt)
    m = /\A(\d{1,2})\/(\d{1,2})\/(\d{4})\z/.match(txt.to_s.strip)
    d = m && (Date.new(m[3].to_i, m[2].to_i, m[1].to_i) rescue nil)
    d ? numero(c, (d - EXCEL_EPOCH).to_i) : texto(c, txt)
  end

  def nodo(nombre, contenido = nil)
    n = Nokogiri::XML::Node.new(nombre, @doc)
    n.content = contenido unless contenido.nil?
    n
  end

  def fmt(v)
    f = v.to_f
    f == f.round ? f.round.to_s : f.to_s
  end

  def actualizar_conteo_merges
    mc = @doc.at_xpath("//x:mergeCells", NS)
    mc["count"] = mc.xpath("x:mergeCell", NS).size.to_s if mc
  end

  def parse_json(s)
    v = JSON.parse(s.to_s.presence || "[]")
    v.is_a?(Array) ? v : []
  rescue JSON::ParserError
    []
  end

  # calcChain.xml apunta a celdas de la plantilla: se borra y se pide a Excel
  # que recalcule todo al abrir.
  def quitar_calc_chain!(partes)
    partes.delete("xl/calcChain.xml")
    partes["[Content_Types].xml"] = partes["[Content_Types].xml"].sub(%r{<Override PartName="/xl/calcChain.xml"[^>]*/>}, "")
    partes["xl/_rels/workbook.xml.rels"] = partes["xl/_rels/workbook.xml.rels"].sub(%r{<Relationship [^>]*Target="calcChain.xml"/>}, "")
    wb = partes["xl/workbook.xml"]
    partes["xl/workbook.xml"] = wb.include?("<calcPr") ? wb.sub(/<calcPr(?![^>]*fullCalcOnLoad)/, '<calcPr fullCalcOnLoad="1"') : wb
  end
end
