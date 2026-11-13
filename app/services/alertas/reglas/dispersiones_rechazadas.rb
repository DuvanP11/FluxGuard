# app/services/alertas/reglas/dispersiones_rechazadas.rb
# Regla: dispersiones/retiros RECHAZADOS por el proveedor.
# Fuente: wallet_account_transactions. El Validador de Dispersiones clasifica
# status_cd = -1 como 'Rechazado' (ver QueriesService::Q_VALIDADOR_DISPERSIONES).
# Dispara si la cantidad de transacciones rechazadas recientes supera UMBRAL.

module Alertas
  module Reglas
    class DispersionesRechazadas < Alertas::ReglaBase
      UMBRAL = 15    # transacciones rechazadas (tunable)
      DIAS   = 2

      def modulo        = "Dispersiones"
      def submodulo     = "Validador"
      def modulo_target = "validador_dispersiones"

      def evaluar
        row = ch.query(<<~SQL).first
          SELECT count() AS n, round(sum(valor), 2) AS monto FROM (
            SELECT _id,
                   argMax(status_cd, created_at)                                              AS status_cd,
                   argMax(toFloat64OrNull(JSONExtractString(amount, 'cents')) / 100, created_at) AS valor
            FROM picapmongoprod.wallet_account_transactions
            WHERE created_at >= now() - INTERVAL #{DIAS} DAY
              AND notEmpty(consecutive) AND consecutive != ''
            GROUP BY _id
          ) WHERE status_cd = -1
        SQL
        n = row && row["n"].to_i
        return [] if n.nil? || n < UMBRAL

        monto = row["monto"].to_f
        [construir_alerta(
          severidad:          n >= UMBRAL * 4 ? "alta" : "media",
          tipo_alerta:        "transacciones_fallidas",
          titulo:             "Dispersiones rechazadas por el proveedor",
          descripcion:        "Se rechazaron #{n} dispersiones/retiros (últimos #{DIAS} días) " \
                              "por un total de $#{fmt_cop(monto)} COP.",
          accion_recomendada: "Revisar las transacciones rechazadas en el Validador de Dispersiones.",
          entidad:            "CO",
          periodo:            Time.now.strftime("%Y-%m-%d"),
          metadata:           { rechazadas: n, monto: monto },
        )]
      end

      private

      def fmt_cop(v) = v.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1.').reverse
    end
  end
end
