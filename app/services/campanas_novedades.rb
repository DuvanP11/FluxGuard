# app/services/campanas_novedades.rb
# Novedades de pago del submódulo Pilotos Ganadores (Campañas Activas).
#
# Es la lista que llena a mano quien revisa las campañas: pilotos a los que se
# les pagó una campaña que no debieron ganar. El front la cruza contra los pagos
# consultados (driver_id + id de campaña) y arma la estadística de pagado bien
# vs no debió pagarse, y la tendencia mes a mes.
#
# HISTÓRICO: solo se inserta. No hay borrado ni edición a propósito (lo pidió
# el negocio: "no debe eliminarse de los registros"). Una corrección es un
# registro nuevo.
#
# Degrada con gracia: si la tabla todavía no existe
# (db/clickhouse/dashboard_campanas_novedades.sql), `historial` devuelve nil y
# el submódulo sigue funcionando sin novedades.

module CampanasNovedades
  TABLA      = "picapmongoprod.dashboard_campanas_novedades".freeze
  MAX_LOTE   = 2000     # filas por envío; una lista mensual real son decenas
  MAX_OBS    = 2000

  ID_RE    = /\A[a-fA-F0-9]{24}\z/
  MES_RE   = /\A\d{4}-(0[1-9]|1[0-2])\z/
  FECHA_RE = /\A\d{4}-\d{2}-\d{2}\z/

  # Valida y normaliza un lote. Devuelve [filas_ok, errores] donde errores es
  # [{fila: n (1-based), error: "..."}]. Si hay UN error no se inserta nada:
  # una lista a medio cargar es peor que ninguna, porque no se sabe qué quedó.
  def self.validar(registros)
    filas, errores = [], []
    Array(registros).each_with_index do |r, i|
      r = r.to_h.transform_keys(&:to_s)
      n = i + 1
      mes    = r["mes_revision"].to_s.strip
      drv    = r["driver_id"].to_s.strip
      camp   = r["id_campana"].to_s.strip
      fecha  = r["fecha_pago"].to_s.strip
      valor  = numero(r["valor_pagado"])

      err = if    mes   !~ MES_RE              then "mes de revisión inválido (YYYY-MM)"
            elsif drv   !~ ID_RE               then "ID piloto inválido (hex de 24 caracteres)"
            elsif camp.empty? || camp.size > 64 then "ID campaña vacío o inválido"
            elsif fecha !~ FECHA_RE || !fecha_valida?(fecha) then "fecha del pago inválida"
            elsif valor.nil? || valor <= 0     then "valor pagado debe ser un número mayor a 0"
            end
      if err
        errores << { fila: n, error: err }
        next
      end

      filas << {
        mes_revision:   mes,
        driver_id:      drv.downcase,
        nombre_piloto:  r["nombre_piloto"].to_s.strip[0, 200],
        id_campana:     camp,
        nombre_campana: r["nombre_campana"].to_s.strip[0, 300],
        moneda:         r["moneda"].to_s.strip.upcase[0, 8],
        valor_pagado:   valor.round(2),
        fecha_pago:     fecha,
        observaciones:  r["observaciones"].to_s.strip[0, MAX_OBS],
      }
    end
    [filas, errores]
  end

  def self.registrar(filas, usuario:)
    return 0 if filas.empty?
    values = filas.map do |f|
      "('#{esc(f[:mes_revision])}', '#{esc(f[:driver_id])}', '#{esc(f[:nombre_piloto])}', " \
      "'#{esc(f[:id_campana])}', '#{esc(f[:nombre_campana])}', '#{esc(f[:moneda])}', " \
      "#{f[:valor_pagado].to_f}, toDate('#{esc(f[:fecha_pago])}'), '#{esc(f[:observaciones])}', " \
      "'#{esc(usuario)}', now())"
    end
    ClickhouseClient.query(<<~SQL)
      INSERT INTO #{TABLA}
        (mes_revision, driver_id, nombre_piloto, id_campana, nombre_campana, moneda,
         valor_pagado, fecha_pago, observaciones, usuario, registrado_en)
      VALUES
        #{values.join(",\n  ")}
    SQL
    filas.size
  end

  # Todo el histórico (es chico: una lista por mes). NIL si la tabla no está,
  # para que el front distinga "nadie cargó nada" de "falta correr el DDL".
  def self.historial
    ClickhouseClient.query(<<~SQL)
      SELECT toString(id)                                        AS id,
             mes_revision,
             driver_id,
             nombre_piloto,
             id_campana,
             nombre_campana,
             moneda,
             valor_pagado,
             toString(fecha_pago)                                AS fecha_pago,
             observaciones,
             usuario,
             formatDateTime(registrado_en, '%Y-%m-%d %H:%i:%S')  AS registrado_en
      FROM #{TABLA}
      ORDER BY mes_revision DESC, registrado_en DESC
      LIMIT 200000
    SQL
  rescue => e
    Rails.logger.warn("[CampanasNovedades] historial no disponible: #{e.class}: #{e.message}")
    nil
  end

  def self.numero(v)
    return v.to_f if v.is_a?(Numeric)
    s = v.to_s.strip.gsub(/[^\d,.\-]/, "")
    return nil if s.empty?
    # Llega tipeado o pegado de Excel: "1.234.567", "1.234.567,89",
    # "1,234,567.89", "500.000", "12,5". Con los dos separadores, el último es
    # el decimal. Con uno solo, seguido de exactamente 3 dígitos es de miles
    # (los montos son COP casi siempre: "500.000" son quinientos mil).
    if s.include?(".") && s.include?(",")
      dec = s.rindex(".") > s.rindex(",") ? "." : ","
      s = s.delete(dec == "." ? "," : ".").tr(",", ".")
    elsif (sep = [".", ","].find { |c| s.include?(c) })
      partes = s.split(sep, -1)
      s = partes.size > 2 || partes.last.size == 3 ? partes.join : partes.join(".")
    end
    Float(s)
  rescue ArgumentError
    nil
  end

  def self.fecha_valida?(s)
    Date.strptime(s, "%Y-%m-%d")
    true
  rescue ArgumentError
    false
  end

  def self.esc(v) = ::Revisiones::Resumen.esc(v)
end
