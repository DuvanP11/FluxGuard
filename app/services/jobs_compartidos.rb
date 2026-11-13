# app/services/jobs_compartidos.rb
# Estado de los jobs async del portal, compartido entre pods vía ClickHouse.
#
# Los controllers lanzan los informes pesados en un Thread y guardan el estado
# en @@jobs (memoria del proceso). Con una sola réplica alcanza; con dos, el
# polling de /job_status cae la mitad de las veces en el pod que NO lanzó el
# job y responde 404. Este módulo deja una copia del estado en
# dashboard_jobs (db/clickhouse/dashboard_jobs.sql) para que cualquier pod
# pueda contestar.
#
# Uso: el controller sigue usando @@jobs como camino rápido y llama a esto
#   · registrar  al lanzar,
#   · terminar / fallar  al cerrar,
#   · leer / buscar_done  solo cuando el job no está en su memoria.
#
# Todo es best-effort: si ClickHouse o la tabla fallan, se loguea y el portal
# se comporta como antes (estado solo en memoria).
require "socket"
require "json"

module JobsCompartidos
  TABLA = "picapmongoprod.dashboard_jobs".freeze

  # Un job 'running' sin novedades en este tiempo se da por perdido (el pod que
  # lo corría se reinició). El frontend, al recibir 404, lo relanza.
  HUERFANO_SEC = 15 * 60

  TIMEOUT_SEC = 20

  def self.host
    @host ||= Socket.gethostname
  end

  def self.registrar(job_id, modulo:, kind:, cache_key:, t0:)
    escribir(job_id: job_id, modulo: modulo, kind: kind, cache_key: cache_key,
             status: "running", t0: t0)
  end

  def self.terminar(job_id, modulo:, kind:, cache_key:, t0:, resultado:)
    escribir(job_id: job_id, modulo: modulo, kind: kind, cache_key: cache_key,
             status: "done", t0: t0, resultado: resultado.to_json)
  end

  def self.fallar(job_id, modulo:, kind:, cache_key:, t0:, error:)
    escribir(job_id: job_id, modulo: modulo, kind: kind, cache_key: cache_key,
             status: "error", t0: t0, error: error.to_s)
  end

  # Estado vigente del job, o nil si no existe / no se pudo leer.
  # Devuelve { status: :running|:done|:error, result:, error:, t0:, host:, kind: }.
  # Un 'running' huérfano (más viejo que HUERFANO_SEC, o de ESTE mismo host
  # aunque no esté en su memoria: el proceso se reinició) vuelve como nil.
  def self.leer(job_id)
    return nil unless job_id.to_s.match?(/\A\h{32}\z/)
    fila = ClickhouseClient.query(<<~SQL, timeout: TIMEOUT_SEC).first
      SELECT status, resultado, error, host, kind,
             toUnixTimestamp64Milli(t0) AS t0_ms
      FROM #{TABLA}
      WHERE job_id = '#{job_id}'
      ORDER BY actualizado_en DESC
      LIMIT 1
    SQL
    a_job(fila)
  rescue => e
    Rails.logger.warn("[JobsCompartidos] leer #{job_id}: #{e.class}: #{e.message}")
    nil
  end

  # Último job 'done' de esta cache_key lanzado hace menos de ttl_sec, o nil.
  def self.buscar_done(cache_key, ttl_sec:)
    fila = ClickhouseClient.query(<<~SQL, timeout: TIMEOUT_SEC).first
      SELECT status, resultado, error, host, kind,
             toUnixTimestamp64Milli(t0) AS t0_ms
      FROM #{TABLA}
      WHERE cache_key = '#{esc(cache_key)}'
        AND status = 'done'
        AND t0 > now64(3) - INTERVAL #{ttl_sec.to_i} SECOND
      ORDER BY actualizado_en DESC
      LIMIT 1
    SQL
    a_job(fila)
  rescue => e
    Rails.logger.warn("[JobsCompartidos] buscar_done #{cache_key}: #{e.class}: #{e.message}")
    nil
  end

  # ── internos ─────────────────────────────────────────────────────────────

  def self.a_job(fila)
    return nil unless fila
    t0 = Time.at(fila["t0_ms"].to_i / 1000.0)
    status = fila["status"].to_s
    if status == "running" && (fila["host"].to_s == host || Time.now - t0 > HUERFANO_SEC)
      return nil
    end
    {
      status: status.to_sym,
      result: status == "done" ? JSON.parse(fila["resultado"].to_s) : nil,
      error:  fila["error"].to_s,
      t0:     t0,
      host:   fila["host"].to_s,
      kind:   fila["kind"].to_s,
    }
  end

  # JSONEachRow: el JSON del resultado viaja escapado por JSON.generate, sin
  # armar literales SQL a mano.
  def self.escribir(job_id:, modulo:, kind:, cache_key:, status:, t0:, resultado: "", error: "")
    fila = {
      job_id: job_id, modulo: modulo.to_s, kind: kind.to_s, cache_key: cache_key.to_s,
      status: status, resultado: resultado, error: error, host: host,
      t0: ts(t0), actualizado_en: ts(Time.now),
    }
    ClickhouseClient.query("INSERT INTO #{TABLA} FORMAT JSONEachRow\n#{JSON.generate(fila)}",
                           timeout: TIMEOUT_SEC)
    true
  rescue => e
    Rails.logger.warn("[JobsCompartidos] #{status} #{job_id}: #{e.class}: #{e.message}")
    false
  end

  def self.ts(t)
    t.utc.strftime("%Y-%m-%d %H:%M:%S.%L")
  end

  def self.esc(v)
    v.to_s.gsub("\\", "\\\\\\\\").gsub("'", "\\\\'")
  end
end
