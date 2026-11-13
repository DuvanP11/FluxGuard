# lib/tasks/alertas.rake
# Evalúa TODAS las reglas del Centro de Alertas (incluidas las pesadas, como
# Pibox) y persiste/notifica las novedades.
#
# Ejecutar manualmente:  rails alertas:evaluar
# En producción: agendar como CronJob de k8s (igual que recordatorios:check),
# p.ej. cada 10-15 minutos. Pedir a Fernando agregarlo al chart de infra.
#
# El path on-demand (contador de la campana) ya corre las reglas LIVIANAS con
# throttle ~3 min; este rake es el que además dispara las reglas PESADAS.

namespace :alertas do
  desc "Evalúa todas las reglas del Centro de Alertas (incluye reglas pesadas)"
  task evaluar: :environment do
    inicio = Time.now
    Rails.logger.info("[alertas:evaluar] Iniciando evaluación forzada")
    res = Alertas::Centro.evaluar_todas(force: true)
    dur = (Time.now - inicio).round(1)
    Rails.logger.info("[alertas:evaluar] Fin en #{dur}s → #{res.inspect}")
    puts "[alertas:evaluar] #{res.inspect} (#{dur}s)"
  end
end
