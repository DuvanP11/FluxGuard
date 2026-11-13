# app/services/alertas/reglas/conducta_inapropiada_spike.rb
# Regla: incremento anormal de conductas inapropiadas (chats de PASAJEROS).
# Fuente: tabla dashboard_conducta_inapropiada (la escribe el batch fraud_bot).
# Dispara si el conteo de conversaciones marcadas de la última run_date supera
# en > FACTOR_SPIKE el promedio de los días previos (y hay un mínimo absoluto).

module Alertas
  module Reglas
    class ConductaInapropiadaSpike < Alertas::ReglaBase
      TABLA        = "picapmongoprod.dashboard_conducta_inapropiada".freeze
      # OJO: el batch dejó de escribir subject_type='passenger' el 2026-02-05 y
      # ahora usa 'passenger_to_driver' (pasajero → conductor). Con el valor
      # viejo la regla consultaba una partición muerta y NUNCA disparaba.
      SUBJECT_TYPE = "passenger_to_driver".freeze
      MIN_ABS      = 5      # mínimo de casos marcados en el día para considerar
      FACTOR_SPIKE = 1.30   # +30% sobre el promedio previo → alerta

      def modulo        = "Conducta Inapropiada"
      def submodulo     = "Pasajeros"
      def modulo_target = "conducta"

      def evaluar
        rows = ch.query(<<~SQL)
          SELECT toString(run_date)                        AS dia,
                 countIf(classification != 'SAFE_USER')    AS flagged
          FROM #{TABLA} FINAL
          WHERE subject_type = '#{SUBJECT_TYPE}'
            AND run_date >= today() - 14
            #{filtro_silenciados}
          GROUP BY run_date
          ORDER BY run_date
        SQL
        return [] if rows.size < 2

        ult   = rows.last
        hoy_n = ult["flagged"].to_i
        return [] if hoy_n < MIN_ABS

        previos = rows[0..-2].map { |r| r["flagged"].to_i }
        base    = previos.sum.to_f / previos.size
        return [] if base <= 0 || hoy_n < base * FACTOR_SPIKE

        inc = ((hoy_n - base) / base * 100).round
        [construir_alerta(
          severidad:          hoy_n >= base * 2 ? "critica" : "alta",
          tipo_alerta:        "incremento_anormal",
          titulo:             "Incremento de conductas inapropiadas (pasajeros)",
          descripcion:        "Se detectaron #{hoy_n} conversaciones marcadas el #{ult['dia']}, " \
                              "un incremento del #{inc}% sobre el promedio de días previos (#{base.round(1)}).",
          accion_recomendada: "Revisar las conversaciones marcadas automáticamente en el módulo Conducta Inapropiada.",
          entidad:            SUBJECT_TYPE,
          periodo:            ult["dia"],
          metadata:           { flagged: hoy_n, baseline: base.round(2), incremento_pct: inc },
        )]
      end

      private

      # Los sujetos ya revisados 3 veces como "Sin Novedad" no vuelven a contar:
      # ni para el conteo del día ni para la línea base. Si no cuentan, no hay
      # spike que dispare una alerta por gente que monitoreo ya descartó.
      # (Conducta::Revisiones degrada a lista vacía si falta su tabla.)
      def filtro_silenciados
        ids = Conducta::Revisiones.silenciados_ids(SUBJECT_TYPE)
        return "" if ids.empty?

        lista = ids.map { |i| "'#{QueriesService.lit(i)}'" }.join(",")
        "AND subject_id NOT IN (#{lista})"
      end
    end
  end
end
