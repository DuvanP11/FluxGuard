# lib/tasks/recordatorios.rake
# Ejecutar manualmente: rails recordatorios:check
# Con whenever (cron): cada minuto via config/schedule.rb

namespace :recordatorios do
  desc "Revisa y envía recordatorios del calendario cuya hora llegó"
  task check: :environment do
    hoy    = Date.today.strftime("%Y-%m-%d")
    minuto = Time.now.strftime("%H:%M")

    Rails.logger.info("[Recordatorios] Revisando #{hoy} #{minuto}")

    rows = ClickhouseClient.query(<<~SQL)
      SELECT id, titulo, fecha, hora, email, creado_por
      FROM picapmongoprod.calendario_recordatorios
      WHERE fecha   = '#{hoy}'
        AND hora    = '#{minuto}'
        AND enviado = 0
        AND email   != ''
    SQL

    rows.each do |r|
      rid    = r["id"]
      titulo = r["titulo"]
      fecha  = r["fecha"]
      hora   = r["hora"]
      email  = r["email"]

      fecha_parts   = fecha.split("-")
      meses         = %w[_ Enero Febrero Marzo Abril Mayo Junio Julio Agosto Septiembre Octubre Noviembre Diciembre]
      fecha_display = begin
        "#{fecha_parts[2].to_i} de #{meses[fecha_parts[1].to_i]} de #{fecha_parts[0]}"
      rescue
        fecha
      end

      cuerpo = EmailService.cuerpo_recordatorio(titulo: titulo, fecha_display: fecha_display, hora: hora)
      ok, err = EmailService.enviar(
        destinatario: email,
        asunto:       "⏰ Recordatorio: #{titulo} — #{hora}",
        cuerpo_html:  cuerpo
      )

      if ok
        ClickhouseClient.query("ALTER TABLE picapmongoprod.calendario_recordatorios UPDATE enviado = 1 WHERE id = '#{QueriesService.lit(rid)}'")
        Rails.logger.info("[Recordatorios] ✓ Enviado a #{email}: #{titulo} a las #{hora}")
      else
        Rails.logger.error("[Recordatorios] ✗ Error enviando a #{email}: #{err}")
      end
    end

    Rails.logger.info("[Recordatorios] #{rows.size} recordatorio(s) procesado(s)")
  end
end
