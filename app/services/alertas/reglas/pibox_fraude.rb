# app/services/alertas/reglas/pibox_fraude.rb
# Regla: alto porcentaje de alertas de fraude en servicios Pibox B2B.
#
# REUTILIZA la lógica de detección del módulo Pibox (Api::PiboxController:
# #cargar_servicios + #analizar_servicio) en vez de reimplementarla, así el
# criterio de fraude vive en un solo lugar.
#
# Es una regla PESADA (corre Q_PIBOX_BASE sobre varias tablas con FINAL):
# #pesada? = true → SÓLO se evalúa en el rake/CronJob (force), nunca en el path
# on-demand del contador de la campana. Cualquier fallo degrada a [] (el Centro
# la envuelve en rescue).

module Alertas
  module Reglas
    class PiboxFraude < Alertas::ReglaBase
      UMBRAL_PCT    = 8.0   # % de servicios con alerta real para disparar (tunable)
      MIN_SERVICIOS = 30    # volumen mínimo para que el % sea significativo

      def modulo        = "Pibox"
      def submodulo     = "Auditoría B2B"
      def modulo_target = "pibox-alertas"
      def pesada?       = true

      def evaluar
        desde = (Date.today - 1).strftime("%Y-%m-%d")
        hasta = Date.today.strftime("%Y-%m-%d")

        ctrl = Api::PiboxController.new
        ctrl.params = ActionController::Parameters.new(desde: desde, hasta: hasta)

        servicios = Array(ctrl.send(:cargar_servicios))
        total = servicios.size
        return [] if total < MIN_SERVICIOS

        umbral  = ctrl.send(:umbral_inactividad)
        alertas = servicios
                    .reject { |s| ctrl.send(:debe_excluirse?, s) }
                    .flat_map { |s| Array(ctrl.send(:analizar_servicio, s, umbral)) }
                    .reject { |a| a[:es_falso_positivo] }

        n   = alertas.size
        pct = (n.to_f / total * 100).round(1)
        return [] if pct < UMBRAL_PCT

        [construir_alerta(
          severidad:          pct >= UMBRAL_PCT * 2 ? "alta" : "media",
          tipo_alerta:        "alto_fraude",
          titulo:             "Alto porcentaje de alertas de fraude en Pibox B2B",
          descripcion:        "El #{pct}% de los servicios Pibox (#{n} de #{total}) disparó alertas " \
                              "de fraude entre #{desde} y #{hasta}.",
          accion_recomendada: "Revisar las alertas detectadas en el módulo Pibox → Auditoría de Fraude.",
          entidad:            "B2B",
          periodo:            hasta,
          metadata:           { servicios: total, alertas: n, pct: pct },
        )]
      end
    end
  end
end
