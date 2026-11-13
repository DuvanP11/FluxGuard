# app/services/conducta/revisiones.rb
# Revisiones manuales del módulo Conducta Inapropiada ("Sin Novedad / Con Novedad").
#
# Es la ÚNICA fuente de verdad de:
#   · qué marcó el analista en cada caso (sujeto + run_date),
#   · la lista blanca / lista negra que se alimenta con esas marcas,
#   · qué sujetos quedaron SILENCIADOS (3 'sin_novedad' seguidas) y por lo
#     tanto no deben volver a aparecer ni en el reporte ni en las alertas.
#
# Lo usan el controller del módulo y la regla de alertas
# (Alertas::Reglas::ConductaInapropiadaSpike), para que ambos silencien
# exactamente a los mismos sujetos.
#
# Degrada con gracia: si la tabla todavía no existe (Fernando no corrió
# db/clickhouse/dashboard_conducta_revisiones.sql), la lectura devuelve
# vacío y el módulo sigue funcionando como antes.

require "set"

module Conducta
  module Revisiones
    TABLA     = "picapmongoprod.dashboard_conducta_revisiones".freeze
    CACHE_KEY = "conducta_revisiones_v1".freeze
    CACHE_TTL = 30             # seg — el módulo se recarga a mano; 30s alcanza

    # Una sola definición para todos los módulos con revisión (ver Revisiones::Resumen).
    RESULTADOS      = ::Revisiones::Resumen::RESULTADOS
    UMBRAL_SILENCIO = ::Revisiones::Resumen::UMBRAL_SILENCIO

    SUBJECT_TYPES = %w[passenger driver passenger_to_driver driver_to_passenger].freeze

    # ── Escritura ────────────────────────────────────────────────────────────
    # Una revisión por (subject_type, subject_id, run_date): re-marcar el mismo
    # caso sobrescribe (ReplacingMergeTree), no suma otra revisión.
    def self.registrar(subject_type:, subject_id:, run_date:, resultado:, usuario:,
                       subject_name: "", ciudad: "", clasificacion: "", nota: "")
      ClickhouseClient.query(<<~SQL)
        INSERT INTO #{TABLA}
          (subject_type, subject_id, run_date, resultado, subject_name, ciudad,
           clasificacion, usuario, nota, revisado_en)
        VALUES
          ('#{esc(subject_type)}', '#{esc(subject_id)}', toDate('#{esc(run_date)}'),
           '#{esc(resultado)}', '#{esc(subject_name)}', '#{esc(ciudad)}',
           '#{esc(clasificacion)}', '#{esc(usuario)}', '#{esc(nota)}', now())
      SQL
      Rails.cache.delete(CACHE_KEY)
      true
    end

    # ── Lectura ──────────────────────────────────────────────────────────────
    # Todas las revisiones, ordenadas por sujeto y fecha del caso. La tabla es
    # chica por construcción (una fila por caso revisado a mano).
    #
    # Devuelve NIL si la tabla no está disponible (no [] ) para que el front
    # pueda distinguir "todavía nadie revisó nada" de "falta correr el DDL".
    def self.historial
      Rails.cache.fetch(CACHE_KEY, expires_in: CACHE_TTL.seconds) do
        ClickhouseClient.query(<<~SQL)
          SELECT subject_type,
                 subject_id,
                 toString(run_date)                              AS run_date,
                 resultado,
                 subject_name,
                 ciudad,
                 clasificacion,
                 usuario,
                 nota,
                 formatDateTime(revisado_en, '%Y-%m-%d %H:%i:%S') AS revisado_en
          FROM #{TABLA} FINAL
          ORDER BY subject_type, subject_id, run_date
          LIMIT 200000
        SQL
      end
    rescue => e
      Rails.logger.warn("[Conducta::Revisiones] historial no disponible: #{e.class}: #{e.message}")
      nil
    end

    def self.disponible? = !historial.nil?

    # { "subject_type|subject_id" => {
    #     sin_novedad:, con_novedad:, racha_sin_novedad:, silenciado:,
    #     ultimo_resultado:, ultima_revision:, subject_name:, ciudad:,
    #     por_fecha: { "2026-07-27" => {resultado:, usuario:, nota:, revisado_en:} } } }
    def self.resumen_por_sujeto(rows = historial)
      Array(rows).group_by { |r| clave(r["subject_type"], r["subject_id"]) }
                 .transform_values { |revs| resumir(revs) }
    end

    # Sujetos silenciados: llegaron a UMBRAL_SILENCIO 'sin_novedad' seguidas.
    # -> Set de claves "subject_type|subject_id".
    def self.silenciados(resumen = resumen_por_sujeto)
      ::Revisiones::Resumen.silenciados(resumen)
    end

    # Ids silenciados de UN tipo de sujeto (lo que necesita la regla de alertas
    # para no volver a disparar por gente ya descartada).
    def self.silenciados_ids(subject_type, resumen = resumen_por_sujeto)
      resumen.filter_map do |k, v|
        tipo, id = k.split("|", 2)
        id if v[:silenciado] && tipo == subject_type.to_s
      end
    end

    # Listas del módulo, ya listas para pintar.
    #   blanca → última revisión 'sin_novedad' (los que llegaron a 3 van con silenciado: true)
    #   negra  → al menos una revisión 'con_novedad'
    def self.listas(resumen = resumen_por_sujeto)
      ::Revisiones::Resumen.listas(resumen) do |fila, _v|
        tipo, id = fila[:sujeto].split("|", 2)
        fila.merge(subject_type: tipo, subject_id: id,
                   subject_name: fila[:nombre], ultima_revision: fila[:ultimo_caso])
      end
    end

    def self.clave(subject_type, subject_id) = "#{subject_type}|#{subject_id}"

    # ── Interno ──────────────────────────────────────────────────────────────

    # El caso de este módulo es un DÍA de chat (run_date): es lo que identifica
    # la revisión y lo que ordena la racha. El resto —contar, silenciar a las 3
    # seguidas, armar las listas— es común a todos los módulos con revisión y
    # vive en Revisiones::Resumen.
    def self.resumir(revs)
      r = ::Revisiones::Resumen.resumir(revs.map { |rev|
        {
          sujeto:      clave(rev["subject_type"], rev["subject_id"]),
          caso:        rev["run_date"].to_s,
          orden:       rev["run_date"].to_s,
          resultado:   rev["resultado"].to_s,
          usuario:     rev["usuario"].to_s,
          nota:        rev["nota"].to_s,
          revisado_en: rev["revisado_en"].to_s,
          nombre:      rev["subject_name"].to_s,
          ciudad:      rev["ciudad"].to_s,
        }
      })
      # Nombres propios de este módulo, para no tocar a quien ya los consume.
      r.merge(subject_name: r[:nombre], ultima_revision: r[:ultimo_caso], por_fecha: r[:por_caso])
    end

    def self.esc(v) = ::Revisiones::Resumen.esc(v)
  end
end
