# app/services/alertas/centro.rb
# Motor del Centro de Alertas. Evalúa TODAS las reglas registradas
# (Alertas::Registro), deduplica por evento_key, hace UPSERT en ClickHouse,
# auto-resuelve las que dejaron de dispararse y notifica por correo las nuevas
# de severidad Alta/Crítica.
#
# Se invoca desde:
#   - Api::AlertasController#contador  → evaluar_todas(force: false)  (on-demand
#     al pollear la campana; con throttle global ~3 min; SOLO reglas livianas).
#   - rake alertas:evaluar             → evaluar_todas(force: true)   (CronJob;
#     corre también las reglas pesadas).
#
# Robustez: cada regla se corre en un rescue individual. Si la tabla aún no
# existe (Fernando no corrió el DDL), evaluar_todas degrada a no-op logueado.

require "securerandom"
require "set"

module Alertas
  module Centro
    TABLA          = "picapmongoprod.dashboard_alertas".freeze
    THROTTLE_SEG   = 180
    SEV_CORREO     = %w[alta critica].freeze

    @mutex       = Mutex.new
    @ultima_eval = nil

    # ── API pública ──────────────────────────────────────────────────────────
    def self.evaluar_todas(force: false)
      return { ok: true, skipped: :throttled } unless permitir?(force)

      reglas   = Alertas::Registro.reglas.select { |r| force || !r.pesada? }
      emitidas = []
      prefijos = []   # "modulo|submodulo|codigo|" de las reglas que SÍ corrieron

      reglas.each do |regla|
        begin
          Array(regla.send(:evaluar)).each { |a| emitidas << a }
          prefijos << prefijo(regla)
        rescue => e
          Rails.logger.error("[Alertas::Centro] regla #{regla.class} falló: #{e.class}: #{e.message}")
        end
      end

      activas       = cargar_activas
      emitidas_keys = emitidas.map { |a| a[:evento_key] }.to_set
      nuevas_email  = []

      emitidas.each do |a|
        prev = activas[a[:evento_key]]
        if prev
          upsert(a, id: prev["id"], creado_en_sql: "toDateTime('#{QueriesService.lit(prev['creado_en'])}')",
                 email_enviado: prev["email_enviado"].to_i, estado: prev["estado"].to_s,
                 usuario_responsable: prev["usuario_responsable"].to_s)
        else
          id = SecureRandom.uuid
          upsert(a, id: id, creado_en_sql: "now()", email_enviado: 0,
                 estado: "pendiente", usuario_responsable: "")
          nuevas_email << a.merge(id: id) if SEV_CORREO.include?(a[:severidad])
        end
      end

      # Auto-resolver: alertas activas de reglas que SÍ corrieron y que ya no
      # se emitieron → resueltas.
      activas.each do |key, _row|
        next if emitidas_keys.include?(key)
        next unless prefijos.any? { |p| key.start_with?(p) }
        resolver(key)
      end

      enviar_correos(nuevas_email) if nuevas_email.any?

      { ok: true, emitidas: emitidas.size, nuevas: nuevas_email.size, reglas: reglas.size }
    rescue => e
      Rails.logger.error("[Alertas::Centro] evaluar_todas abortó: #{e.class}: #{e.message}")
      { ok: false, error: ApplicationController.error_publico(e) }
    end

    # ── Throttle (por-proceso; suficiente para el path on-demand) ─────────────
    def self.permitir?(force)
      return true if force
      @mutex.synchronize do
        ahora = Time.now
        return false if @ultima_eval && (ahora - @ultima_eval) < THROTTLE_SEG
        @ultima_eval = ahora
        true
      end
    end

    def self.prefijo(regla)
      [regla.send(:modulo), regla.send(:submodulo), regla.send(:codigo), ""].map { |p| p.to_s.gsub("|", "/") }.join("|")
    end

    # ── Persistencia ──────────────────────────────────────────────────────────
    def self.cargar_activas
      rows = ch.query(<<~SQL)
        SELECT id, evento_key, estado, email_enviado, usuario_responsable,
               formatDateTime(creado_en, '%Y-%m-%d %H:%i:%S') AS creado_en
        FROM #{TABLA} FINAL
        WHERE estado != 'resuelta'
      SQL
      rows.each_with_object({}) { |r, h| h[r["evento_key"]] = r }
    end

    def self.upsert(a, id:, creado_en_sql:, email_enviado:, estado:, usuario_responsable:)
      ch.query(<<~SQL)
        INSERT INTO #{TABLA}
          (id, evento_key, modulo, submodulo, tipo_alerta, severidad, titulo,
           descripcion, accion_recomendada, modulo_target, tab_target, estado,
           usuario_responsable, roles, metadata, email_enviado,
           creado_en, actualizado_en, resuelto_en)
        VALUES
          ('#{id}', '#{esc(a[:evento_key])}', '#{esc(a[:modulo])}', '#{esc(a[:submodulo])}',
           '#{esc(a[:tipo_alerta])}', '#{esc(a[:severidad])}', '#{esc(a[:titulo])}',
           '#{esc(a[:descripcion])}', '#{esc(a[:accion_recomendada])}', '#{esc(a[:modulo_target])}',
           '#{esc(a[:tab_target])}', '#{esc(estado)}', '#{esc(usuario_responsable)}',
           '#{esc(a[:roles])}', '#{esc(a[:metadata])}', #{email_enviado.to_i},
           #{creado_en_sql}, now(), toDateTime(0))
      SQL
    end

    def self.resolver(evento_key)
      ch.query(<<~SQL)
        ALTER TABLE #{TABLA}
        UPDATE estado = 'resuelta', resuelto_en = now(), actualizado_en = now()
        WHERE evento_key = '#{esc(evento_key)}' AND estado != 'resuelta'
      SQL
    end

    def self.marcar_email_enviado(id)
      ch.query(<<~SQL)
        ALTER TABLE #{TABLA}
        UPDATE email_enviado = 1, actualizado_en = now()
        WHERE id = '#{esc(id)}'
      SQL
    end

    # ── Correo (solo Alta/Crítica, a roles permitidos con email) ──────────────
    def self.enviar_correos(alertas)
      Thread.new do
        begin
          alertas.each do |a|
            destinatarios = destinatarios_para(a[:roles])
            next if destinatarios.empty?
            url  = "#{EmailService::APP_URL}?view=#{a[:modulo_target]}"
            html = EmailService.cuerpo_alerta(
              modulo:      [a[:modulo], a[:submodulo].to_s.empty? ? nil : a[:submodulo]].compact.join(" · "),
              tipo:        a[:tipo_alerta],
              severidad:   a[:severidad],
              fecha:       Time.now.strftime("%d/%m/%Y %H:%M"),
              descripcion: a[:descripcion],
              accion:      a[:accion_recomendada],
              url:         url,
            )
            ResendMailerService.send_email(
              to:      destinatarios,
              subject: "#{icono_sev(a[:severidad])} Alerta #{a[:severidad].capitalize} — #{a[:modulo]}",
              html:    html,
            )
            marcar_email_enviado(a[:id])
          end
        rescue => e
          Rails.logger.error("[Alertas::Centro] enviar_correos: #{e.class}: #{e.message}")
        end
      end
    end

    def self.destinatarios_para(roles_csv)
      roles = roles_csv.to_s.split(",").map { |r| r.strip.gsub("'", "") }.reject(&:empty?)
      roles = %w[admin monitoreo financiero] if roles.empty?
      in_list = roles.map { |r| "'#{QueriesService.lit(r)}'" }.join(",")
      rows = ch.query(<<~SQL)
        SELECT DISTINCT email
        FROM picapmongoprod.dashboard_users FINAL
        WHERE activo = 1 AND email != '' AND rol IN (#{in_list})
      SQL
      rows.map { |r| r["email"].to_s.strip }.reject(&:empty?).uniq
    rescue => e
      Rails.logger.warn("[Alertas::Centro] destinatarios_para: #{e.message}")
      []
    end

    def self.icono_sev(sev)
      { "critica" => "🔴", "alta" => "🟠", "media" => "🟡", "informativa" => "🟢" }[sev.to_s] || "🔔"
    end

    def self.ch  = ClickhouseClient
    def self.esc(v) = QueriesService.lit(v)
  end
end
