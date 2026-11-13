# app/controllers/api/audit_controller.rb
# Logs de seguridad/auditoría.
# Tabla: picapmongoprod.dashboard_audit_log (TTL 365 días)

module Api
  class AuditController < ApplicationController
    before_action :authenticate_user!

    # v3.3.121: TIPOS_VALIDOS y el INSERT viven ahora en Auditable (concern), que
    # es lo que usan también el login y los exports. Se deja el alias para no
    # romper referencias externas.
    TIPOS_VALIDOS = Auditable::TIPOS_VALIDOS

    # POST /api/audit/log — registra un evento desde el front (best-effort).
    # Sólo lo usa 'view_open': todo lo demás (login/logout/export) se audita
    # server-side, que no depende de que el navegador se acuerde de avisar.
    #
    # v3.3.171: el `tipo` lo decidía el cliente, así que cualquier sesión podía
    # escribir eventos 'login', 'export' o 'password_reset_admin' falsos y
    # ensuciar (o fabricar) la evidencia de un incidente. Desde el navegador solo
    # se acepta 'view_open'; lo demás se audita en el servidor.
    TIPO_CLIENTE = "view_open".freeze

    def log
      data = params.to_unsafe_h
      detalles = data["detalles"]
      detalles = detalles.is_a?(Hash) ? detalles : { valor: detalles.to_s[0, 500] }
      audit!(
        tipo:     TIPO_CLIENTE,
        modulo:   data["modulo"],
        accion:   data["accion"],
        detalles: detalles.merge("origen" => "cliente", "tipo_pedido" => data["tipo"].to_s[0, 40]),
      )
      render json: { ok: true }
    end

    # GET /api/audit/logs — listar eventos (solo admin)
    def logs
      require_admin!
      return if performed?
      desde   = desde_param
      hasta   = hasta_param
      usuario = params[:usuario].to_s.strip
      tipo    = params[:tipo].to_s.strip.downcase
      modulo  = params[:modulo].to_s.strip
      q       = params[:q].to_s.strip
      # BUG fixeado: el cálculo viejo dejaba limit=1 cuando params[:limit]
      # estaba vacío (porque [0, 1].max = 1, no 0, así que el fallback
      # "limit = 500 if limit == 0" nunca disparaba). Resultado: SQL con
      # LIMIT 1 y solo se mostraba 1 evento aunque hubiera 26+.
      raw_limit = params[:limit].to_i
      limit     = raw_limit <= 0 ? 500 : [raw_limit, 5000].min

      # ts es DateTime nativo en CH. NO castear (revierte fix erróneo previo).
      where = [
        "ts >= toDateTime('#{desde} 00:00:00')",
        "ts <= toDateTime('#{hasta} 23:59:59')",
      ]
      if usuario.present?
        u_safe = QueriesService.lit(usuario)
        where << "positionCaseInsensitive(usuario, '#{u_safe}') > 0"
      end
      where << "tipo = '#{tipo}'" if TIPOS_VALIDOS.include?(tipo)
      if modulo.present?
        m_safe = QueriesService.lit(modulo)
        where << "modulo = '#{m_safe}'"
      end
      if q.present?
        q_safe = QueriesService.lit(q)
        where << "(positionCaseInsensitive(accion,'#{q_safe}')>0 OR positionCaseInsensitive(detalles,'#{q_safe}')>0 OR positionCaseInsensitive(modulo,'#{q_safe}')>0 OR positionCaseInsensitive(usuario,'#{q_safe}')>0)"
      end
      w = where.join(" AND ")

      # IMPORTANTE:
      # - Alias a `ts_fmt` (no a `ts`) — ClickHouse rompe ORDER BY si el
      #   alias sombra la columna original (DateTime vs String aliasado).
      # - Format: `%i` = minutos en ClickHouse formatDateTime. `%M` significa
      #   nombre largo del mes (¡May!), por eso veíamos "16:May:56".
      # - Sanitizar detalles y user_agent: tabs/newlines rompen el parser
      #   TabSeparated del ClickhouseClient y truncan el response.
      eventos_rows = ch.query(<<~SQL)
        SELECT id,
               formatDateTime(ts,'%Y-%m-%d %H:%i:%S') AS ts_fmt,
               usuario, rol, tipo, modulo, accion,
               replaceRegexpAll(substring(detalles, 1, 1000), '[\\t\\n\\r]', ' ') AS detalles,
               ip,
               replaceRegexpAll(user_agent, '[\\t\\n\\r]', ' ') AS user_agent
        FROM picapmongoprod.dashboard_audit_log
        WHERE #{w}
        ORDER BY ts DESC
        LIMIT #{limit}
      SQL
      eventos = eventos_rows.map do |r|
        r["ts"] = r.delete("ts_fmt")
        r
      end

      resumen = ch.query(<<~SQL).first || {}
        SELECT
          count()                          AS total,
          count(DISTINCT usuario)          AS usuarios_unicos,
          countIf(tipo='login')            AS logins,
          countIf(tipo='login_failed')     AS logins_fallidos,
          countIf(tipo='export')           AS exports,
          countIf(tipo='view_open')        AS view_opens
        FROM picapmongoprod.dashboard_audit_log
        WHERE #{w}
      SQL

      top_u = ch.query(<<~SQL)
        SELECT usuario, count() AS n FROM picapmongoprod.dashboard_audit_log
        WHERE #{w} AND usuario != ''
        GROUP BY usuario ORDER BY n DESC LIMIT 5
      SQL
      top_m = ch.query(<<~SQL)
        SELECT modulo, count() AS n FROM picapmongoprod.dashboard_audit_log
        WHERE #{w} AND modulo != ''
        GROUP BY modulo ORDER BY n DESC LIMIT 5
      SQL

      render json: limpiar({
        ok: true,
        eventos: eventos,
        resumen: resumen.transform_values(&:to_i),
        top_usuarios: top_u.map { |r| { usuario: r["usuario"], eventos: r["n"].to_i } },
        top_modulos:  top_m.map { |r| { modulo:  r["modulo"],  eventos: r["n"].to_i } },
        filtros: { desde: desde, hasta: hasta },
      })
    rescue => e
      Rails.logger.error("[AuditController#logs] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/audit/export?desde=&hasta=&usuario=&tipo=&modulo=&q=
    # Puerto del Python api.py:8272-8363 (audit_logs_export). Solo admins.
    def export
      require_admin!
      return if performed?

      desde   = desde_param
      hasta   = hasta_param
      usuario = params[:usuario].to_s.strip
      tipo    = params[:tipo].to_s.strip.downcase
      modulo  = params[:modulo].to_s.strip
      q       = params[:q].to_s.strip

      where = [
        "ts >= toDateTime('#{desde} 00:00:00')",
        "ts <= toDateTime('#{hasta} 23:59:59')",
      ]
      if usuario.present?
        u_safe = QueriesService.lit(usuario)
        where << "positionCaseInsensitive(usuario, '#{u_safe}') > 0"
      end
      where << "tipo = '#{tipo}'" if TIPOS_VALIDOS.include?(tipo)
      if modulo.present?
        m_safe = QueriesService.lit(modulo)
        where << "modulo = '#{m_safe}'"
      end
      if q.present?
        q_safe = QueriesService.lit(q)
        where << "(positionCaseInsensitive(accion, '#{q_safe}') > 0 " \
                 "OR positionCaseInsensitive(detalles, '#{q_safe}') > 0)"
      end
      w = where.join(" AND ")

      sql = <<~SQL
        SELECT formatDateTime(ts, '%Y-%m-%d %H:%i:%S') AS fecha,
               usuario,
               rol,
               tipo,
               modulo,
               accion,
               replaceRegexpAll(substring(detalles, 1, 1000), '[\\t\\n\\r]', ' ') AS detalles,
               ip,
               replaceRegexpAll(user_agent, '[\\t\\n\\r]', ' ') AS user_agent
        FROM picapmongoprod.dashboard_audit_log
        WHERE #{w}
        ORDER BY ts DESC
        LIMIT 100000
      SQL
      rows = ch.query(sql)

      xlsx = ExcelExportService.build("audit_logs_#{desde}_#{hasta}") do |x|
        x.add_sheet("audit_log") do |s|
          s.banner("Logs de Auditoría — Dashboard Portal",
                   "#{desde} → #{hasta}  ·  Eventos: #{rows.size}", 9)
          s.headers([
            "Fecha", "Usuario", "Rol", "Tipo", "Módulo",
            "Acción", "Detalles", "IP", "User Agent",
          ])
          rows.each do |r|
            s.data_row([
              r["fecha"].to_s, r["usuario"].to_s, r["rol"].to_s,
              r["tipo"].to_s, r["modulo"].to_s, r["accion"].to_s,
              r["detalles"].to_s, r["ip"].to_s, r["user_agent"].to_s,
            ])
          end
          s.finalize(freeze_row: 4)
        end
      end

      send_xlsx(xlsx)
    rescue => e
      Rails.logger.error("[AuditController#export] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    private

  end
end
