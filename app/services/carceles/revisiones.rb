# app/services/carceles/revisiones.rb
# Revisiones manuales del módulo Alertas Cárceles ("Sin Novedad / Con Novedad").
#
# El caso revisado es el BOOKING (una alerta = un servicio); la racha se acumula
# por USUARIO (passengers._id): tres alertas seguidas resueltas "Sin Novedad"
# silencian a esa persona y sus alertas dejan de listarse.
#
# Las reglas del acumulado (racha, silencio, listas blanca/negra) son las mismas
# que las de Conducta Inapropiada y viven en Revisiones::Resumen; acá solo está
# lo propio de este módulo: su tabla y la clave de su caso.
#
# Degrada con gracia: si la tabla todavía no existe (falta correr
# db/clickhouse/dashboard_carceles_revisiones.sql), la lectura devuelve nil y el
# módulo sigue listando las alertas como antes.

module Carceles
  module Revisiones
    TABLA     = "picapmongoprod.dashboard_carceles_revisiones".freeze
    CACHE_KEY = "carceles_revisiones_v1".freeze
    CACHE_TTL = 30             # seg — el módulo se recarga a mano; 30s alcanza

    RESULTADOS      = ::Revisiones::Resumen::RESULTADOS
    UMBRAL_SILENCIO = ::Revisiones::Resumen::UMBRAL_SILENCIO

    # ── Escritura ────────────────────────────────────────────────────────────
    # Una revisión por (user_id, booking_id): re-marcar la MISMA alerta
    # sobrescribe (ReplacingMergeTree), no suma otra revisión a la racha.
    def self.registrar(user_id:, booking_id:, resultado:, usuario:, fecha_servicio: "",
                       name_user: "", carcel: "", carcel_ciudad: "", tipo_alerta: "", nota: "")
      fecha_sql = fecha_servicio.to_s.empty? ? "toDateTime(0)" : "toDateTime('#{esc(fecha_servicio)}')"
      ClickhouseClient.query(<<~SQL)
        INSERT INTO #{TABLA}
          (user_id, booking_id, resultado, fecha_servicio, name_user, carcel,
           carcel_ciudad, tipo_alerta, usuario, nota, revisado_en)
        VALUES
          ('#{esc(user_id)}', '#{esc(booking_id)}', '#{esc(resultado)}', #{fecha_sql},
           '#{esc(name_user)}', '#{esc(carcel)}', '#{esc(carcel_ciudad)}',
           '#{esc(tipo_alerta)}', '#{esc(usuario)}', '#{esc(nota)}', now())
      SQL
      Rails.cache.delete(CACHE_KEY)
      true
    end

    # ── Lectura ──────────────────────────────────────────────────────────────
    # Devuelve NIL si la tabla no está disponible (no [] ), para que el front
    # pueda distinguir "todavía nadie revisó nada" de "falta correr el DDL".
    def self.historial
      Rails.cache.fetch(CACHE_KEY, expires_in: CACHE_TTL.seconds) do
        ClickhouseClient.query(<<~SQL)
          SELECT user_id,
                 booking_id,
                 resultado,
                 formatDateTime(fecha_servicio, '%Y-%m-%d %H:%i:%S') AS fecha_servicio,
                 name_user,
                 carcel,
                 carcel_ciudad,
                 tipo_alerta,
                 usuario,
                 nota,
                 formatDateTime(revisado_en, '%Y-%m-%d %H:%i:%S')    AS revisado_en
          FROM #{TABLA} FINAL
          ORDER BY user_id, fecha_servicio
          LIMIT 200000
        SQL
      end
    rescue => e
      Rails.logger.warn("[Carceles::Revisiones] historial no disponible: #{e.class}: #{e.message}")
      nil
    end

    def self.disponible? = !historial.nil?

    # { user_id => { sin_novedad:, con_novedad:, racha_sin_novedad:, silenciado:,
    #                nombre:, por_caso: { booking_id => {...} }, ... } }
    def self.resumen_por_usuario(rows = historial)
      ::Revisiones::Resumen.por_sujeto(Array(rows).map { |r| normalizar(r) })
    end

    def self.listas(resumen = resumen_por_usuario)
      ::Revisiones::Resumen.listas(resumen) do |fila, v|
        fila.merge(
          user_id:       fila[:sujeto],
          name_user:     fila[:nombre],
          carcel:        v[:ciudad],           # ver normalizar: acá `ciudad` guarda la cárcel
          ultimo_caso:   fila[:ultimo_caso],   # booking_id de la última revisión
        )
      end
    end

    # La racha se ordena por la FECHA DEL SERVICIO alertado, no por el booking_id
    # (que es un ObjectId y no ordena cronológicamente de forma confiable).
    def self.normalizar(r)
      {
        sujeto:      r["user_id"].to_s,
        caso:        r["booking_id"].to_s,
        orden:       r["fecha_servicio"].to_s,
        resultado:   r["resultado"].to_s,
        usuario:     r["usuario"].to_s,
        nota:        r["nota"].to_s,
        revisado_en: r["revisado_en"].to_s,
        nombre:      r["name_user"].to_s,
        ciudad:      r["carcel"].to_s,
      }
    end

    def self.esc(v) = ::Revisiones::Resumen.esc(v)
  end
end
