# app/services/bodega_smu/clientes.rb
# Clientes de Storage SMU creados desde Bodega Storage SMU (➕ Agregar cliente)
# → picapmongoprod.dashboard_storage_clientes.
#
# Solo guarda y valida la configuración (datos + tarifas). Las tarifas se
# aplican en el navegador (storage_smu.js: _smuClientesDelMes + _smuCalcular),
# igual que las de los clientes que están en SMU_CONFIG.
module BodegaSmu
  module Clientes
    TABLA = "picapmongoprod.dashboard_storage_clientes".freeze
    DDL   = File.read(Rails.root.join("db/clickhouse/dashboard_storage_clientes.sql")).freeze
    ID    = /\Ac_[a-z0-9_]{1,36}\z/.freeze
    # Reglas que admite cada posición: alistamientos por rangos o con detalle
    # por paquete; estibas y estantes por negociación; extras en COP o el
    # Cross del detalle.
    REGLAS_POR_POS = Hash.new(%w[negociacion tramos]).merge(
      "alistamientos" => %w[tramos detalle_alistamientos],
      "estivas"       => %w[negociacion],
      "estantes"      => %w[negociacion],
      "extras"        => %w[monto detalle_cross],
    ).freeze
    TIPOS_ALIST = %w[Simple Especial].freeze
    MAX_FILAS = 10
    MAX_VALOR = 1e10

    module_function

    # Todas las versiones (incluidas las eliminadas: el navegador resuelve la
    # vigente para cada mes).
    def todas
      filas = ClickhouseClient.query(<<~SQL)
        SELECT cliente_id, formatDateTime(desde, '%Y-%m') AS desde_mes, nombre, kam, ciudad,
               iva_tratamiento, conceptos_json, eliminado, usuario,
               formatDateTime(actualizado_en, '%Y-%m-%d %H:%i') AS actualizado_txt
        FROM #{TABLA} FINAL
        ORDER BY cliente_id, desde
      SQL
      filas.map do |f|
        conceptos = begin
          JSON.parse(f["conceptos_json"].to_s.presence || "[]")
        rescue JSON::ParserError
          []
        end
        f.except("conceptos_json").merge("conceptos" => conceptos)
      end
    rescue => e
      raise unless BodegaSmu.tabla_inexistente?(e)
      []
    end

    def escribir!(v)
      asegurar_tabla!
      esc = ->(s) { BodegaSmu.esc(s) }
      ClickhouseClient.query(<<~SQL)
        INSERT INTO #{TABLA}
          (cliente_id, desde, nombre, kam, ciudad, iva_tratamiento, conceptos_json, eliminado, usuario, actualizado_en)
        VALUES
          ('#{esc.(v[:cliente_id])}', toDate('#{v[:desde]}-01'), '#{esc.(v[:nombre])}', '#{esc.(v[:kam])}',
           '#{esc.(v[:ciudad])}', '#{esc.(v[:iva_tratamiento])}', '#{esc.(v[:conceptos].to_json)}',
           #{v[:eliminado] ? 1 : 0}, '#{esc.(v[:usuario])}', now64(3))
      SQL
    end

    def asegurar_tabla!
      ClickhouseClient.query(DDL.gsub(/^--.*$/, ""))
    rescue => e
      Rails.logger.warn("[BodegaSmu::Clientes asegurar_tabla!] no se pudo CREATE (puede ya existir): #{e.message}")
    end

    # 'Distribuidora Ñandú S.A.S' → 'c_distribuidora_nandu_s_a_s' (único).
    def nuevo_id(nombre, existentes)
      base = nombre.to_s.unicode_normalize(:nfkd).encode("ASCII", undef: :replace, replace: "")
                   .downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")[0, 30]
      base = "cliente" if base.empty?
      id = "c_#{base}"
      n = 2
      while existentes.include?(id)
        id = "c_#{base}_#{n}"
        n += 1
      end
      id
    end

    # conceptos del navegador → lista normalizada, o String con el error.
    def normalizar_conceptos(lista)
      return "Tarifas inválidas" unless lista.is_a?(Array) && lista.size <= BodegaSmu::POSICIONES.size

      vistos = []
      lista.map do |c|
        return "Tarifas inválidas" unless c.is_a?(Hash)
        pos   = c["pos"].to_s
        regla = c["regla"].to_s.presence
        return "Posición inválida: #{pos}" unless BodegaSmu::POSICIONES.include?(pos) && !vistos.include?(pos)
        vistos << pos
        return "#{pos.capitalize}: forma de cobro inválida" if regla && !REGLAS_POR_POS[pos].include?(regla)

        out = { "pos" => pos }
        out["regla"] = regla if regla
        case regla
        when "negociacion"
          ops = c["opciones"]
          return "#{pos.capitalize}: agrega al menos una negociación" unless ops.is_a?(Array) && ops.any? && ops.size <= MAX_FILAS
          out["opciones"] = ops.map do |o|
            cant = numero(o.is_a?(Hash) && o["cantidad"])
            tar  = numero(o.is_a?(Hash) && o["tarifa"])
            return "#{pos.capitalize}: cantidad o tarifa inválida" unless cant&.positive? && cant <= 1e6 && tar && tar >= 0 && tar <= MAX_VALOR
            { "cantidad" => cant, "tarifa" => tar }
          end
          return "#{pos.capitalize}: hay negociaciones repetidas" if out["opciones"].map { |o| o["cantidad"] }.uniq.size < out["opciones"].size
        when "detalle_alistamientos"
          tipos = c["tarifasTipo"].is_a?(Hash) ? c["tarifasTipo"] : {}
          return "Detalle de alistamientos: tipo inválido" unless (tipos.keys - TIPOS_ALIST).empty?
          out["tarifasTipo"] = tipos.to_h do |t, v|
            n = numero(v)
            return "Detalle de alistamientos: tarifa #{t} inválida" unless n && n >= 0 && n <= MAX_VALOR
            [t, n]
          end
          return "Detalle de alistamientos: escribe la tarifa de al menos un tipo" if out["tarifasTipo"].empty?
          cross = c["tarifaCross"].nil? ? 0 : numero(c["tarifaCross"])
          return "Detalle de alistamientos: Cross por día inválido" unless cross && cross >= 0 && cross <= MAX_VALOR
          out["tarifaCross"] = cross if cross.positive?
        when "tramos"
          trs = c["tramos"]
          return "#{pos.capitalize}: agrega al menos un rango" unless trs.is_a?(Array) && trs.any? && trs.size <= MAX_FILAS
          prev = 0
          out["tramos"] = trs.each_with_index.map do |t, i|
            ultimo = i == trs.size - 1
            hasta  = t.is_a?(Hash) && t["hasta"].to_s.strip.presence ? numero(t["hasta"]) : nil
            tar    = numero(t.is_a?(Hash) && t["tarifa"])
            return "#{pos.capitalize}: tarifa inválida en el rango #{i + 1}" unless tar && tar >= 0 && tar <= MAX_VALOR
            return "#{pos.capitalize}: solo el último rango puede quedar abierto (\"en adelante\")" if hasta.nil? && !ultimo
            if hasta
              return "#{pos.capitalize}: los rangos deben ser números enteros crecientes" unless hasta == hasta.round && hasta > prev
              prev = hasta
            end
            { "hasta" => hasta&.to_i, "tarifa" => tar }
          end
        end
        out
      end.then do |lista_ok|
        # El Cross solo existe si el detalle de alistamientos tiene tarifa por día.
        al = lista_ok.find { |c| c["pos"] == "alistamientos" }
        cross = lista_ok.any? { |c| c["regla"] == "detalle_cross" }
        if cross && !(al && al["regla"] == "detalle_alistamientos" && al["tarifaCross"])
          return "Extras: el Cross requiere el detalle de alistamientos con tarifa por día"
        end
        lista_ok
      end
    end

    def numero(v)
      return nil if v.nil? || v == false
      f = Float(v.to_s, exception: false)
      f&.finite? ? f.round(4) : nil
    end
  end
end
