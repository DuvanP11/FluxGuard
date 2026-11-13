# lib/tasks/tarifas.rake
# Reporte de Tarifas Bajas en Google Chat. Ver Tarifas::ReporteChat.
#
# En producción: UN CronJob de k8s al día, a las 10:00 de Bogotá, que fuerza el
# modo diario (no depende de que la tarea adivine la hora). Publica TODAS las
# tarifas bajas de TODOS los KAM en un hilo del día; las ya ajustadas salen como
# "✅ Tarifa ajustada". Es idempotente por día (si corre dos veces el mismo día,
# la segunda no publica).
#
#   apiVersion: batch/v1
#   kind: CronJob
#   metadata: { name: tarifas-reporte-chat }
#   spec:
#     schedule: "0 10 * * *"
#     timeZone: "America/Bogota"          # k8s >= 1.27. Sin timeZone: "0 15 * * *" (UTC)
#     concurrencyPolicy: Forbid
#     jobTemplate:
#       spec:
#         activeDeadlineSeconds: 3600     # miles de tarjetas a ~1 msg/s
#         backoffLimit: 1
#         template:
#           spec:
#             restartPolicy: Never
#             containers:
#               - name: rails             # misma imagen y env del portal
#                 command: ["bundle", "exec", "rails", "tarifas:reporte_chat"]
#                 env:
#                   - { name: MODO, value: "diario" }
#                   # GOOGLE_CHAT_WEBHOOK_TARIFAS: el secreto (pedir a Fernando)
#
# Opcional: si además se quiere confirmar los ajustes DURANTE el día, otro
# CronJob "0 7-20 * * *" con MODO=auto (o MODO=verificar).
# El 30 y el 5 el diario sale acompañado del informe mensual (avance / cierre).
# Necesita la variable GOOGLE_CHAT_WEBHOOK_TARIFAS (secreto). Sin ella, no-op.
#
# A mano:  rails tarifas:reporte_chat MODO=diario FORZAR=1
#          rails tarifas:reporte_chat MODO=verificar
#          rails tarifas:reporte_chat MODO=avance FORZAR=1   (o MODO=cierre)

namespace :tarifas do
  desc "Reporte de tarifas bajas a Google Chat (MODO=auto|diario|verificar|avance|cierre, FORZAR=1)"
  task reporte_chat: :environment do
    inicio = Time.now
    res = Tarifas::ReporteChat.ejecutar(modo: ENV.fetch("MODO", "auto"), forzar: ENV["FORZAR"] == "1")
    puts "[tarifas:reporte_chat] #{res.inspect} (#{(Time.now - inicio).round(1)}s)"
  end
end
