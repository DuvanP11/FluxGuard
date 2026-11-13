# app/controllers/api/alertas_controller.rb
# Centro de Alertas Inteligente — API.
# Acceso restringido: roles admin, monitoreo, financiero (los demás no ven la
# campana ni reciben correos en esta versión).
#
# Degrada con gracia si las tablas dashboard_alertas / dashboard_alertas_lecturas
# aún no existen (Fernando debe correr db/clickhouse/dashboard_alertas.sql):
# los GET devuelven lista/contador vacíos y loguean warn, sin romper el portal.

module Api
  class AlertasController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze
    # Roles que ven TODAS las alertas y pueden forzar la evaluación, sin
    # importar el CSV `roles` de cada alerta.
    ROLES_TOTALES    = %w[admin it_tech].freeze
    TABLA            = "picapmongoprod.dashboard_alertas".freeze
    TABLA_LECT       = "picapmongoprod.dashboard_alertas_lecturas".freeze

    # GET /api/alertas
    # Filtros: modulo, submodulo, severidad, estado, desde, hasta, q, leidas(all|si|no)
    def index
      filtros = []
      filtros << "AND a.modulo    = '#{esc(params[:modulo])}'"    if params[:modulo].present?
      filtros << "AND a.submodulo = '#{esc(params[:submodulo])}'" if params[:submodulo].present?
      filtros << "AND a.severidad = '#{esc(params[:severidad])}'" if params[:severidad].present?
      filtros << "AND a.estado    = '#{esc(params[:estado])}'"    if params[:estado].present?
      filtros << "AND toDate(a.creado_en) >= toDate('#{esc(params[:desde])}')" if params[:desde].present?
      filtros << "AND toDate(a.creado_en) <= toDate('#{esc(params[:hasta])}')" if params[:hasta].present?
      if params[:q].present?
        q = esc(params[:q].to_s.downcase)
        filtros << "AND (positionCaseInsensitive(a.titulo, '#{q}') > 0 OR positionCaseInsensitive(a.descripcion, '#{q}') > 0)"
      end

      rows = ch.query(<<~SQL)
        SELECT a.id, a.evento_key, a.modulo, a.submodulo, a.tipo_alerta, a.severidad,
               a.titulo, a.descripcion, a.accion_recomendada, a.modulo_target, a.tab_target,
               a.estado, a.usuario_responsable, a.roles, a.metadata,
               formatDateTime(a.creado_en,      '%Y-%m-%d %H:%i:%S') AS creado_en,
               formatDateTime(a.actualizado_en, '%Y-%m-%d %H:%i:%S') AS actualizado_en,
               notEmpty(l.usuario)                                   AS leido,
               if(notEmpty(l.usuario), formatDateTime(l.leido_en, '%Y-%m-%d %H:%i:%S'), '') AS leido_en
        FROM #{TABLA} AS a FINAL
        LEFT JOIN (
          SELECT alerta_id, usuario, leido_en
          FROM #{TABLA_LECT} FINAL
          WHERE usuario = '#{esc(current_usuario)}'
        ) l ON l.alerta_id = a.id
        WHERE #{filtro_rol}
        #{filtros.join("\n")}
        ORDER BY a.creado_en DESC
        LIMIT 500
      SQL

      leidas = params[:leidas].to_s.strip.downcase
      rows.select! { |r| r["leido"].to_i == 1 } if %w[si sí true 1].include?(leidas)
      rows.select! { |r| r["leido"].to_i == 0 } if %w[no false 0].include?(leidas)

      alertas = rows.map { |r| normalizar(r) }
      render json: {
        ok: true,
        disponible: true,
        # Catálogo de módulos con reglas registradas. Va SIEMPRE (no se deduce
        # de las alertas): si hoy no hay ninguna alerta, el filtro de módulos
        # quedaría vacío y parecería roto.
        modulos: catalogo_modulos,
        alertas: alertas,
        total: alertas.size,
        no_leidas: alertas.count { |a| !a[:leido] && a[:estado] != "resuelta" },
      }
    rescue => e
      degradar("index", e)
    end

    # GET /api/alertas/contador
    # Dispara evaluación (throttled, solo reglas livianas) y devuelve no leídas.
    def contador
      Alertas::Centro.evaluar_todas(force: false) rescue nil

      # Este endpoint es el más golpeado del portal: lo pollea la campana de CADA
      # pestaña abierta, todo el día. La query lleva FINAL en dos tablas + LEFT
      # JOIN, así que no es gratis. Se cachea 60s por usuario+rol (es común tener
      # el portal abierto en varias pestañas, y todas pollean por separado).
      # Se invalida explícitamente al marcar leídas para que el badge no quede
      # desactualizado tras una acción del propio usuario.
      n = Rails.cache.fetch(contador_cache_key, expires_in: 60.seconds) do
        row = ch.query(<<~SQL).first
          SELECT count() AS n
          FROM #{TABLA} AS a FINAL
          LEFT JOIN (
            SELECT alerta_id FROM #{TABLA_LECT} FINAL WHERE usuario = '#{esc(current_usuario)}'
          ) l ON l.alerta_id = a.id
          WHERE a.estado != 'resuelta'
            AND #{filtro_rol}
            AND empty(l.alerta_id)
        SQL
        (row && row["n"].to_i) || 0
      end
      render json: { ok: true, no_leidas: n }
    rescue => e
      Rails.logger.warn("[AlertasController#contador] #{e.class}: #{e.message}")
      render json: { ok: true, no_leidas: 0 }
    end

    # POST /api/alertas/:id/leer
    def leer
      id = id_param
      return render json: { ok: false, error: "ID inválido" }, status: :bad_request unless id
      ch.query("INSERT INTO #{TABLA_LECT} (alerta_id, usuario, leido_en) VALUES ('#{id}', '#{esc(current_usuario)}', now())")
      Rails.cache.delete(contador_cache_key)
      render json: { ok: true }
    rescue => e
      render_error_publico(e)
    end

    # POST /api/alertas/marcar_todas — marca leídas todas las visibles no leídas.
    def marcar_todas
      rows = ch.query(<<~SQL)
        SELECT a.id
        FROM #{TABLA} AS a FINAL
        LEFT JOIN (
          SELECT alerta_id FROM #{TABLA_LECT} FINAL WHERE usuario = '#{esc(current_usuario)}'
        ) l ON l.alerta_id = a.id
        WHERE a.estado != 'resuelta' AND #{filtro_rol} AND empty(l.alerta_id)
      SQL
      ids = rows.map { |r| r["id"].to_s }.reject(&:empty?)
      unless ids.empty?
        valores = ids.map { |i| "('#{esc(i)}', '#{esc(current_usuario)}', now())" }.join(",")
        ch.query("INSERT INTO #{TABLA_LECT} (alerta_id, usuario, leido_en) VALUES #{valores}")
      end
      Rails.cache.delete(contador_cache_key)
      render json: { ok: true, marcadas: ids.size }
    rescue => e
      render_error_publico(e)
    end

    # POST /api/alertas/:id/estado  { estado: en_proceso|resuelta|pendiente }
    def estado
      id = id_param
      return render json: { ok: false, error: "ID inválido" }, status: :bad_request unless id
      nuevo = params[:estado].to_s.strip.downcase
      return render json: { ok: false, error: "Estado inválido" }, status: :bad_request unless %w[pendiente en_proceso resuelta].include?(nuevo)

      resuelto_sql = nuevo == "resuelta" ? "now()" : "toDateTime(0)"
      ch.query(<<~SQL)
        ALTER TABLE #{TABLA}
        UPDATE estado = '#{nuevo}', usuario_responsable = '#{esc(current_usuario)}',
               resuelto_en = #{resuelto_sql}, actualizado_en = now()
        WHERE id = '#{id}'
      SQL
      render json: { ok: true, estado: nuevo }
    rescue => e
      render_error_publico(e)
    end

    # POST /api/alertas/evaluar — trigger manual (solo admin / it_tech).
    def evaluar
      return render json: { ok: false, error: "Solo admin" }, status: :forbidden unless ROLES_TOTALES.include?(current_rol.to_s)
      res = Alertas::Centro.evaluar_todas(force: true)
      render json: { ok: true, resultado: res }
    rescue => e
      render_error_publico(e)
    end

    private

    # El contador depende del usuario (qué alertas ya leyó) y del rol (qué
    # alertas puede ver, ver filtro_rol) — ambos van en la clave.
    def contador_cache_key
      "alertas_contador|#{current_usuario}|#{current_rol}"
    end

    def validar_rol
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    # admin e it_tech ven todas; el resto solo si su rol está en el CSV `roles`
    # de la alerta.
    def filtro_rol
      return "1 = 1" if ROLES_TOTALES.include?(current_rol.to_s)
      "arrayExists(x -> x = '#{esc(current_rol)}', splitByChar(',', a.roles))"
    end

    def id_param
      i = params[:id].to_s.strip
      i.match?(/\A[0-9a-fA-F-]{8,}\z/) ? esc(i) : nil
    end

    def normalizar(r)
      meta = begin
        r["metadata"].to_s.empty? ? {} : JSON.parse(r["metadata"])
      rescue
        {}
      end
      {
        id:                  r["id"],
        modulo:              r["modulo"],
        submodulo:           r["submodulo"],
        tipo_alerta:         r["tipo_alerta"],
        severidad:           r["severidad"],
        titulo:              r["titulo"],
        descripcion:         r["descripcion"],
        accion_recomendada:  r["accion_recomendada"],
        modulo_target:       r["modulo_target"],
        tab_target:          r["tab_target"],
        estado:              r["estado"],
        usuario_responsable: r["usuario_responsable"],
        creado_en:           r["creado_en"],
        actualizado_en:      r["actualizado_en"],
        leido:               r["leido"].to_i == 1,
        leido_en:            r["leido_en"],
        metadata:            meta,
      }
    end

    # Módulos que tienen reglas registradas (Alertas::Registro), para el filtro.
    def catalogo_modulos
      Alertas::Registro.reglas.map(&:modulo).map(&:to_s).reject(&:empty?).uniq.sort
    rescue => e
      Rails.logger.warn("[AlertasController#catalogo_modulos] #{e.class}: #{e.message}")
      []
    end

    # Degradación con gracia: el portal NO se rompe si el motor no está listo,
    # pero el front necesita saber POR QUÉ no hay alertas. Sin esto, "tablas sin
    # crear" y "no hay novedades" se ven idénticos ("Sin alertas para mostrar")
    # y el usuario no puede distinguir un módulo vacío de uno no instalado.
    def degradar(accion, e)
      Rails.logger.warn("[AlertasController##{accion}] #{e.class}: #{e.message}")
      falta_tabla = e.message.to_s.match?(/UNKNOWN_TABLE|doesn't exist|Table .* does not exist/i)
      render json: {
        ok:         true,
        disponible: false,
        motivo:     falta_tabla ? "tablas_no_creadas" : "error_motor",
        detalle:    falta_tabla ? "Faltan las tablas dashboard_alertas / dashboard_alertas_lecturas en ClickHouse (db/clickhouse/dashboard_alertas.sql)." : ApplicationController.error_publico(e),
        modulos:    catalogo_modulos,
        alertas:    [],
        total:      0,
        no_leidas:  0,
      }
    end

    # v3.3.170 (incidente 2026-10-01): esta función tenía su propia versión del
    # escape — `gsub("'", "''")` — que es exactamente la que el incidente probó
    # insuficiente en ClickHouse: un `\'` en la entrada reabre la inyección.
    # Había SEIS copias distintas repartidas por los controllers y arreglar una
    # no arreglaba las otras. Ahora todas delegan en el único escape auditado.
    def esc(valor) = QueriesService.lit(valor)
  end
end
