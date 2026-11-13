# app/services/gamification/servicio.rb — datasets por fecha de corte y jobs de ranking.
#
# Un dataset = las Metricas de ClickHouse ancladas a un corte + el score de cada
# piloto × tipo ya calculado (sólo la fila compacta del ranking; el desglose entero
# se recalcula bajo demanda en `detalle`, que es barato). Se guarda en memoria del
# proceso (como los jobs del Campaign Validator): calcular un corte tarda minutos
# (extracción + ~130 k evaluaciones), así que corre en un Thread y el front hace
# polling. Se conservan los últimos MAX_DATASETS cortes.
module Gamification
  module Servicio
    MAX_DATASETS = 3
    JOB_TTL = 6 * 3600

    CAMPOS_FILA = %w[piloto_id nombre caso tipo driver_id passenger_id activado_piloto activado_pasajero ultimo_servicio
                     calif_gamification gamif_puntos gamif_final calif_app score_comportamental score_final banda
                     vigencia confianza n_aplicables n_min estado restricciones_activas tope_por_regla alertas
                     observaciones documentos cupo].freeze

    @mutex = Mutex.new
    @datasets = {}   # corte (String) → { metricas:, filas:, extraido_en:, log:, t_seg: }
    @jobs = {}       # job_id → { status:, corte:, t0:, error:, log: }

    class << self
      def config
        @config ||= begin
          dir = Rails.root.join("config", "gamification")
          [YAML.safe_load(File.read(dir.join("parametros.yaml")), permitted_classes: [Date]),
           YAML.safe_load(File.read(dir.join("pesos.yaml"))),
           YAML.safe_load(File.read(dir.join("reglas.yaml")))]
        end
      end

      def dataset(corte)
        @mutex.synchronize { @datasets[corte.iso8601] }
      end

      # Devuelve el job (nuevo o en curso) para ese corte, o :listo si el dataset ya está.
      def pedir(corte, forzar: false)
        clave = corte.iso8601
        @mutex.synchronize do
          limpiar_jobs
          return [:listo, nil] if @datasets[clave] && !forzar
          en_curso = @jobs.find { |_, j| j[:corte] == clave && j[:status] == :running }
          return [:job, en_curso[0]] if en_curso
          job_id = SecureRandom.hex(12)
          @jobs[job_id] = { status: :running, corte: clave, t0: Time.now, log: [] }
          Thread.new { calcular(job_id, corte) }
          [:job, job_id]
        end
      end

      def job(job_id)
        @mutex.synchronize { @jobs[job_id] }
      end

      def calcular(job_id, corte)
        log = ->(msg) { @mutex.synchronize { @jobs[job_id][:log] << msg }; Rails.logger.info("[Gamification #{job_id}] #{msg}") }
        t0 = Time.now
        tablas = Datos.extraer(corte, log: log)
        metricas = Datos.construir(tablas)
        log.call("#{metricas.size} pilotos × tipo armados")
        params, pesos, reglas = config
        filas = metricas.map { |m| fila(Engine.evaluar(m, params, pesos, reglas, corte)) }
        log.call("score calculado para #{filas.size} filas en #{(Time.now - t0).round(1)}s")
        @mutex.synchronize do
          @datasets[corte.iso8601] = { metricas: metricas, filas: filas, extraido_en: Time.now, log: @jobs[job_id][:log].dup,
                                       t_seg: (Time.now - t0).round(1) }
          @datasets.keys[0...-MAX_DATASETS].each { |k| @datasets.delete(k) } if @datasets.size > MAX_DATASETS
          @jobs[job_id][:status] = :done
        end
      rescue => e
        Rails.logger.error("[Gamification #{job_id}] #{e.class}: #{e.message}\n#{e.backtrace.first(6).join("\n")}")
        @mutex.synchronize { @jobs[job_id].merge!(status: :error, error: ApplicationController.error_publico(e)) }
      end

      def fila(r)
        r.slice(*CAMPOS_FILA)
      end

      # top n / n del medio / n peores por tipo (port de web.py::ranking). Con `mes`
      # ("AAAA-MM") sólo entran los pilotos cuyo ÚLTIMO servicio cayó en ese mes, y con
      # `todos` se devuelve además la lista completa ordenada por score. Con `restringidos`,
      # la lista de pilotos en estado RESTRINGIDO del tipo (con o sin score, definitivos o no:
      # la restricción no depende del score), mejor score primero.
      def ranking(filas, n, solo_definitivos, mes: nil, todos: false, restringidos: false)
        out = {}
        Engine::TIPOS.each do |tipo|
          rs = filas.select { |r| r["tipo"] == tipo && (mes.nil? || r["ultimo_servicio"].to_s.start_with?(mes)) }
          con = rs.select { |r| !r["score_final"].nil? && (!solo_definitivos || r["vigencia"] == "DEFINITIVO") }
          con.sort_by! { |r| [-r["score_final"], -r["n_aplicables"]] }
          top = con.first(n)
          peores = con.size > n ? con[[n, con.size - n].max..-1] : []
          medio = []; ini = 0
          if con.size > 2 * n
            c = con.size / 2; ini = [n, [c - n / 2, con.size - 2 * n].min].max; medio = con[ini, n]
          end
          restr = rs.select { |r| r["estado"] == "RESTRINGIDO" }
                    .sort_by { |r| [r["score_final"].nil? ? 1 : 0, -(r["score_final"] || 0), -(r["n_aplicables"] || 0)] }
          bandas = con.group_by { |r| r["banda"] }.map { |k, v| [k, v.size] }.sort.to_h
          out[tipo] = { "top" => top, "medio" => medio, "medio_desde" => ini, "peores" => peores, "todos" => (todos ? con : nil),
                        "peores_desde" => con.size - peores.size, "n_ranking" => con.size, "n_total" => rs.size, "mes" => mes,
                        "n_sin_score" => rs.count { |r| r["score_final"].nil? },
                        "n_provisional" => rs.count { |r| r["vigencia"] == "PROVISIONAL" }, "bandas" => bandas,
                        "restringidos" => (restringidos ? restr : nil), "n_restringidos" => restr.size }
        end
        out
      end

      # Desglose completo. Con el dataset del corte en memoria sale de ahí; si no, se
      # calcula sólo ese piloto (evaluar_piloto).
      def detalle(corte, piloto_id, tipo)
        ds = dataset(corte)
        if ds
          m = ds[:metricas].find { |x| x.piloto_id == piloto_id && x.tipo == tipo }
          return nil unless m
          params, pesos, reglas = config
          return Engine.evaluar(m, params, pesos, reglas, corte)
        end
        evaluar_piloto(piloto_id, corte).find { |r| r["tipo"] == tipo }
      end

      # Score de UN piloto (todos sus tipos) a un corte, con las consultas filtradas por su
      # ID: segundos, sin esperar el cálculo del universo. Es lo que usan detalle y buscar
      # cuando el dataset del corte todavía no está. Memo por (piloto, corte).
      def evaluar_piloto(piloto_id, corte)
        clave = "#{piloto_id}|#{corte.iso8601}"
        hit = @mutex.synchronize { (@por_piloto ||= {})[clave] }
        return hit if hit
        params, pesos, reglas = config
        res = Datos.construir(Datos.extraer(corte, piloto_id: piloto_id)).map { |m| Engine.evaluar(m, params, pesos, reglas, corte) }
        @mutex.synchronize do
          @por_piloto ||= {}
          @por_piloto.clear if @por_piloto.size >= 500
          @por_piloto[clave] = res
        end
        res
      end

      # Historial mensual de UN piloto × tipo: el score y sus variables al cierre de cada uno
      # de los últimos `meses` meses (el mes en curso, a `hoy`). Cada corte corre las seis
      # consultas filtradas por el piloto. Memo en memoria por día.
      def historial(piloto_id, tipo, meses, hoy)
        clave = "#{piloto_id}|#{tipo}|#{meses}|#{hoy.iso8601}"
        hit = @mutex.synchronize { (@historial ||= {})[clave] }
        return hit if hit
        params, pesos, reglas = config
        cortes = (0...meses).map { |i| Date.new(hoy.year, hoy.month, 1) << i }.map { |m| [m.next_month - 1, hoy].min }
        filas = cortes.map do |corte|
          m = Datos.construir(Datos.extraer(corte, piloto_id: piloto_id)).find { |x| x.tipo == tipo }
          { "corte" => corte.iso8601, "mes" => corte.strftime("%Y-%m"),
            "resultado" => m && Engine.evaluar(m, params, pesos, reglas, corte) }
        end
        @mutex.synchronize do
          @historial ||= {}
          @historial.clear if @historial.size >= 300
          @historial[clave] = filas
        end
        filas
      end

      # Scores (fila compacta) de un usuario en el dataset del corte, por tipo.
      def scores_de(corte, id_user)
        ds = dataset(corte)
        return ds[:filas].select { |f| f["piloto_id"] == id_user || f["driver_id"] == id_user } if ds
        evaluar_piloto(id_user, corte).map { |r| fila(r) }   # sin dataset: se calcula al momento
      end

      private

      def limpiar_jobs
        @jobs.delete_if { |_, j| j[:status] != :running && Time.now - j[:t0] > JOB_TTL }
      end
    end
  end
end
