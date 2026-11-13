# app/services/alertas/reglas/cash_out_pendientes.rb
# Regla: retiros de Cash Out (Daviplata) represados en estado Pendiente.
# Fuente: wallet_account_transactions (mismo _type y clasificación de estado
# que usa el módulo Cash Out / Validador: status_cd 0 y 3 = Pendiente).
# Dispara si la cantidad de retiros pendientes recientes supera UMBRAL.

module Alertas
  module Reglas
    class CashOutPendientes < Alertas::ReglaBase
      UMBRAL = 80    # retiros pendientes represados (tunable)
      DIAS   = 2

      def modulo        = "Cash Out"
      def submodulo     = "Colombia"
      def modulo_target = "cash_out"

      def evaluar
        # v3.3.125: dos correcciones sobre el dedup por _id.
        #   · argMax(..., created_at) NO elegía la última versión: created_at es
        #     IGUAL en todas las versiones del documento, así que el desempate era
        #     arbitrario. Se reemplaza por agregados sobre el conjunto de estados.
        #   · Un retiro rechazado (-1) se contaba como represado: sus versiones son
        #     [0,-1] / [0,3,-1], y quedarse con un 0 o un 3 lo hacía pasar por
        #     Pendiente. min(status_cd) >= 0 lo saca en cualquier versión.
        #   · Solo débitos (cents < 0): el reembolso de un retiro rechazado es una
        #     transacción del mismo _type pero en crédito. Ver Q_CASH_OUT.
        row = ch.query(<<~SQL).first
          SELECT count() AS n, round(sum(valor), 2) AS monto FROM (
            SELECT _id,
                   max(status_cd)                                                   AS status_cd,
                   min(status_cd)                                                   AS status_min,
                   any(abs(toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100)) AS valor
            FROM picapmongoprod.wallet_account_transactions
            WHERE _type = 'WalletAccountDriverBalanceTransactionDaviplataCashOut'
              AND JSONExtractString(amount, 'currency_iso') = 'COP'
              AND toFloat64OrZero(JSONExtractString(amount, 'cents')) < 0
              AND created_at >= now() - INTERVAL #{DIAS} DAY
            GROUP BY _id
          ) WHERE status_min >= 0 AND status_cd IN (0, 3)
        SQL
        n = row && row["n"].to_i
        return [] if n.nil? || n < UMBRAL

        monto = row["monto"].to_f
        [construir_alerta(
          severidad:          n >= UMBRAL * 3 ? "alta" : "media",
          tipo_alerta:        "servicio_represado",
          titulo:             "Retiros de Cash Out represados",
          descripcion:        "Hay #{n} retiros en estado Pendiente (últimos #{DIAS} días) " \
                              "por un total de $#{fmt_cop(monto)} COP.",
          accion_recomendada: "Revisar los retiros pendientes en el módulo Cash Out → Colombia.",
          entidad:            "CO",
          periodo:            Time.now.strftime("%Y-%m-%d"),
          metadata:           { pendientes: n, monto: monto },
        )]
      end

      private

      def fmt_cop(v) = v.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1.').reverse
    end
  end
end
