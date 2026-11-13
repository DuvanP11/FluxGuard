# app/services/saldos_picash_plantilla.rb
# Lectura de la plantilla oficial de Confirmaciones de Saldos Picash
# (lib/templates/saldos_picash_plantilla.xlsx = "SALDOS-01-31 AGOSTO.xlsx" tal cual).
#
# El libro pesa 30 MB (180 MB descomprimido): trae Power Query, queryTables, un
# vínculo externo y 19 tablas dinámicas. caxlsx/openpyxl no lo conservan, así que
# se lee (y SaldosPicashExcelBuilder lo escribe) editando el paquete OOXML directo.
#
# De aquí salen, sin nada fijo en el código:
#   * Tabla1 (hoja HOMOLOGACIÓN) para el BUSCARV de RESULTADO y la reclasificación.
#   * La definición de las tablas dinámicas vigentes (las de la caché BASE!A1:T…):
#     campos de fila, filtros por elementos ocultos, contraídos, orden por valor.
#     Los resúmenes del portal usan esas mismas definiciones.
#
# Se memoiza por proceso (parsear sharedStrings de 15 MB tarda unos segundos).
# Escrito compatible con Ruby 2.6 para poder probarlo fuera de la app.

require "set"
require "zip"
require "nokogiri"

class SaldosPicashPlantilla
  NS_MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main".freeze
  VACIO   = "(en blanco)".freeze

  # Campo de una tabla dinámica, en forma compacta (los campos NAME/USER_ID traen ~25.000 elementos):
  #   valores: valores de los elementos en el orden del XML (sin repetir)
  #   ocultos / contraidos: Set de valores con h="1" / sd="0"
  CampoPivot = Struct.new(:indice, :nombre, :valores, :ocultos, :contraidos, :sort, :eje, :por_valor) do
    def conocidos
      @conocidos ||= valores.to_set
    end

    def visibles(valores_datos)
      filtro = !ocultos.empty?
      valores_datos.select { |v| conocidos.include?(v) ? !ocultos.include?(v) : !filtro }.to_set
    end

    def posiciones
      @posiciones ||= begin
        h = {}
        valores.each_with_index { |v, k| h[v] = k }
        h
      end
    end

    def expandido?(v)
      conocidos.include?(v) ? !contraidos.include?(v) : sd_por_defecto
    end

    def sd_por_defecto
      return true if valores.empty?
      contraidos.size * 2 < valores.size
    end
  end

  DefPivot = Struct.new(:parte, :nombre, :hoja, :parte_hoja, :cache_parte, :ubicacion,
                        :campos, :filas, :paginas, :dato_campo, :dato_nombre, :xml) do
    def celda_inicio
      m = ubicacion.split(":").first.match(/\A([A-Z]+)(\d+)\z/)
      [m[1], m[2].to_i]
    end
  end

  class << self
    def ruta
      Rails.root.join("lib/templates/saldos_picash_plantilla.xlsx").to_s
    end

    def instancia
      @mutex ||= Mutex.new
      @mutex.synchronize { @instancia ||= new(ruta) }
    end

    # ── utilidades XML ──────────────────────────────────────────────
    def unescape(s)
      s = s.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", '"').gsub("&apos;", "'")
           .gsub("&#9;", "\t").gsub("&#10;", "\n").gsub("&#13;", "\r").gsub("&amp;", "&")
      s.gsub(/_x([0-9A-Fa-f]{4})_/) { [$1.to_i(16)].pack("U") }
    end

    def col_a_num(col)
      col.each_char.inject(0) { |n, ch| n * 26 + ch.ord - 64 }
    end

    def num_a_col(n)
      s = +""
      while n > 0
        n, r = (n - 1).divmod(26)
        s.prepend((65 + r).chr)
      end
      s
    end

    def resolver(base, target)
      return target.sub(%r{\A/}, "") if target.start_with?("/")
      partes = File.dirname(base).split("/") + target.split("/")
      out = []
      partes.each { |p| p == ".." ? out.pop : (out << p unless p == "." || p.empty?) }
      out.join("/")
    end

    # Elementos compartidos de cada campo de una caché: [nombres, [valores | nil], hoja_origen]
    def cache_items(xml)
      nombres = []
      items   = []
      xml.scan(%r{<cacheField\b(.*?)(?:/>|>(.*?)</cacheField>)}m) do |attrs, cuerpo|
        nombres << unescape(attrs[/name="([^"]*)"/, 1])
        si = (cuerpo || "").match(%r{<sharedItems\b[^>]*?(?:/>|>(.*?)</sharedItems>)}m)
        if si && si[1]
          vals = si[1].scan(%r{<(s|n|b|e|d|m)\b([^>]*?)/?>}).map do |t, a|
            v = a[/v="([^"]*)"/, 1]
            v = unescape(v) if v
            t == "n" ? v.to_f : (t == "m" ? nil : v)
          end
          items << vals
        else
          items << nil
        end
      end
      [nombres, items, xml[/<worksheetSource\b[^>]*sheet="([^"]*)"/, 1].to_s]
    end
  end

  attr_reader :ruta

  def initialize(ruta)
    @ruta = ruta
    @cache = {}
  end

  def leer(parte)
    Zip::File.open(@ruta) { |z| return leer_de(z, parte) }
  end

  def leer_de(z, parte)
    e = z.find_entry(parte)
    e ? e.get_input_stream.read.force_encoding("UTF-8") : nil
  end

  def rels(z, parte)
    ruta_rels = File.join(File.dirname(parte), "_rels", File.basename(parte) + ".rels")
    xml = leer_de(z, ruta_rels)
    return {} unless xml
    xml.scan(/<Relationship\b[^>]*>/).each_with_object({}) do |r, h|
      id     = r[/Id="([^"]*)"/, 1]
      tipo   = r[/Type="([^"]*)"/, 1].split("/").last
      target = self.class.unescape(r[/Target="([^"]*)"/, 1])
      modo   = r[/TargetMode="([^"]*)"/, 1]
      h[id] = [tipo, modo == "External" ? target : self.class.resolver(parte, target), modo]
    end
  end

  # [{nombre:, parte:, estado:}] en el orden del libro
  def hojas
    @cache[:hojas] ||= Zip::File.open(@ruta) do |z|
      wb = leer_de(z, "xl/workbook.xml")
      r  = rels(z, "xl/workbook.xml")
      wb.scan(/<sheet\b[^>]*>/).map do |s|
        rid = s[/r:id="([^"]*)"/, 1]
        { nombre: self.class.unescape(s[/name="([^"]*)"/, 1]), parte: r[rid][1],
          estado: s[/state="([^"]*)"/, 1] || "visible" }
      end
    end
  end

  # Cadenas compartidas por índice. Solo se guardan las pedidas (la tabla completa son ~15 MB
  # y cientos de miles de objetos que no hacen falta en memoria).
  def shared_strings_en(indices)
    buscados = indices.to_set
    out = {}
    return out if buscados.empty?
    Zip::File.open(@ruta) do |z|
      reader = Nokogiri::XML::Reader(z.find_entry("xl/sharedStrings.xml").get_input_stream)
      k = -1
      actual = nil
      en_t = false
      reader.each do |n|
        case n.node_type
        when Nokogiri::XML::Reader::TYPE_ELEMENT
          if n.local_name == "si"
            k += 1
            actual = buscados.include?(k) ? +"" : nil
            out[k] = actual if actual && n.empty_element?
          end
          en_t = n.local_name == "t" && !n.empty_element?
        when Nokogiri::XML::Reader::TYPE_END_ELEMENT
          if n.local_name == "si"
            out[k] = actual if actual
            actual = nil
          elsif n.local_name == "t"
            en_t = false
          end
        when Nokogiri::XML::Reader::TYPE_TEXT, Nokogiri::XML::Reader::TYPE_SIGNIFICANT_WHITESPACE, Nokogiri::XML::Reader::TYPE_CDATA
          actual << n.value if en_t && actual
        end
        break if out.size == buscados.size && actual.nil?
      end
    end
    out
  end

  # Filas de una tabla estructurada (ListObject): [encabezados, [[v1, v2, …], …]]
  # Valores: String, Float o nil (celda vacía). Texto vacío = "".
  def tabla(nombre)
    @cache[[:tabla, nombre]] ||= Zip::File.open(@ruta) do |z|
      encontrada = nil
      hojas.each do |h|
        rels(z, h[:parte]).each_value do |tipo, tgt, _|
          next unless tipo == "table"
          t = leer_de(z, tgt)
          next unless t[/\bname="([^"]*)"/, 1] == nombre || t[/displayName="([^"]*)"/, 1] == nombre
          encontrada = [h, t[/\bref="([^"]*)"/, 1]]
        end
        break if encontrada
      end
      raise "No se encontró la tabla #{nombre} en la plantilla" unless encontrada
      h, ref = encontrada
      c1, r1, c2, r2 = ref.match(/\A([A-Z]+)(\d+):([A-Z]+)(\d+)\z/).captures
      cols = (self.class.col_a_num(c1)..self.class.col_a_num(c2)).map { |i| self.class.num_a_col(i) }
      filas = Hash.new { |hh, k| hh[k] = {} }
      crudas = []
      xml = leer_de(z, h[:parte])
      xml.scan(%r{<c r="([A-Z]+)(\d+)"([^>]*?)(?:/>|>(.*?)</c>)}m) do |col, fila, attrs, cuerpo|
        f = fila.to_i
        next unless f >= r1.to_i && f <= r2.to_i && cols.include?(col)
        crudas << [f, col, attrs, cuerpo]
      end
      idx = crudas.select { |_, _, a, c| (a[/\bt="([^"]*)"/, 1] == "s") && c.to_s[%r{<v>(\d+)</v>}, 1] }
                  .map { |_, _, _, c| c[%r{<v>(\d+)</v>}, 1].to_i }
      @ss_parcial = shared_strings_en(idx)
      crudas.each { |f, col, attrs, cuerpo| filas[f][col] = valor_celda(attrs, cuerpo) }
      datos = (r1.to_i..r2.to_i).map { |f| cols.map { |c| filas[f][c] } }
      [datos.first, datos.drop(1)]
    end
  end

  def valor_celda(attrs, cuerpo)
    t = attrs[/\bt="([^"]*)"/, 1] || "n"
    if t == "inlineStr"
      return (cuerpo || "").scan(%r{<t[^>]*>(.*?)</t>}m).flatten.map { |x| self.class.unescape(x) }.join
    end
    v = (cuerpo || "")[%r{<v>(.*?)</v>}m, 1]
    v = "" if v.nil? && (cuerpo || "").include?("<v/>")
    return nil if v.nil?
    case t
    when "s" then @ss_parcial.fetch(v.to_i)
    when "str", "e" then self.class.unescape(v)
    when "b" then v == "1"
    else v.to_f
    end
  end

  # Tablas dinámicas vigentes (caché con origen BASE!A1:T…), leídas de su XML (ver cabecera).
  # Las heredadas (GUATEMALA, BRASIL, TD *) no se leen: el Excel las copia tal cual.
  def pivots
    @cache[:pivots] ||= Zip::File.open(@ruta) do |z|
      lista = []
      shared_por_cache = {}
      hojas.each do |h|
        rels(z, h[:parte]).each_value do |tipo, tgt, _|
          next unless tipo == "pivotTable"
          xml_rels = rels(z, tgt)
          cache_parte = xml_rels.values.find { |ty, _, _| ty == "pivotCacheDefinition" }[1]
          next unless caches_base.include?(cache_parte)
          xml = leer_de(z, tgt)
          nombres, shared = (shared_por_cache[cache_parte] ||= self.class.cache_items(leer_de(z, cache_parte)))
          bloque = xml[%r{<pivotFields\b[^>]*>(.*)</pivotFields>}m, 1]
          campos = []
          bloque.scan(%r{<pivotField\b([^>]*?)(?:/>|>(.*?)</pivotField>)}m).each_with_index do |(attrs, cuerpo), i|
            cuerpo ||= ""
            valores = []
            vistos = {}
            ocultos = Set.new
            contraidos = Set.new
            cuerpo.scan(/<item\b([^>]*)\/>/) do |(a)|
              next if a =~ /\bt="/
              v = shared[i] ? shared[i][a[/\bx="(\d+)"/, 1].to_i] : nil
              next if vistos.key?(v)
              vistos[v] = true
              valores << v
              ocultos << v if a.include?('h="1"')
              contraidos << v if a.include?('sd="0"')
            end
            campos << CampoPivot.new(i, nombres[i], valores, ocultos, contraidos, attrs[/sortType="(\w+)"/, 1],
                                     attrs[/axis="(\w+)"/, 1], cuerpo.include?("<autoSortScope"))
          end
          filas_xml = xml[%r{<rowFields\b.*?</rowFields>}m].to_s
          filas     = filas_xml.scan(/<field x="(-?\d+)"\/>/).flatten.map(&:to_i)
          paginas   = xml.scan(/<pageField fld="(\d+)"/).flatten.map(&:to_i)
          dm        = xml.match(/<dataField name="([^"]*)" fld="(\d+)"/)
          lista << DefPivot.new(tgt, self.class.unescape(xml[/\bname="([^"]*)"/, 1]), h[:nombre], h[:parte], cache_parte,
                                xml[/<location ref="([^"]*)"/, 1], campos, filas, paginas, dm[2].to_i,
                                self.class.unescape(dm[1]), xml)
        end
      end
      lista
    end
  end

  # Partes de caché cuyo origen es BASE!A1:T… (las vigentes; las heredadas no se tocan).
  def caches_base(hoja_base = "BASE")
    @cache[:caches_base] ||= Zip::File.open(@ruta) do |z|
      z.entries.map(&:name).grep(%r{\Axl/pivotCache/pivotCacheDefinition\d+\.xml\z}).select do |parte|
        x = leer_de(z, parte)
        m = x.match(/<worksheetSource ref="([^"]*)" sheet="([^"]*)"/)
        m && m[2] == hoja_base && m[1].start_with?("A1:T")
      end
    end
  end

  # Tablas dinámicas vigentes agrupadas por hoja, en el orden del libro.
  def pivots_vigentes
    pivots
  end
end
