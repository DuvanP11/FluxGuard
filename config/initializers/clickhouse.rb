# config/initializers/clickhouse.rb
# Conexión directa a ClickHouse vía HTTP (compatible con clickhouse.picap.io).
#
# CHANGELOG Bloque F:
# - read_timeout subió de 120s → 300s (Pibox B2B con FINAL en 6 tablas tarda).
# - Acepta timeout: opcional por query (e.g. Pibox usa 600s, normales 300s).

require "net/http"
require "uri"
require "json"

module ClickhouseClient
  CONFIG = {
    host:     ENV.fetch("CLICKHOUSE_HOST",     "clickhouse.picap.io"),
    port:     ENV.fetch("CLICKHOUSE_PORT",     "8443").to_i,
    username: ENV.fetch("CLICKHOUSE_USERNAME", "dperilla"),
    password: ENV.fetch("CLICKHOUSE_PASSWORD", ""),
    database: ENV.fetch("CLICKHOUSE_DATABASE", "picapmongoprod"),
    secure:   ENV.fetch("CLICKHOUSE_SECURE",   "true") == "true",
  }.freeze

  DEFAULT_READ_TIMEOUT = ENV.fetch("CLICKHOUSE_READ_TIMEOUT", "300").to_i

  # Settings de ClickHouse que la app puede fijar por-query. Allowlist: nada
  # fuera de esto llega al servidor aunque un caller lo pase (v3.3.170).
  SETTINGS_PERMITIDOS = %i[max_query_size max_execution_time max_result_rows].freeze

  # Tope de bytes del SQL que se manda. Una query de decenas de MB (una lista
  # IN gigante, un UNION masivo) ata un hilo de Puma y CPU de ClickHouse; con
  # pocas basta para tumbar el pod. 8 MB es holgado para los exports legítimos
  # (que suben max_query_size a 20M del lado servidor pero no generan SQL tan
  # grande) y corta los abusivos antes de salir.
  MAX_SQL_BYTES = ENV.fetch("CLICKHOUSE_MAX_SQL_BYTES", (8 * 1024 * 1024).to_s).to_i

  # Ejecuta una query y retorna array de hashes [{col: val}, ...]
  # @param sql [String] SQL a ejecutar
  # @param timeout [Integer] read_timeout en segundos (default 300)
  def self.query(sql, timeout: DEFAULT_READ_TIMEOUT, settings: {})
    params = {
      database: CONFIG[:database],
      default_format: "JSONCompact",
    }
    # Settings de CH por-query (p.ej. max_query_size para listas IN grandes).
    # v3.3.170: allowlist de claves. Hoy todos los callers pasan hashes fijos,
    # pero si alguno derivara `settings` de params, un atacante podría togglear
    # settings peligrosos del servidor (readonly, max_execution_time, etc.) por
    # la URL. Solo se dejan pasar las que la app usa de verdad.
    if settings && !settings.empty?
      permitidas = settings.select { |k, _| SETTINGS_PERMITIDOS.include?(k.to_sym) }
      params.merge!(permitidas)
    end
    uri = URI::HTTPS.build(
      host: CONFIG[:host],
      port: CONFIG[:port],
      path: "/",
      query: URI.encode_www_form(params)
    )

    req = Net::HTTP::Post.new(uri)
    req.basic_auth(CONFIG[:username], CONFIG[:password])
    req["Content-Type"] = "text/plain; charset=utf-8"
    sql_body = sql.strip
    if sql_body.bytesize > MAX_SQL_BYTES
      raise "Query demasiado grande (#{sql_body.bytesize} bytes > #{MAX_SQL_BYTES}). " \
            "Probablemente una lista o un rango sin acotar."
    end
    req.body = sql_body

    use_ssl = CONFIG[:secure]
    # v3.3.170: verificación de certificado. Hasta el incidente 2026-10-01 iba en
    # VERIFY_NONE: TLS que cifra pero no comprueba con quién habla, así que un
    # atacante en ruta podía hacerse pasar por clickhouse.picap.io, quedarse con
    # el Basic Auth (usuario/clave de ClickHouse viajan en cada request) y alterar
    # respuestas. Ahora se verifica. Se puede desactivar con CLICKHOUSE_VERIFY=false
    # SOLO para un entorno con certificado self-signed interno — nunca en prod.
    verify = ENV.fetch("CLICKHOUSE_VERIFY", "true") == "true"
    resp = Net::HTTP.start(uri.host, uri.port, use_ssl: use_ssl,
                           verify_mode: verify ? OpenSSL::SSL::VERIFY_PEER : OpenSSL::SSL::VERIFY_NONE) do |http|
      http.read_timeout = timeout
      http.open_timeout = 30
      http.request(req)
    end

    # ⚠️ El mensaje de error va al FINAL del body, no al principio. Con
    # default_format=JSONCompact, CH empieza a transmitir la respuesta y si
    # revienta a mitad (memoria, timeout) cierra con un 500 cuyo body es
    # `{"meta":[...],"data":[...` + la excepción. Cortar los primeros 200 chars
    # dejaba a la vista solo el `meta`/`data` y escondía la causa. Se muestra la
    # cola, que es donde está el "Code: NNN. DB::Exception: …".
    unless resp.is_a?(Net::HTTPSuccess)
      cuerpo = resp.body.to_s.strip
      raise "ClickHouse HTTP #{resp.code}: #{cuerpo.length > 600 ? "…#{cuerpo[-600..]}" : cuerpo}"
    end

    # INSERT/ALTER/DELETE devuelven body vacío en CH; SELECT siempre devuelve
    # al menos {"meta":[],"data":[]}. Empty body = mutación exitosa, no hay
    # filas que procesar. Sin este guard, JSON.parse("") truena con
    # "unexpected end of input at line 1 column 1" y rompe todos los POSTs.
    return [] if resp.body.nil? || resp.body.strip.empty?

    parsed = JSON.parse(resp.body)
    cols   = parsed["meta"].map { |m| m["name"] }
    parsed["data"].map { |row| cols.zip(row).to_h }
  rescue => e
    Rails.logger.error("[ClickHouse] #{e.message}")
    raise
  end

  # INSERT de UNA fila como JSONEachRow: los valores viajan como JSON y no se
  # arman dentro de un literal SQL. Así un SQL pegado por un usuario (comillas,
  # barras, NUL u otros caracteres de control, UTF-8 inválido) no puede romper
  # la sentencia. `fila` es un Hash columna => valor.
  def self.insert_json(tabla, fila, timeout: DEFAULT_READ_TIMEOUT)
    limpia = fila.transform_values do |v|
      v.is_a?(String) ? v.dup.force_encoding("UTF-8").scrub("").delete("\u0000") : v
    end
    cols = limpia.keys.map { |c| c.to_s[/\A\w+\z/] or raise ArgumentError, "columna inválida" }
    params = {
      database: CONFIG[:database],
      query: "INSERT INTO #{tabla} (#{cols.join(', ')}) FORMAT JSONEachRow",
    }
    uri = URI::HTTPS.build(host: CONFIG[:host], port: CONFIG[:port], path: "/",
                           query: URI.encode_www_form(params))
    req = Net::HTTP::Post.new(uri)
    req.basic_auth(CONFIG[:username], CONFIG[:password])
    req["Content-Type"] = "application/json; charset=utf-8"
    req.body = limpia.to_json
    if req.body.bytesize > MAX_SQL_BYTES
      raise "Fila demasiado grande (#{req.body.bytesize} bytes > #{MAX_SQL_BYTES})."
    end
    verify = ENV.fetch("CLICKHOUSE_VERIFY", "true") == "true"
    resp = Net::HTTP.start(uri.host, uri.port, use_ssl: CONFIG[:secure],
                           verify_mode: verify ? OpenSSL::SSL::VERIFY_PEER : OpenSSL::SSL::VERIFY_NONE) do |http|
      http.read_timeout = timeout
      http.open_timeout = 30
      http.request(req)
    end
    unless resp.is_a?(Net::HTTPSuccess)
      cuerpo = resp.body.to_s.strip
      raise "ClickHouse HTTP #{resp.code}: #{cuerpo.length > 600 ? "…#{cuerpo[-600..]}" : cuerpo}"
    end
    true
  rescue => e
    Rails.logger.error("[ClickHouse insert_json] #{e.message}")
    raise
  end

  # Convierte NaN/Infinity a nil para serialización JSON segura
  def self.limpiar(obj)
    case obj
    when Hash  then obj.transform_values { |v| limpiar(v) }
    when Array then obj.map { |v| limpiar(v) }
    when Float then (obj.nan? || obj.infinite?) ? nil : obj
    else obj
    end
  end
end
