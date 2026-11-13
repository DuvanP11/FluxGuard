# app/services/mintic_store.rb
# Persistencia del módulo MINTIC en ClickHouse.
#
# Antes todo vivía en disco del pod (tmp/mintic/facturas.json y el CSV del
# Informe General en /tmp): cada deploy lo borraba, cada subida de facturas
# REEMPLAZABA a la anterior, y "Exportar" fallaba cuando la descarga caía en un
# proceso distinto del que había generado el archivo. Acá:
#
#   • dashboard_mintic_facturas — facturas extraídas de los PDF. Se acumulan;
#     subir otra vez el mismo número la actualiza.
#   • dashboard_mintic_historico — filas FACTURADAS del Informe General (la hoja
#     "Historico" del informe trimestral). Sembrada con el Excel del 2T 2026 y
#     alimentada por el portal cada vez que se carga el Informe General.
#
# Las facturas se devuelven con las MISMAS claves del JSON del extractor
# (Numero_Factura, NIT_Cliente, …) para que el resto del controller no cambie.

module MinticStore
  T_FACTURAS  = "picapmongoprod.dashboard_mintic_facturas".freeze
  T_HISTORICO = "picapmongoprod.dashboard_mintic_historico".freeze
  LOTE        = 5_000

  # clave del JSON del extractor → columna
  CAMPOS_FACTURA = {
    "Numero_Factura"       => "numero_factura",
    "NIT_Cliente"          => "nit_cliente",
    "Cliente"              => "cliente",
    "Ciudad"               => "ciudad",
    "Fecha_Emision"        => "fecha_emision",
    "Fecha_Vencimiento"    => "fecha_vencimiento",
    "Total_Pagar"          => "total_pagar",
    "Fecha_Inicio_Periodo" => "fecha_inicio_periodo",
    "Fecha_Fin_Periodo"    => "fecha_fin_periodo",
    "Periodo_Completo"     => "periodo_completo",
    "Archivo"              => "archivo",
  }.freeze

  # clave de la fila del Informe General → columna del histórico
  CAMPOS_HISTORICO = {
    "Factura"                 => "factura",
    "ID SERVICIO"             => "id_servicio",
    "ID PAQUETE"              => "id_paquete",
    "NIT"                     => "nit",
    "CLIENTE"                 => "cliente",
    "TIPO SERVICIO"           => "tipo_servicio",
    "codigo divipola origen"  => "divipola_origen",
    "codigo divipola destino" => "divipola_destino",
    "CIUDAD ORIGEN"           => "ciudad_origen",
    "CIUDAD DESTINO"          => "ciudad_destino",
    "CODIGO POSTAL ORIGEN"    => "cp_origen",
    "CODIGO POSTAL DESTINO"   => "cp_destino",
    "FECHA RECEPCIÓN"         => "fecha_recepcion",
    "FECHA ENTREGA"           => "fecha_entrega",
    "PESO_KG"                 => "peso_kg",
    "EMPRESA"                 => "empresa",
    "ESTADO PAQUETE"          => "estado_paquete",
    "VALOR COBRADO"           => "valor_cobrado",
    "CIUDAD REAL"             => "ciudad_real",
    "FECHA FACTURACION"       => "fecha_facturacion",
  }.freeze
  FECHAS_HISTORICO = %w[fecha_recepcion fecha_entrega fecha_facturacion].freeze

  # ── Facturas ─────────────────────────────────────────────────────────────

  # Todas las facturas cargadas alguna vez. NIL si la tabla no está (el
  # controller cae entonces al JSON viejo de tmp/).
  def self.facturas
    cols = CAMPOS_FACTURA.values.join(", ")
    ClickhouseClient.query("SELECT #{cols} FROM #{T_FACTURAS} FINAL ORDER BY numero_factura LIMIT 100000")
                    .map { |r| CAMPOS_FACTURA.to_h { |k, c| [k, c == "total_pagar" ? r[c].to_f : r[c].to_s] } }
  rescue => e
    Rails.logger.warn("[MinticStore] facturas no disponibles: #{e.class}: #{e.message}")
    nil
  end

  def self.guardar_facturas(data, usuario:)
    cols = CAMPOS_FACTURA.values + ["usuario", "cargado_en"]
    data.each_slice(LOTE) do |lote|
      values = lote.map do |f|
        v = CAMPOS_FACTURA.map { |k, c| c == "total_pagar" ? f[k].to_f.to_s : "'#{esc(f[k])}'" }
        "(#{v.join(', ')}, '#{esc(usuario)}', now())"
      end
      ClickhouseClient.query("INSERT INTO #{T_FACTURAS} (#{cols.join(', ')}) VALUES #{values.join(",\n")}")
    end
    data.size
  end

  # ── Histórico ────────────────────────────────────────────────────────────

  # filas: hashes con las claves del Informe General (+ "CLIENTE").
  def self.guardar_historico(filas)
    cols = CAMPOS_HISTORICO.values + ["origen", "guardado_en"]
    filas.each_slice(LOTE) do |lote|
      values = lote.map do |f|
        v = CAMPOS_HISTORICO.map do |k, c|
          if c == "valor_cobrado" then f[k].to_f.to_s
          elsif FECHAS_HISTORICO.include?(c) then fecha_sql(f[k])
          else "'#{esc(f[k])}'"
          end
        end
        "(#{v.join(', ')}, 'portal', now())"
      end
      ClickhouseClient.query("INSERT INTO #{T_HISTORICO} (#{cols.join(', ')}) VALUES #{values.join(",\n")}")
    end
    filas.size
  end

  # Filas facturadas hasta `hasta` (fecha de facturación) MÁS las de las
  # facturas pedidas aunque se hayan emitido después (en modo meses una factura
  # del período puede emitirse el mes siguiente).
  def self.historico(hasta:, facturas: [])
    extra = facturas.any? ? " OR factura IN (#{facturas.map { |f| "'#{esc(f)}'" }.join(', ')})" : ""
    # Los alias de las fechas NO pueden llamarse igual que la columna: en
    # ClickHouse el WHERE y el ORDER BY resuelven al alias (String) y la
    # comparación con toDate() revienta con NO_COMMON_TYPE. Se renombran a la
    # vuelta.
    ClickhouseClient.query(<<~SQL, timeout: 300).map { |r| renombrar_fechas(r) }
      SELECT factura, id_servicio, id_paquete, n, nit, cliente, tipo_servicio,
             divipola_origen, divipola_destino, ciudad_origen, ciudad_destino,
             cp_origen, cp_destino,
             ifNull(toString(fecha_recepcion), '')   AS f_recepcion,
             ifNull(toString(fecha_entrega), '')     AS f_entrega,
             peso_kg, empresa, estado_paquete, valor_cobrado, ciudad_real,
             ifNull(toString(fecha_facturacion), '') AS f_facturacion
      FROM #{T_HISTORICO} FINAL
      WHERE fecha_facturacion <= toDate('#{esc(hasta)}')#{extra}
      ORDER BY length(factura), factura, fecha_recepcion, id_servicio, id_paquete, n
    SQL
  end

  def self.renombrar_fechas(r)
    r.reject { |k, _| k.start_with?("f_") }
     .merge("fecha_recepcion"   => r["f_recepcion"],
            "fecha_entrega"     => r["f_entrega"],
            "fecha_facturacion" => r["f_facturacion"])
  end

  # "YYYY-MM-DD", "DD/MM/YYYY" o Date → literal SQL (NULL si no parsea).
  def self.fecha_sql(v)
    d = case v
        when Date then v
        when %r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z} then Date.new($3.to_i, $2.to_i, $1.to_i)
        when /\A\d{4}-\d{2}-\d{2}/ then Date.parse(v.to_s[0, 10])
        end
    d ? "toDate('#{d.strftime('%Y-%m-%d')}')" : "NULL"
  rescue ArgumentError
    "NULL"
  end

  def self.esc(v) = ::Revisiones::Resumen.esc(v)
end
