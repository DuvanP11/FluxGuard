# app/services/alerta_saldos/revisiones.rb
# Revisiones manuales del módulo Alerta Saldos ("Sin Novedad / Con Novedad").
#
# Mismo contrato que Conducta::Revisiones, sobre la lógica común de
# Revisiones::Resumen. La diferencia de fondo es que acá NO se silencia:
# una billetera con saldo alto sigue apareciendo en el reporte por más veces
# que se la haya marcado sin novedad. La racha se calcula igual porque el
# resumen analítico la muestra, pero nadie se cae del listado por ella.
#
# El caso es (account_id, caso_fecha) donde caso_fecha es la fecha del último
# movimiento: si la billetera se vuelve a mover, es un caso nuevo y hay que
# revisarlo de nuevo.
#
# Degrada con gracia: si la tabla todavía no existe
# (db/clickhouse/dashboard_alerta_saldos_revisiones.sql), la lectura devuelve
# nil y el módulo sigue funcionando sin marcas.

module AlertaSaldos
  module Revisiones
    TABLA     = "picapmongoprod.dashboard_alerta_saldos_revisiones".freeze
    CACHE_KEY = "alerta_saldos_revisiones_v1".freeze
    CACHE_TTL = 30             # seg — el módulo se recarga a mano; 30s alcanza

    RESULTADOS = ::Revisiones::Resumen::RESULTADOS

    # ── Escritura ────────────────────────────────────────────────────────────
    # Una revisión por (account_id, caso_fecha): re-marcar el mismo caso
    # sobrescribe (ReplacingMergeTree), no suma otra revisión.
    def self.registrar(account_id:, caso_fecha:, resultado:, usuario:,
                       titular: "", tipo_usuario: "", tipo_billetera: "",
                       pais: "", moneda: "", saldo: 0, nota: "")
      ClickhouseClient.query(<<~SQL)
        INSERT INTO #{TABLA}
          (account_id, caso_fecha, resultado, titular, tipo_usuario, tipo_billetera,
           pais, moneda, saldo, usuario, nota, revisado_en)
        VALUES
          ('#{esc(account_id)}', toDate('#{esc(caso_fecha)}'), '#{esc(resultado)}',
           '#{esc(titular)}', '#{esc(tipo_usuario)}', '#{esc(tipo_billetera)}',
           '#{esc(pais)}', '#{esc(moneda)}', #{saldo.to_f},
           '#{esc(usuario)}', '#{esc(nota)}', now())
      SQL
      Rails.cache.delete(CACHE_KEY)
      true
    end

    # ── Lectura ──────────────────────────────────────────────────────────────
    # Devuelve NIL si la tabla no está disponible (no []) para que el front
    # pueda distinguir "nadie revisó nada todavía" de "falta correr el DDL".
    def self.historial
      Rails.cache.fetch(CACHE_KEY, expires_in: CACHE_TTL.seconds) do
        ClickhouseClient.query(<<~SQL)
          SELECT account_id,
                 toString(caso_fecha)                             AS caso_fecha,
                 resultado,
                 titular,
                 tipo_usuario,
                 tipo_billetera,
                 pais,
                 moneda,
                 saldo,
                 usuario,
                 nota,
                 formatDateTime(revisado_en, '%Y-%m-%d %H:%i:%S') AS revisado_en
          FROM #{TABLA} FINAL
          ORDER BY account_id, caso_fecha
          LIMIT 200000
        SQL
      end
    rescue => e
      Rails.logger.warn("[AlertaSaldos::Revisiones] historial no disponible: #{e.class}: #{e.message}")
      nil
    end

    def self.disponible? = !historial.nil?

    # { account_id => { sin_novedad:, con_novedad:, racha_sin_novedad:,
    #                   ultimo_resultado:, ultimo_caso:, ultimo_usuario:,
    #                   ultima_nota:, nombre:, por_caso: { fecha => {...} } } }
    def self.resumen_por_cuenta(rows = historial)
      normalizadas = normalizar(rows)
      resumen      = ::Revisiones::Resumen.por_sujeto(normalizadas)

      # Revisiones::Resumen solo arrastra los campos que son comunes a todos
      # los módulos (:nombre y :ciudad). Tipo de usuario y de billetera son
      # propios de este, así que se recuperan acá del último registro que los
      # traiga — las primeras revisiones pueden haberse guardado sin ellos.
      por_cuenta = normalizadas.group_by { |r| r[:sujeto] }
      resumen.each do |cuenta, v|
        ordenadas = por_cuenta[cuenta].sort_by { |r| [r[:orden].to_s, r[:revisado_en].to_s] }
        v[:tipo_usuario]   = ::Revisiones::Resumen.ultimo_no_vacio(ordenadas, :tipo_usuario)
        v[:tipo_billetera] = ::Revisiones::Resumen.ultimo_no_vacio(ordenadas, :tipo_billetera)
      end
      resumen
    end

    # Listas del módulo, ya listas para pintar.
    #   blanca → última revisión 'sin_novedad'
    #   negra  → al menos una revisión 'con_novedad'
    def self.listas(resumen = resumen_por_cuenta)
      ::Revisiones::Resumen.listas(resumen) do |fila, v|
        fila.merge(
          account_id:      fila[:sujeto],
          titular:         fila[:nombre],
          tipo_usuario:    v[:tipo_usuario].to_s,
          tipo_billetera:  v[:tipo_billetera].to_s,
          pais:            fila[:ciudad],          # Resumen guarda el país en :ciudad
          ultima_revision: fila[:ultimo_caso],
        )
      end
    end

    # Lo que consume el resumen analítico del módulo: cuántas de las filas que
    # se están mostrando ya fueron marcadas, y cómo.
    #   filas → array de hashes con :account_id y :fecha_ultimo_mov_iso
    #
    # Se indexa por el CASO completo (billetera + fecha), no solo por la
    # billetera: hoy la query devuelve una fila por billetera, pero indexar por
    # account_id daba por sentado eso en silencio y dos filas de la misma cuenta
    # se pisaban entre sí.
    def self.clave_caso(account_id, fecha) = "#{account_id}|#{fecha}"

    def self.estado_de(filas, resumen = resumen_por_cuenta)
      filas.each_with_object({}) do |f, h|
        v = resumen[f[:account_id].to_s]
        next unless v
        # La marca vale para el caso puntual: si la billetera se movió después
        # de la última revisión, el caso es nuevo y vuelve a quedar pendiente.
        caso = v[:por_caso][f[:fecha_ultimo_mov_iso].to_s]
        h[clave_caso(f[:account_id], f[:fecha_ultimo_mov_iso])] = {
          resultado:         caso ? caso[:resultado] : "",
          usuario:           caso ? caso[:usuario]   : "",
          nota:              caso ? caso[:nota]      : "",
          revisado_en:       caso ? caso[:revisado_en] : "",
          vigente:           !caso.nil?,
          sin_novedad:       v[:sin_novedad],
          con_novedad:       v[:con_novedad],
          racha_sin_novedad: v[:racha_sin_novedad],
          ultimo_resultado:  v[:ultimo_resultado],
          ultimo_caso:       v[:ultimo_caso],
        }
      end
    end

    def self.esc(v) = ::Revisiones::Resumen.esc(v)

    # ── Interno ──────────────────────────────────────────────────────────────

    # Revisiones::Resumen espera :sujeto/:caso/:orden/:nombre/:ciudad. Acá el
    # sujeto es la billetera, el caso es la fecha del último movimiento y el
    # país viaja en :ciudad (que es el campo genérico de ubicación del módulo
    # compartido). Los dos campos propios —tipo de usuario y de billetera— se
    # pasan aparte y se recuperan del último registro no vacío.
    def self.normalizar(rows)
      Array(rows).map do |r|
        {
          sujeto:         r["account_id"].to_s,
          caso:           r["caso_fecha"].to_s,
          orden:          r["caso_fecha"].to_s,
          resultado:      r["resultado"].to_s,
          usuario:        r["usuario"].to_s,
          nota:           r["nota"].to_s,
          revisado_en:    r["revisado_en"].to_s,
          nombre:         r["titular"].to_s,
          ciudad:         r["pais"].to_s,
          tipo_usuario:   r["tipo_usuario"].to_s,
          tipo_billetera: r["tipo_billetera"].to_s,
        }
      end
    end
  end
end
