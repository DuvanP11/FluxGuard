# app/services/recaudos_deuda_service.rb
# Regla de deuda de Recaudos (Picash e Ida y Vuelta), compartida por:
#   - Api::RecaudosController        (portal + email)
#   - Api::ExportarController        (descarga del xlsx)
#
# ── Por qué existe ──────────────────────────────────────────────────────────
# Que un booking cierre con `recaudo_neto < 0` NO significa que el piloto nos
# deba: el recaudo se cobra contra su billetera Picash y él la salda después,
# normalmente con la plata que le entra los primeros días del mes siguiente.
# El portal juzgaba la deuda con el saldo AL CIERRE DEL PERÍODO consultado
# (31 del mes), y por eso reportaba como pérdida a pilotos que habían pagado
# el 1° o el 2°.
#
# Caso testigo: piloto 5d7ffed32cfe7c003dc2e87d (wallet 5d7ffed54eab8700527a5140).
# Cerró julio/2026 en −295.401,96 → el informe decía DEBE. El 1/ago recibió
# transferencias y quedó en positivo; al 5/ago su saldo era ~$2. No nos debía.
#
# ── La regla ────────────────────────────────────────────────────────────────
# 1. La deuda se juzga a la FECHA DE CORTE = día 5 del mes SIGUIENTE al mes de
#    `hasta` (si la deuda es de julio, tiene hasta el 5 de agosto para pagar).
#    Si ese día todavía no llegó, se usa el saldo de hoy.
# 2. Un booking está SALDADO si, en algún momento entre que se le cobró el
#    recaudo y la fecha de corte, la billetera del piloto volvió a cero o a
#    positivo. Eso es lo que quiere decir "si al 5 SIGUE con la deuda": no que
#    justo hoy esté en rojo, sino que nunca la haya tapado.
#
#    Sin esto, el mes en curso salía todo mal. El 2026-09-04, consultando
#    AGOSTO (cuyo plazo vencía al día siguiente, así que el corte era "hoy"),
#    el portal marcaba 4 bookings por 528.637: los recaudos de SEPTIEMBRE que
#    estaban en vuelo dejaban a los pilotos en rojo ese día y ese rojo se le
#    imputaba a los bookings de agosto. Luz Irene (5d7ffed32cfe7c003dc2e87d)
#    era el caso claro: cerró agosto pagando —el 3/sep quedó en +15— y su
#    saldo máximo después de los recaudos de agosto había llegado a +317.094,
#    pero arrastraba −157.941 de septiembre. Con este punto, agosto queda con
#    un único deudor real (el de Ida y Vuelta, 112.849) y julio no se mueve.
#
# 3. Ese rojo tiene que ser ATRIBUIBLE al recaudo. Si al corte al piloto le
#    queda un negativo menor al UMBRAL_ATRIBUCION (10%) de lo que se le cobró
#    de recaudo en el período, ese faltante es otra cosa — una comisión, un
#    redondeo — y no se cuenta. Caso real de julio/2026: Oscar Ramirez
#    (5d1c019405ec58005cb4054a) cerró el corte con −73 pesos sobre un recaudo
#    de 212.054 (0,03%): eso no es la deuda del recaudo.
# 4. Lo que se pierde NO es el recaudo del booking: es lo que el piloto todavía
#    arrastra en rojo. El saldo negativo al corte se REPARTE entre sus bookings
#    en deuda del período, del más reciente al más viejo, y cada uno se lleva
#    `min(recaudo, lo que quede por repartir)`. El booking sólo cuenta como
#    DEBE por esa parte.
#
# Por qué se reparte y no se compara booking por booking: la billetera es UNA
# sola y el saldo negativo es el mismo para todos sus bookings. Verificado
# sobre julio/2026 CO, comparar cada booking contra el saldo entero rompía por
# los dos lados:
#   · Luz Irene (5d7ffed32cfe7c003dc2e87d) debía 1.502.788 en 5 bookings pero
#     al 31/jul su saldo era -295.402: imputarle el saldo a cada booking
#     multiplicaba el faltante por 5.
#   · Wilmer (5bf9f1a77262a0005acbecdf) lleva -135.496 clavados desde el 31/jul
#     sin pagar, pero como ese negativo no alcanzaba a cubrir su recaudo de
#     164.400, un "sólo DEBE si lo cubre entero" lo dejaba en cero.
# Repartiendo y con el umbral, julio da 135.496 — ni los 1.879.242 de la regla
# vieja (que contaba el recaudo completo de todo el que cerrara el mes en rojo)
# ni cero, y con un único deudor real: Wilmer.
#
# Ojo con una limitación conocida: el saldo negativo al corte se atribuye
# íntegro a los bookings DEL PERÍODO CONSULTADO. Si el rojo viene de un recaudo
# de otro mes, se imputa igual acá. Acota bien en la práctica porque el corte
# cae apenas 5 días después del cierre.
module RecaudosDeudaService
  # Día del mes siguiente hasta el que el piloto tiene plazo para saldar.
  PLAZO_DIA = 5

  # Tolerancia en pesos para comparaciones de plata (redondeos de cents).
  EPSILON = 0.01

  # Proporción mínima del recaudo del período que tiene que representar el rojo
  # del piloto al corte para poder decir que ese rojo ES el recaudo. Por debajo
  # se asume que el faltante viene de otro cargo y el piloto queda saldado.
  UMBRAL_ATRIBUCION = 0.10

  # Estados de `estado_real`
  ESTADO_DEBE    = "DEBE".freeze
  ESTADO_SALDADO = "NO DEBE (saldado)".freeze

  # v3.3.200: recaudo INVERTIDO. El flujo le abonó el efectivo al piloto y se lo
  # descontó al comercio, al revés de lo que debe ser (cobrarle al piloto y
  # abonarle al comercio). Caso testigo: booking 6ab6e5c3c9cef1dbf88a05d7
  # (sep/2026): +535.180 al piloto y −535.180 al comercio el 02/10, nunca el
  # cobro. Mientras no se confirme que el piloto entregó el efectivo, el monto
  # es pérdida "por error de reporte" — entera, sin mirar el saldo del piloto
  # (su saldo positivo es justamente el abono equivocado). Cuando lo ajustan
  # entra el movimiento que falta y el booking deja de calzar en el patrón.
  ESTADO_ERROR_REPORTE = "ERROR DE REPORTE".freeze

  SIN_NOVEDAD_STATES    = ["AL DIA", ESTADO_SALDADO, "PAGADO DE MAS"].freeze
  CON_DIFERENCIA_STATES = [ESTADO_DEBE, "SIN RECAUDO", ESTADO_ERROR_REPORTE].freeze

  module_function

  # Fecha de corte (YYYY-MM-DD) para juzgar la deuda de un período que termina
  # en `hasta`: día 5 del mes siguiente. Si esa fecha es futura devuelve hoy,
  # porque no existe saldo posterior al último movimiento registrado.
  def fecha_corte(hasta)
    h     = Date.parse(hasta.to_s)
    sig   = h.next_month
    corte = Date.new(sig.year, sig.month, PLAZO_DIA)
    hoy   = Date.today
    (corte > hoy ? hoy : corte).strftime("%Y-%m-%d")
  rescue StandardError
    Date.today.strftime("%Y-%m-%d")
  end

  # ¿El plazo del período ya venció? (sirve para rotular la UI)
  def corte_vencido?(hasta)
    h   = Date.parse(hasta.to_s)
    sig = h.next_month
    Date.new(sig.year, sig.month, PLAZO_DIA) <= Date.today
  rescue StandardError
    false
  end

  # Etiqueta legible del corte: "05/08/2026"
  def corte_label(hasta)
    Date.parse(fecha_corte(hasta)).strftime("%d/%m/%Y")
  rescue StandardError
    ""
  end

  # Reparte el saldo negativo del piloto entre sus bookings en deuda y escribe,
  # por fila, cuánto de ese booking cuenta realmente como pérdida.
  #
  # Escribe dos claves por fila:
  #   campo_deuda  → pesos imputados a ESE booking (0 si el piloto ya saldó)
  #   campo_estado → "DEBE" si le tocó algo, si no el estado del booking
  #
  # Orden del reparto: del booking MÁS RECIENTE al más viejo. El rojo que queda
  # es lo último que no alcanzó a cubrir; los recaudos viejos ya los tapó con
  # las consignaciones que sí hizo.
  #
  # @param rows        [Array<Hash>] filas de UN período, ya con el saldo cargado
  # @param campo_saldo [String] "balance_corte" (pérdida) o "balance_actual" (hoy)
  # @param campo_cero  [String] clave con el instante en que la billetera volvió
  #   por última vez a cero/positivo dentro de la ventana ("ultimo_cero_corte" o
  #   "ultimo_cero_hoy"). Un booking cobrado ANTES de ese instante ya se saldó.
  def imputar!(rows, campo_saldo, campo_deuda, campo_estado, campo_cero)
    rows.group_by { |r| r["driver_id"].to_s }.each_value do |del_piloto|
      ultimo_cero = del_piloto.first[campo_cero].to_s

      candidatos = []
      del_piloto.each do |r|
        if invertido?(r)
          r[campo_deuda]  = r["recaudo_neto"].to_f.round(2)
          r[campo_estado] = ESTADO_ERROR_REPORTE
        elsif r["debe"].to_s != ESTADO_DEBE
          # AL DIA / PAGADO DE MAS / SIN RECAUDO no entran al reparto.
          r[campo_deuda]  = 0.0
          r[campo_estado] = r["debe"].to_s
        elsif saldado?(r["cobrado_en"], ultimo_cero)
          # Después de este recaudo la billetera volvió a cero: ya nos pagó.
          r[campo_deuda]  = 0.0
          r[campo_estado] = ESTADO_SALDADO
        else
          candidatos << r
        end
      end
      next if candidatos.empty?

      saldo = del_piloto.first[campo_saldo]
      # Sin wallet Picash no hay con qué desmentir al booking: sigue debiendo
      # todo. Con saldo >= 0 no queda nada por repartir.
      restante = saldo.nil? ? nil : [-saldo.to_f, 0.0].max

      # Umbral de atribución: un rojo despreciable frente a lo que se le cobró
      # de recaudo no es la deuda del recaudo.
      if restante
        recaudo_periodo = candidatos.sum { |r| r["recaudo_neto"].to_f.abs }
        restante = 0.0 if restante < recaudo_periodo * UMBRAL_ATRIBUCION
      end

      candidatos.sort_by { |r| r["fecha_servicio"].to_s }.reverse_each do |r|
        recaudo = r["recaudo_neto"].to_f.abs
        if restante.nil?
          imputada = recaudo
        else
          imputada = [recaudo, restante].min
          imputada = 0.0 if imputada < EPSILON
          restante = (restante - imputada).round(2)
        end
        r[campo_deuda]  = imputada.round(2)
        r[campo_estado] = imputada > EPSILON ? ESTADO_DEBE : ESTADO_SALDADO
      end
    end
    rows
  end

  # Recaudo invertido: el piloto sólo recibió abonos de recaudo (ningún cobro)
  # y el neto quedó a su favor. Ver ESTADO_ERROR_REPORTE.
  def invertido?(r)
    r["n_recaudos"].to_i.positive? && r["n_recaudos_negativos"].to_i.zero? &&
      r["recaudo_neto"].to_f > EPSILON
  end

  # ¿El recaudo de este booking ya se tapó? Sí cuando la billetera volvió a
  # cero/positivo DESPUÉS de que se lo cobraron. Las dos fechas vienen como
  # "YYYY-MM-DD HH:MM:SS" en hora Bogotá, así que se comparan como texto.
  def saldado?(cobrado_en, ultimo_cero)
    c = cobrado_en.to_s[0, 19]
    u = ultimo_cero.to_s[0, 19]
    return false if c.empty? || u.empty?
    u >= c
  end

  # Saldos Picash por piloto:
  #   { driver_id => { actual:, corte:, ultimo_cero_corte:, ultimo_cero_hoy: } }
  #
  # - actual: `wallet_accounts.balance`, la fuente autorizada del saldo de hoy.
  # - corte:  ese mismo saldo REBOBINADO — se le restan los movimientos
  #           posteriores al corte. Se calcula así (y no con
  #           `argMax(amount_after_transaction, created_at)`, que era lo que
  #           hacía el portal) porque hay transacciones que comparten
  #           `created_at` al segundo y el argMax desempata al azar: daba mal
  #           en ~24% de las cuentas con actividad reciente.
  # - ultimo_cero_*: la última vez que la billetera estuvo en cero o positivo,
  #           hasta el corte y hasta hoy respectivamente. Con eso se sabe qué
  #           recaudos ya se taparon (ver #saldado?).
  #
  # ⚠️ `wallet_accounts` guarda UNA FILA POR VERSIÓN del documento, igual que
  # `wallet_account_transactions`. Sin el GROUP BY de abajo, un piloto con
  # actividad reciente suma varias fotos históricas de la misma billetera: el
  # 2026-09-04 la cuenta 5d7ffed54eab8700527a5140 tenía 4 versiones
  # (−249.741, +15, −249.741, −157.941) y la suma ingenua daba −657.408 cuando
  # el saldo real era −157.941. Eso inflaba las pérdidas del informe.
  #
  # El corte se compara en hora Bogotá para que "hasta las 23:59:59 del 5" sea
  # el 5 local, no el 5 UTC. El ledger se escanea desde `desde` (el inicio del
  # período consultado): ningún recaudo del período pudo cobrarse antes.
  def balances_picash(ch, driver_ids, corte, desde)
    return {} if driver_ids.nil? || driver_ids.empty?

    esc      = ->(v) { QueriesService.lit(v) }
    ids_csv  = driver_ids.map { |id| "'#{esc.(id)}'" }.join(",")
    corte_es = esc.(corte.to_s)
    desde_es = esc.(desde.to_s)

    sql = <<~SQL
      WITH
          picash_wallets AS (
              SELECT
                  _id                    AS account_id,
                  any(passenger_id)      AS driver_id,
                  argMax(toFloat64OrNull(JSONExtractString(balance, 'cents')) / 100, updated_at) AS balance_now
              FROM picapmongoprod.wallet_accounts
              WHERE type_cd = 0
                AND passenger_id IN (#{ids_csv})
              GROUP BY _id
          ),
          movimientos AS (
              SELECT account_id, created_at, monto, aat, len_aat
              FROM (
                  SELECT
                      account_id,
                      created_at,
                      toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100                   AS monto,
                      toFloat64OrNull(JSONExtractString(amount_after_transaction, 'cents')) / 100 AS aat,
                      length(amount_after_transaction)                                           AS len_aat,
                      ROW_NUMBER() OVER (PARTITION BY _id ORDER BY _sdc_batched_at DESC) AS rn
                  FROM picapmongoprod.wallet_account_transactions
                  WHERE account_id IN (SELECT account_id FROM picash_wallets)
                    AND created_at >= toDateTime('#{desde_es} 00:00:00', 'America/Bogota')
              )
              WHERE rn = 1
          ),
          agregado AS (
              SELECT
                  account_id,
                  sumIf(monto, created_at > toDateTime('#{corte_es} 23:59:59', 'America/Bogota')) AS delta,
                  maxIf(created_at, len_aat > 2 AND aat >= -0.01
                        AND created_at <= toDateTime('#{corte_es} 23:59:59', 'America/Bogota'))   AS cero_corte,
                  maxIf(created_at, len_aat > 2 AND aat >= -0.01)                                 AS cero_hoy
              FROM movimientos
              GROUP BY account_id
          )
      SELECT
          pw.driver_id                                         AS driver_id,
          round(sum(pw.balance_now), 2)                        AS balance_actual,
          round(sum(pw.balance_now - coalesce(a.delta, 0)), 2) AS balance_corte,
          toString(toTimeZone(max(a.cero_corte), 'America/Bogota')) AS ultimo_cero_corte,
          toString(toTimeZone(max(a.cero_hoy),   'America/Bogota')) AS ultimo_cero_hoy
      FROM picash_wallets pw
      LEFT JOIN agregado a ON a.account_id = pw.account_id
      GROUP BY pw.driver_id
    SQL

    ch.query(sql, timeout: 120).each_with_object({}) do |r, h|
      h[r["driver_id"]] = {
        actual:            r["balance_actual"].nil? ? nil : r["balance_actual"].to_f,
        corte:             r["balance_corte"].nil?  ? nil : r["balance_corte"].to_f,
        # Un piloto que nunca estuvo en cero en la ventana viene con la fecha
        # cero de ClickHouse (1970-01-01): no es "volvió a cero", es "nunca".
        ultimo_cero_corte: fecha_util(r["ultimo_cero_corte"]),
        ultimo_cero_hoy:   fecha_util(r["ultimo_cero_hoy"]),
      }
    end
  rescue StandardError => e
    Rails.logger.warn("[RecaudosDeudaService#balances_picash] #{e.message}")
    {}
  end

  # maxIf sin coincidencias devuelve la fecha cero de ClickHouse, que como
  # texto ordenaría antes que cualquier cobro real — pero conviene descartarla
  # explícitamente en vez de confiar en la comparación.
  def fecha_util(valor)
    v = valor.to_s[0, 19]
    return nil if v.empty? || v.start_with?("1970-01-01", "0000-00-00")
    v
  end

  # Aplica saldos + imputación de deuda a las filas de Q_RECAUDOS_DETALLE,
  # in place. Devuelve las mismas filas.
  #
  # Deja en cada fila:
  #   balance_actual   saldo Picash de hoy
  #   balance_corte    saldo Picash a la fecha de corte
  #   deuda_imputada   pesos que ESTE booking aporta a la pérdida del período
  #   estado_real      DEBE / NO DEBE (saldado) / AL DIA / PAGADO DE MAS / ERROR DE REPORTE
  #   deuda_hoy        lo mismo que deuda_imputada pero con el saldo de HOY;
  #                    la diferencia entre ambas es lo que el piloto recuperó
  #                    después de vencido el plazo (lo usa el mes anterior).
  def enriquecer!(ch, rows, desde, hasta)
    corte      = fecha_corte(hasta)
    driver_ids = rows.map { |r| r["driver_id"].to_s }.uniq.reject(&:empty?)
    balances   = balances_picash(ch, driver_ids, corte, desde)

    rows.each do |r|
      b = balances[r["driver_id"].to_s] || {}
      r["balance_actual"]    = b[:actual]
      r["balance_corte"]     = b[:corte]
      r["ultimo_cero_corte"] = b[:ultimo_cero_corte]
      r["ultimo_cero_hoy"]   = b[:ultimo_cero_hoy]
    end

    imputar!(rows, "balance_corte",  "deuda_imputada", "estado_real", "ultimo_cero_corte")
    imputar!(rows, "balance_actual", "deuda_hoy",      "estado_hoy",  "ultimo_cero_hoy")
    rows
  end
end
