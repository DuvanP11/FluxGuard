# app/services/extractos_picash_service.rb
# v3.3.165 — Extractos Picash: estado de cuenta de una billetera (estilo extracto
# bancario) armado desde ClickHouse.
#
# Port de api/extracto.py del repo DuvanP11/examples_extracto_bank, que corría en
# Vercel: desde allá no se llega a ClickHouse, así que el módulo pasa a vivir en el
# portal, que ya tiene el acceso.
#
# De dónde sale cada dato:
#   · Titular             → passengers (por passenger_id)
#   · Billetera y saldo   → wallet_accounts (campo `balance`, ver memoria: manda ese, no argMax)
#   · Número de cuenta    → bank_accounts de la cuenta usada en el ÚLTIMO retiro
#                           (DaviplataCashOut más reciente con cents < 0 y status >= 0)
#   · Movimientos         → wallet_account_transactions por account_id, dedup por _id
#                           con argMax(_sdc_batched_at): la réplica guarda una fila por
#                           versión del documento y created_at no cambia entre versiones.
#   · Valor               → amount.cents / 100 CON SIGNO. Nunca abs(): el signo es lo
#                           único que separa un cargo de su reembolso.
#   · Saldo por fila      → amount_after_transaction (lo que registró la billetera).
#   · Pagos RRHH          → _type = WalletAccountTransactionBatchDispersion.
#   · Rechazados          → status_cd = -1: se muestran, no mueven saldo.
#
# Se acepta el id del usuario, el de la billetera o los dos: el que falte se
# resuelve por wallet_accounts.
class ExtractosPicashService
  HEX24 = /\A[0-9a-f]{24}\z/.freeze
  TIPO_RRHH = "WalletAccountTransactionBatchDispersion".freeze
  TIPO_CASHOUT = "WalletAccountDriverBalanceTransactionDaviplataCashOut".freeze

  # _type → [etiqueta si es cargo, etiqueta si es abono]
  ETIQUETAS = {
    TIPO_CASHOUT                                            => ["RETIRO A CUENTA BANCARIA", "REEMBOLSO RETIRO RECHAZADO"],
    TIPO_RRHH                                               => ["PAGO NÓMINA RRHH", "PAGO NÓMINA RRHH"],
    "WalletAccountSendMoneyTransaction"                     => ["TRANSFERENCIA ENVIADA", "TRANSFERENCIA RECIBIDA"],
    "WalletAccountTransactionPocketConciliation"            => ["CONCILIACIÓN DE BOLSILLO", "CONCILIACIÓN DE BOLSILLO"],
    "WalletAccountTransactionDirectPayment"                 => ["PAGO DIRECTO", "PAGO DIRECTO"],
    "WalletAccountTransactionBookingPassengerCharge"        => ["COBRO DE SERVICIO", "COBRO DE SERVICIO"],
    "WalletAccountTransactionDriverRecharge"                => ["RECARGA", "RECARGA"],
    "WalletAccountTransactionChargeMoney"                   => ["CARGA DE SALDO", "CARGA DE SALDO"],
    "WalletAccountTransactionPenaltyCancel"                 => ["PENALIDAD POR CANCELACIÓN", "PENALIDAD POR CANCELACIÓN"],
    "WalletAccountTransactionPenaltyCancelRefund"           => ["DEVOLUCIÓN PENALIDAD", "DEVOLUCIÓN PENALIDAD"],
    "WalletAccountTransactionPenaltyCancelPayment"          => ["PENALIDAD POR CANCELACIÓN", "DEVOLUCIÓN PENALIDAD"],
    "WalletAccountTransactionPromoCampaign"                 => ["REVERSIÓN PAGO CAMPAÑA", "PAGO DE CAMPAÑA"],
    "WalletAccountTransactionBookingDriverPayment"          => ["PAGO DE SERVICIO", "PAGO DE SERVICIO"],
    "WalletAccountTransactionBookingHelpBonus"              => ["BONO DE AYUDA", "BONO DE AYUDA"],
    "WalletAccountTransactionBookingDriverIncentive"        => ["INCENTIVO", "INCENTIVO"],
    "WalletAccountTransactionBookingDriverRetention"        => ["RETENCIÓN", "RETENCIÓN"],
    "WalletAccountTransactionPromoCodeSingleUse"            => ["CÓDIGO PROMOCIONAL", "CÓDIGO PROMOCIONAL"],
    "WalletAccountTransactionPromoCodeMultipleUse"          => ["CÓDIGO PROMOCIONAL", "CÓDIGO PROMOCIONAL"],
    "WalletAccountTransactionDriverProPlanCheckout"         => ["PLAN PRO", "PLAN PRO"],
  }.freeze

  class << self
    def ch
      ClickhouseClient
    end

    # Devuelve el extracto completo (hash serializable). Lanza ArgumentError si
    # no se puede resolver la billetera.
    def construir(passenger: nil, wallet: nil, desde: nil, hasta: nil)
      passenger, wallet = resolver_ids(passenger, wallet)
      cab  = ch.query(sql_cabecera(passenger, wallet), timeout: 60).first || {}
      movs = normalizar(ch.query(sql_transacciones(wallet), timeout: 120))
      hasta ||= Date.today.strftime("%Y-%m-%d")
      {
        generado:     Time.now.strftime("%Y-%m-%dT%H:%M:%S"),
        fuente:       "clickhouse",
        passenger_id: passenger,
        wallet_id:    wallet,
        periodo:      { desde: desde, hasta: hasta },
        titular: {
          nombre:           cab["nombre"].to_s,
          documento:        cab["documento"].to_s,
          telefono:         cab["telefono"].to_s,
          email:            cab["email"].to_s,
          usuario_creado:   cab["usuario_creado"],
          billetera_creada: cab["billetera_creada"],
        },
        cuenta: {
          banco:  cab["banco"].to_s,
          tipo:   cab["tipo_cuenta"].to_s,
          numero: cab["numero_cuenta"].to_s,
          ultimo_retiro:   { consecutivo: cab["ultimo_retiro_consecutivo"], fecha: cab["ultimo_retiro_fecha"] },
          saldo_billetera: parsear_monto(cab["balance_raw"]).first,
        },
        resumen:     resumen(movs, desde, hasta),
        movimientos: movs,
      }
    end

    # v3.3.166: búsqueda de la cuenta por distintos criterios. Devuelve hasta 10
    # candidatos [{passenger_id, wallet_id, nombre, documento, telefono, email,
    # saldo}] para que el usuario elija cuando hay más de uno.
    #
    # Documento / celular / correo se buscan SOLO en passengers_w_data (la misma
    # fuente que Consulta de Datos). ⚠️ NO en passengers: ahí fiscal_number,
    # phone y email traen relleno (9999999999 / Passenger@picap.co) en muchísimas
    # cuentas, y buscar por ese valor devolvía 10 personas ajenas (verificado
    # 2026-09-18). El celular se compara solo por dígitos, con y sin indicativo
    # (57): el teléfono se guarda con formatos distintos según por dónde entró.
    TIPOS_BUSQUEDA = %w[id_usuario id_picash celular documento correo].freeze

    def buscar(tipo, valor)
      valor = valor.to_s.strip
      raise ArgumentError, "Ingresá un valor para buscar" if valor.empty?
      v = QueriesService.lit(valor)
      cond =
        case tipo.to_s
        when "id_usuario"
          raise ArgumentError, "El ID de usuario es un hex de 24 caracteres" unless valor.downcase.match?(HEX24)
          "p._id = '#{valor.downcase}'"
        when "id_picash"
          raise ArgumentError, "El ID de la billetera es un hex de 24 caracteres" unless valor.downcase.match?(HEX24)
          "wa._id = '#{valor.downcase}'"
        when "documento"
          "trim(toString(pwd.cod_identification)) = '#{v}'"
        when "correo"
          "lower(trim(toString(pwd.txt_email))) = '#{v.downcase}'"
        when "celular"
          d = valor.gsub(/\D/, "")
          raise ArgumentError, "El celular debe tener dígitos" if d.empty?
          d10 = d.length > 10 ? d[-10..] : d
          "replaceRegexpAll(toString(pwd.txt_phone), '[^0-9]', '') IN ('#{d}', '#{d10}', '57#{d10}')"
        else
          raise ArgumentError, "Tipo de búsqueda inválido: #{tipo}"
        end

      ch.query(<<~SQL, timeout: 60).map do |r|
        SELECT
            p._id                                              AS passenger_id,
            ifNull(wa._id, '')                                 AS wallet_id,
            ifNull(p.name, '')                                 AS nombre,
            ifNull(toString(pwd.cod_identification), toString(p.fiscal_number)) AS documento,
            ifNull(toString(pwd.txt_phone), toString(p.phone)) AS telefono,
            ifNull(pwd.txt_email, p.email)                     AS email,
            wa.balance                                         AS balance_raw,
            toString(toTimeZone(p.created_at, 'America/Bogota')) AS usuario_creado
        FROM picapmongoprod.passengers p FINAL
        LEFT JOIN picapmongoprod.passengers_w_data pwd ON pwd._id = p._id
        LEFT JOIN picapmongoprod.wallet_accounts wa FINAL ON wa.passenger_id = p._id
        WHERE #{cond}
        ORDER BY p.created_at
        LIMIT 10
      SQL
        {
          passenger_id: r["passenger_id"], wallet_id: r["wallet_id"], nombre: r["nombre"],
          documento: r["documento"].to_s, telefono: r["telefono"].to_s, email: r["email"].to_s,
          saldo: parsear_monto(r["balance_raw"]).first, usuario_creado: r["usuario_creado"],
        }
      end
    end

    # Con uno solo de los dos ids, busca el otro en wallet_accounts.
    def resolver_ids(passenger, wallet)
      passenger = passenger.to_s.strip.downcase
      wallet    = wallet.to_s.strip.downcase
      passenger = "" unless passenger.match?(HEX24)
      wallet    = "" unless wallet.match?(HEX24)
      raise ArgumentError, "Indicá el ID del usuario o el ID de la billetera (hex de 24 caracteres)" if passenger.empty? && wallet.empty?

      if wallet.empty?
        row = ch.query(<<~SQL, timeout: 30).first
          SELECT _id FROM picapmongoprod.wallet_accounts FINAL
          WHERE passenger_id = '#{passenger}' ORDER BY created_at LIMIT 1
        SQL
        raise ArgumentError, "El usuario #{passenger} no tiene billetera en wallet_accounts" if row.nil?
        wallet = row["_id"].to_s
      elsif passenger.empty?
        row = ch.query(<<~SQL, timeout: 30).first
          SELECT toString(passenger_id) AS pid FROM picapmongoprod.wallet_accounts FINAL
          WHERE _id = '#{wallet}' LIMIT 1
        SQL
        raise ArgumentError, "No existe la billetera #{wallet}" if row.nil?
        passenger = row["pid"].to_s
      end
      [passenger, wallet]
    end

    def sql_transacciones(wallet)
      <<~SQL
        SELECT
            _id,
            argMax(_type, _sdc_batched_at)                                   AS _type,
            toString(toTimeZone(any(created_at), 'America/Bogota'))          AS created_bog,
            argMax(amount, _sdc_batched_at)                                  AS amount,
            argMax(amount_after_transaction, _sdc_batched_at)                AS amount_after_transaction,
            argMax(status_cd, _sdc_batched_at)                               AS status_cd,
            argMax(description, _sdc_batched_at)                             AS description,
            argMax(concept, _sdc_batched_at)                                 AS concept,
            argMax(message, _sdc_batched_at)                                 AS message,
            argMax(consecutive, _sdc_batched_at)                             AS consecutive,
            argMax(booking_id, _sdc_batched_at)                              AS booking_id,
            argMax(daviplata_response, _sdc_batched_at)                      AS daviplata_response,
            argMax(reference, _sdc_batched_at)                               AS reference
        FROM picapmongoprod.wallet_account_transactions
        WHERE account_id = '#{wallet}'
        GROUP BY _id
        ORDER BY created_bog, _id
      SQL
    end

    def sql_cabecera(passenger, wallet)
      <<~SQL
        SELECT
            p.name                                                    AS nombre,
            -- v3.3.166: documento/celular/correo desde passengers_w_data; en
            -- passengers vienen con relleno (9999999999) en muchas cuentas.
            ifNull(toString(pwd.cod_identification), toString(p.fiscal_number)) AS documento,
            ifNull(toString(pwd.txt_phone), toString(p.phone))        AS telefono,
            ifNull(pwd.txt_email, p.email)                            AS email,
            toString(toTimeZone(p.created_at, 'America/Bogota'))      AS usuario_creado,
            toString(toTimeZone(wa.created_at, 'America/Bogota'))     AS billetera_creada,
            wa.balance                                                AS balance_raw,
            ur.consecutive                                            AS ultimo_retiro_consecutivo,
            toString(toTimeZone(ur.created_at, 'America/Bogota'))     AS ultimo_retiro_fecha,
            ifNull(bk.name, '')                                       AS banco,
            if(ba.type_cd = 2, 'Depósito electrónico', ifNull(bat.name, '')) AS tipo_cuenta,
            ifNull(ba.number, '')                                     AS numero_cuenta
        FROM (SELECT '#{passenger}' AS pid, '#{wallet}' AS wid) k
        LEFT JOIN picapmongoprod.passengers p FINAL ON p._id = k.pid
        LEFT JOIN picapmongoprod.passengers_w_data pwd ON pwd._id = k.pid
        LEFT JOIN picapmongoprod.wallet_accounts wa FINAL ON wa._id = k.wid
        LEFT JOIN (
            SELECT account_id, consecutive, created_at, bank_account_id
            FROM picapmongoprod.wallet_account_transactions
            WHERE account_id = '#{wallet}'
              AND _type = '#{TIPO_CASHOUT}'
              AND toFloat64OrZero(JSONExtractString(amount, 'cents')) < 0
              AND status_cd >= 0
            ORDER BY created_at DESC
            LIMIT 1
        ) ur ON ur.account_id = k.wid
        LEFT JOIN picapmongoprod.bank_accounts ba ON ba._id = ur.bank_account_id
        LEFT JOIN picapmongoprod.bank_account_types bat ON bat._id = ba.bank_account_type_id
        LEFT JOIN picapmongoprod.banks bk ON bk._id = ba.bank_id
      SQL
    end

    # `amount` crudo → [valor en pesos con signo, moneda]. Nil si no se puede leer.
    def parsear_monto(raw)
      return [nil, "COP"] if raw.nil? || raw.to_s.empty?
      obj = raw.is_a?(String) ? (JSON.parse(raw) rescue nil) : raw
      if obj.nil?
        f = Float(raw) rescue nil
        return [f, "COP"]
      end
      return [obj.to_f, "COP"] if obj.is_a?(Numeric)
      return [nil, "COP"] unless obj.is_a?(Hash)
      moneda = obj["currency_iso"].presence || "COP"
      if obj.key?("cents") && !obj["cents"].nil? && obj["cents"] != ""
        return [(Float(obj["cents"]) / 100.0 rescue nil), moneda]
      end
      %w[amount value valor].each do |k|
        next unless obj.key?(k)
        return [(Float(obj[k]) rescue nil), moneda]
      end
      [nil, moneda]
    end

    def etiqueta(tx, valor)
      t = tx["_type"].to_s
      base = if ETIQUETAS.key?(t)
               (valor || 0) > 0 ? ETIQUETAS[t][1] : ETIQUETAS[t][0]
             else
               t.sub("WalletAccountTransaction", "").sub("WalletAccount", "")
                .gsub(/(?<!^)(?=[A-Z])/, " ").upcase.presence || "MOVIMIENTO"
             end
      detalle = (tx["description"].presence || tx["concept"].presence || tx["message"].presence || "").to_s.strip
      if t == TIPO_CASHOUT && tx["status_cd"].to_i == -1
        base = "RETIRO RECHAZADO"
        detalle = tx["daviplata_response"].to_s if tx["daviplata_response"].present?
      end
      [base, detalle[0, 120]]
    end

    def normalizar(filas)
      filas.map do |r|
        valor, moneda = parsear_monto(r["amount"])
        base, detalle = etiqueta(r, valor)
        {
          id:            r["_id"],
          fecha:         r["created_bog"],
          tipo:          r["_type"],
          descripcion:   base,
          detalle:       detalle,
          referencia:    (r["consecutive"].presence || r["reference"].presence || r["booking_id"].presence || "").to_s,
          valor:         valor,
          moneda:        moneda,
          estado:        r["status_cd"].nil? ? nil : r["status_cd"].to_i,
          rrhh:          r["_type"] == TIPO_RRHH,
          saldo_despues: parsear_monto(r["amount_after_transaction"]).first,
        }
      end
    end

    # Totales del período. Solo COP con valor; los rechazados (-1) no cuentan.
    def resumen(movs, desde, hasta)
      vale = ->(m) { !m[:valor].nil? && m[:moneda] == "COP" && m[:estado] != -1 }
      en_rango = movs.select { |m| vale.(m) && (desde.blank? || m[:fecha].to_s[0, 10] >= desde) && (hasta.blank? || m[:fecha].to_s[0, 10] <= hasta) }
      anteriores = movs.select { |m| vale.(m) && desde.present? && m[:fecha].to_s[0, 10] < desde }
      abonos = en_rango.select { |m| m[:valor] > 0 }
      cargos = en_rango.select { |m| m[:valor] < 0 }
      rrhh   = en_rango.select { |m| m[:rrhh] }
      suma = ->(xs) { xs.sum { |m| m[:valor] }.round(2) }
      saldo_anterior = suma.(anteriores)
      {
        saldo_anterior: saldo_anterior,
        abonos:      { cantidad: abonos.size, valor: suma.(abonos) },
        cargos:      { cantidad: cargos.size, valor: suma.(cargos) },
        rrhh:        { cantidad: rrhh.size,   valor: suma.(rrhh) },
        saldo_final: (saldo_anterior + suma.(en_rango)).round(2),
        movimientos: en_rango.size,
        sin_valor:   movs.count { |m| m[:valor].nil? },
      }
    end
  end
end
