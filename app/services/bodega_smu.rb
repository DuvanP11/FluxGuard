# app/services/bodega_smu.rb
# Bodega Storage SMU — acceso a picapmongoprod.dashboard_bodega_smu.
#
# Lo usan dos controllers:
#   Api::BodegaSmuController  → registra / edita / elimina (roles de Bodega)
#   Api::StorageSmuController → solo LEE el mes para calcular la facturación
#
# Acá no hay fórmulas: la acumulación del mes y las tarifas viven en el
# navegador (storage_smu.js: _smuAgregar + SMU_CONFIG), igual que antes.
module BodegaSmu
  TABLA      = "picapmongoprod.dashboard_bodega_smu".freeze
  FACTURACION = "picapmongoprod.dashboard_storage_facturacion".freeze
  DDL        = File.read(Rails.root.join("db/clickhouse/dashboard_bodega_smu.sql")).freeze
  MES        = /\A\d{4}-\d{2}\z/.freeze
  FECHA      = /\A\d{4}-\d{2}-\d{2}\z/.freeze
  CLIENTE_ID = /\A[a-z0-9_]{1,40}\z/.freeze
  ID         = /\A[a-z0-9:_-]{1,80}\z/.freeze
  TIPOS      = %w[posiciones alistamiento cierre].freeze
  POSICIONES = %w[alistamientos estivas estantes extras m2 impresiones].freeze
  IVA        = ["incluido", "adicional", ""].freeze

  # Sin alias con el nombre de una columna (en ClickHouse el alias le gana a la
  # columna en el WHERE): por eso periodo / creado_txt / actualizado_txt.
  COLUMNAS = <<~SQL.freeze
    id, cliente_id, formatDateTime(mes, '%Y-%m') AS periodo, fecha, tipo,
    alistamientos, estivas, estantes, extras, m2, impresiones,
    fecha_salida, dias, piloto, tipo_alistamiento, descripcion,
    iva_tratamiento, observacion, nota, eliminado, creado_por,
    formatDateTime(creado_en, '%Y-%m-%d %H:%i') AS creado_txt, usuario,
    formatDateTime(actualizado_en, '%Y-%m-%d %H:%i') AS actualizado_txt
  SQL

  module_function

  # Registros del mes (opcionalmente de un cliente).
  #   registros → posiciones y alistamientos vigentes
  #   cierres   → IVA / observación por cliente
  #   tocados   → clientes con CUALQUIER registro en el mes, incluso eliminado:
  #               para ellos la Bodega es la fuente (si ya no queda nada vigente,
  #               Storage SMU anula la facturación guardada del mes).
  def mes(mes, cliente_id = nil)
    filtro = cliente_id ? "AND cliente_id = '#{esc(cliente_id)}'" : ""
    filas = ClickhouseClient.limpiar(ClickhouseClient.query(<<~SQL))
      SELECT #{COLUMNAS}
      FROM #{TABLA} FINAL
      WHERE mes = toDate('#{mes}-01') #{filtro}
      ORDER BY fecha, actualizado_en
    SQL
    vigentes = filas.reject { |f| f["eliminado"].to_i == 1 }
    {
      disponible: true,
      registros:  vigentes.reject { |f| f["tipo"] == "cierre" },
      cierres:    vigentes.select { |f| f["tipo"] == "cierre" },
      tocados:    filas.map { |f| f["cliente_id"] }.uniq,
    }
  rescue => e
    raise unless tabla_inexistente?(e)
    { disponible: false, registros: [], cierres: [], tocados: [] }
  end

  # Versión vigente de un registro (o nil).
  def leer(id)
    fila = ClickhouseClient.query(<<~SQL).first
      SELECT #{COLUMNAS} FROM #{TABLA} FINAL WHERE id = '#{esc(id)}' LIMIT 1
    SQL
    fila && ClickhouseClient.limpiar(fila)
  rescue => e
    raise unless tabla_inexistente?(e)
    nil
  end

  # Inserta (o reemplaza, por id) un registro. `f` ya viene validado:
  # números como Float/nil, fechas 'YYYY-MM-DD'/nil, textos acotados.
  def escribir!(f)
    asegurar_tabla!
    fecha = f[:fecha]
    # El mes sale de la fecha, salvo que venga fijo (alistamientos importados
    # recibidos el mes anterior: cuentan en el mes en que se facturaron).
    mes_sql = f[:mes].to_s.match?(MES) ? "toDate('#{f[:mes]}-01')" : "toStartOfMonth(toDate('#{fecha}'))"
    ClickhouseClient.query(<<~SQL)
      INSERT INTO #{TABLA}
        (id, cliente_id, mes, fecha, tipo, #{POSICIONES.join(', ')},
         fecha_salida, dias, piloto, tipo_alistamiento, descripcion,
         iva_tratamiento, observacion, nota, eliminado,
         creado_por, creado_en, usuario, actualizado_en)
      VALUES
        ('#{esc(f[:id])}', '#{esc(f[:cliente_id])}', #{mes_sql}, toDate('#{fecha}'),
         '#{esc(f[:tipo])}', #{POSICIONES.map { |k| sql_num(f[k.to_sym]) }.join(', ')},
         #{f[:fecha_salida] ? "toDate('#{f[:fecha_salida]}')" : 'NULL'}, #{f[:dias] ? f[:dias].to_i : 'NULL'},
         '#{esc(f[:piloto])}', '#{esc(f[:tipo_alistamiento])}', '#{esc(f[:descripcion])}',
         '#{esc(f[:iva_tratamiento])}', '#{esc(f[:observacion])}', '#{esc(f[:nota])}', #{f[:eliminado] ? 1 : 0},
         '#{esc(f[:creado_por])}', #{f[:creado_en] ? "toDateTime('#{esc(f[:creado_en])}:00')" : 'now()'},
         '#{esc(f[:usuario])}', now64(3))
    SQL
  end

  # Facturación guardada a mano en Storage SMU antes de la Bodega (o nil).
  def facturacion_guardada(cliente_id, mes)
    fila = ClickhouseClient.query(<<~SQL).first
      SELECT cliente, alistamientos, estivas, estantes, extras, m2, impresiones,
             iva_tratamiento, total, observacion, detalle_json, usuario,
             formatDateTime(guardado_en, '%Y-%m-%d %H:%i') AS guardado_txt
      FROM #{FACTURACION} FINAL
      WHERE cliente_id = '#{esc(cliente_id)}' AND mes = toDate('#{mes}-01') AND estado != 'anulada'
      LIMIT 1
    SQL
    fila && ClickhouseClient.limpiar(fila)
  rescue => e
    raise unless tabla_inexistente?(e)
    nil
  end

  # Best-effort, como dashboard_storage_facturacion: si no hay permiso CREATE
  # pero la tabla ya existe, el INSERT funciona igual.
  def asegurar_tabla!
    ClickhouseClient.query(DDL.gsub(/^--.*$/, ""))
  rescue => e
    Rails.logger.warn("[BodegaSmu asegurar_tabla!] no se pudo CREATE (puede ya existir): #{e.message}")
  end

  def tabla_inexistente?(e) = e.message.include?("UNKNOWN_TABLE") || e.message.include?("Code: 60")

  def sql_num(v) = v.nil? ? "NULL" : v.to_f.round(4).to_s

  def esc(v) = ::Revisiones::Resumen.esc(v)
end
