# app/services/creacion_dinero/revisiones.rb
# Revisiones manuales del módulo Creación de Dinero ("Sin Novedad / Con Novedad").
#
# Mismo contrato que AlertaSaldos::Revisiones, sobre la lógica común de
# Revisiones::Resumen. El CASO es la transacción creada desde Trump (tx_id) y
# el SUJETO que acumula el historial es el usuario dueño de la billetera
# (passenger_id; para billeteras de compañía, el account_id). Así, marcar una
# transacción "Con Novedad" mete al usuario en la lista negra y todas sus
# creaciones de dinero futuras salen con la alerta puesta.
#
# No se silencia: cada creación de dinero sigue apareciendo por más veces que
# se haya marcado al usuario sin novedad. La racha se calcula igual porque el
# resumen la muestra.
#
# Degrada con gracia: si la tabla todavía no existe
# (db/clickhouse/dashboard_creacion_dinero_revisiones.sql), la lectura devuelve
# nil y el módulo sigue funcionando sin marcas ni listas.

module CreacionDinero
  module Revisiones
    TABLA     = "picapmongoprod.dashboard_creacion_dinero_revisiones".freeze
    CACHE_KEY = "creacion_dinero_revisiones_v1".freeze
    CACHE_TTL = 30             # seg — el módulo se recarga a mano; 30s alcanza

    RESULTADOS = ::Revisiones::Resumen::RESULTADOS

    # ── Escritura ────────────────────────────────────────────────────────────
    # Una revisión por (sujeto_id, tx_id): re-marcar la misma transacción
    # sobrescribe (ReplacingMergeTree), no suma otra revisión.
    def self.registrar(sujeto_id:, tx_id:, tx_fecha:, resultado:, usuario:,
                       nombre: "", tipo_usuario: "", documento: "", telefono: "",
                       email: "", imei: "", pais: "", moneda: "", tipo_tx: "",
                       valor: 0, nota: "")
      ClickhouseClient.query(<<~SQL)
        INSERT INTO #{TABLA}
          (sujeto_id, tx_id, tx_fecha, resultado, nombre, tipo_usuario, documento,
           telefono, email, imei, pais, moneda, tipo_tx, valor, usuario, nota, revisado_en)
        VALUES
          ('#{esc(sujeto_id)}', '#{esc(tx_id)}', toDate('#{esc(tx_fecha)}'), '#{esc(resultado)}',
           '#{esc(nombre)}', '#{esc(tipo_usuario)}', '#{esc(documento)}',
           '#{esc(telefono)}', '#{esc(email)}', '#{esc(imei)}', '#{esc(pais)}', '#{esc(moneda)}',
           '#{esc(tipo_tx)}', #{valor.to_f}, '#{esc(usuario)}', '#{esc(nota)}', now())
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
          SELECT sujeto_id,
                 tx_id,
                 toString(tx_fecha)                               AS tx_fecha,
                 resultado,
                 nombre,
                 tipo_usuario,
                 documento,
                 telefono,
                 email,
                 imei,
                 pais,
                 moneda,
                 tipo_tx,
                 valor,
                 usuario,
                 nota,
                 formatDateTime(revisado_en, '%Y-%m-%d %H:%i:%S') AS revisado_en
          FROM #{TABLA} FINAL
          ORDER BY sujeto_id, tx_fecha, tx_id
          LIMIT 200000
        SQL
      end
    rescue => e
      Rails.logger.warn("[CreacionDinero::Revisiones] historial no disponible: #{e.class}: #{e.message}")
      nil
    end

    def self.disponible? = !historial.nil?

    # { sujeto_id => { sin_novedad:, con_novedad:, racha_sin_novedad:,
    #                  ultimo_resultado:, ultimo_caso:, ultimo_usuario:,
    #                  ultima_nota:, nombre:, por_caso: { tx_id => {...} } } }
    def self.resumen_por_sujeto(rows = historial)
      normalizadas = normalizar(rows)
      resumen      = ::Revisiones::Resumen.por_sujeto(normalizadas)

      # Revisiones::Resumen solo arrastra :nombre y :ciudad. Los identificadores
      # del usuario son propios de este módulo, así que se recuperan acá del
      # último registro que los traiga.
      por_sujeto = normalizadas.group_by { |r| r[:sujeto] }
      resumen.each do |sujeto, v|
        ordenadas = por_sujeto[sujeto].sort_by { |r| [r[:orden].to_s, r[:revisado_en].to_s] }
        %i[tipo_usuario documento telefono email imei moneda].each do |campo|
          v[campo] = ::Revisiones::Resumen.ultimo_no_vacio(ordenadas, campo)
        end
        v[:valor_con_novedad] = ordenadas.select { |r| r[:resultado] == "con_novedad" }.sum { |r| r[:valor].to_f }.round(2)
        # El "último caso" de Resumen es el tx_id; para las listas sirve más la
        # fecha de esa transacción.
        v[:ultimo_caso_fecha] = ordenadas.last[:tx_fecha].to_s
      end
      resumen
    end

    # Listas del módulo, ya listas para pintar.
    #   blanca → última revisión 'sin_novedad'
    #   negra  → al menos una revisión 'con_novedad'
    def self.listas(resumen = resumen_por_sujeto)
      ::Revisiones::Resumen.listas(resumen) do |fila, v|
        fila.merge(
          sujeto_id:          fila[:sujeto],
          tipo_usuario:       v[:tipo_usuario].to_s,
          documento:          v[:documento].to_s,
          telefono:           v[:telefono].to_s,
          email:              v[:email].to_s,
          imei:               v[:imei].to_s,
          moneda:             v[:moneda].to_s,
          pais:               fila[:ciudad],          # Resumen guarda el país en :ciudad
          valor_con_novedad:  v[:valor_con_novedad].to_f,
          ultima_revision:    v[:ultimo_caso_fecha].to_s,
        )
      end
    end

    # Estado de revisión de cada fila mostrada, indexado por tx_id.
    #   filas → array de hashes con :tx_id y :sujeto_id
    #
    # `resultado` es la marca de ESA transacción; `con_novedad`/`sin_novedad`
    # es el acumulado del usuario, que es lo que dispara la alerta de lista
    # negra aunque la transacción puntual no esté revisada.
    def self.estado_de(filas, resumen = resumen_por_sujeto)
      filas.each_with_object({}) do |f, h|
        v = resumen[f[:sujeto_id].to_s]
        next unless v
        caso = v[:por_caso][f[:tx_id].to_s]
        h[f[:tx_id].to_s] = {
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
          lista:             lista_de(v),
        }
      end
    end

    # 'negra' | 'blanca' | '' — la alerta que se pinta en cada fila del usuario.
    def self.lista_de(v)
      return "negra"  if v[:con_novedad].to_i.positive?
      return "blanca" if v[:ultimo_resultado] == "sin_novedad"
      ""
    end

    def self.esc(v) = ::Revisiones::Resumen.esc(v)

    # ── Interno ──────────────────────────────────────────────────────────────

    # Revisiones::Resumen espera :sujeto/:caso/:orden/:nombre/:ciudad. Acá el
    # sujeto es el usuario, el caso es la transacción, el orden es la fecha de
    # la transacción (con el tx_id de desempate: varias creaciones el mismo
    # día) y el país viaja en :ciudad.
    def self.normalizar(rows)
      Array(rows).map do |r|
        {
          sujeto:       r["sujeto_id"].to_s,
          caso:         r["tx_id"].to_s,
          orden:        "#{r['tx_fecha']}|#{r['revisado_en']}",
          resultado:    r["resultado"].to_s,
          usuario:      r["usuario"].to_s,
          nota:         r["nota"].to_s,
          revisado_en:  r["revisado_en"].to_s,
          nombre:       r["nombre"].to_s,
          ciudad:       r["pais"].to_s,
          tipo_usuario: r["tipo_usuario"].to_s,
          documento:    r["documento"].to_s,
          telefono:     r["telefono"].to_s,
          email:        r["email"].to_s,
          imei:         r["imei"].to_s,
          moneda:       r["moneda"].to_s,
          valor:        r["valor"].to_f,
          tx_fecha:     r["tx_fecha"].to_s,
        }
      end
    end
  end
end
