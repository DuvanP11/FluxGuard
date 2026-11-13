# app/controllers/api/gamification_controller.rb
# Gamification Picap + Pibox — Score Operacional de Pilotos (0–5) dentro del portal.
#
# El motor (Gamification::Engine) y la extracción (db/gamification/*.sql) son el port
# del repo DuvanP11/Gamification_SU; los pesos y parámetros viven en config/gamification.
# La página es public/gamification/index.html (misma sesión del portal: X-Token).
#
# Rutas:
#   GET /api/gamification/config                       (→ configuracion) parámetros, pesos, bandas, tipos de búsqueda
#   GET /api/gamification/ranking?corte=&n=&solo_definitivos=&forzar=&mes=AAAA-MM&todos=1&restringidos=1
#         → si el corte ya está calculado: ranking; si no, arranca el job y devuelve status=running
#   GET /api/gamification/status/:job_id               polling del job
#   GET /api/gamification/detalle?corte=&piloto_id=&tipo=   desglose completo (Resumen Score)
#   GET /api/gamification/buscar?tipo=&valor=&corte=   quién es (Consulta de Datos) + su score
#   GET /api/gamification/historial?piloto_id=&tipo=&meses=   score y variables al cierre de cada mes
# La hoja de vida la da el módulo Consulta de Datos (/api/consulta_datos/buscar), que ya
# existe y ya está auditado y gateado por rol.
module Api
  class GamificationController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol

    ROLES_PERMITIDOS = %w[admin monitoreo financiero pibox it_tech].freeze
    N_MAX = 50

    def configuracion
      params_, pesos, reglas = Gamification::Servicio.config
      render json: limpiar({ ok: true, parametros: params_, pesos: pesos, reglas: reglas, hoy: hoy_bogota.iso8601,
                             tipos_busqueda: TIPOS_BUSQUEDA, bloques: { base: Gamification::Engine::BASE,
                                                                        mixtas: Gamification::Engine::MIXTAS,
                                                                        negativas: Gamification::Engine::NEGATIVAS } })
    end

    def ranking
      corte = corte_param
      return if performed?
      estado, job_id = Gamification::Servicio.pedir(corte, forzar: params[:forzar].to_s == "1")
      if estado == :job
        j = Gamification::Servicio.job(job_id)
        return render json: { ok: true, status: "running", job_id: job_id, corte: corte.iso8601, log: j[:log],
                              elapsed_sec: (Time.now - j[:t0]).round(1) }, status: :accepted
      end
      ds = Gamification::Servicio.dataset(corte)
      n = [[params[:n].to_i, 1].max, N_MAX].min
      n = 10 if params[:n].blank?
      solo_def = params[:solo_definitivos].to_s != "0"
      # mes=AAAA-MM: sólo pilotos cuyo último servicio cayó en ese mes; todos=1: lista completa;
      # restringidos=1: sólo los pilotos en estado RESTRINGIDO.
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (usá AAAA-MM)") unless mes.empty? || mes.match?(/\A\d{4}-\d{2}\z/)
      render json: limpiar({ ok: true, status: "done", corte: corte.iso8601, n_filas: ds[:filas].size,
                             extraido_en: ds[:extraido_en].iso8601, t_seg: ds[:t_seg], log: ds[:log],
                             ranking: Gamification::Servicio.ranking(ds[:filas], n, solo_def, mes: mes.presence,
                                                                     todos: params[:todos].to_s == "1",
                                                                     restringidos: params[:restringidos].to_s == "1") })
    end

    def status
      j = Gamification::Servicio.job(params[:job_id].to_s)
      return render json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found if j.nil?
      case j[:status]
      when :done  then render json: { ok: true, status: "done", corte: j[:corte], log: j[:log] }
      when :error then render json: { ok: false, status: "error", error: j[:error], log: j[:log] }, status: :internal_server_error
      else render json: { ok: true, status: "running", log: j[:log], elapsed_sec: (Time.now - j[:t0]).round(1) }, status: :accepted
      end
    end

    def detalle
      corte = corte_param
      return if performed?
      tipo = params[:tipo].to_s.upcase
      return error_param("tipo inválido") unless Gamification::Engine::TIPOS.include?(tipo)
      piloto_id = params[:piloto_id].to_s.strip
      return error_param("piloto_id inválido") unless piloto_id.match?(/\A[0-9a-fA-F]{24}\z/)
      d = Gamification::Servicio.detalle(corte, piloto_id, tipo)
      return render json: { ok: false, error: "piloto no encontrado en el corte #{corte.iso8601}" }, status: :not_found if d.nil?
      render json: limpiar({ ok: true, corte: corte.iso8601, detalle: d })
    end

    # GET /api/gamification/historial?piloto_id=&tipo=&meses=6 — evolución mensual de un piloto
    MESES_MAX = 12

    def historial
      piloto_id = params[:piloto_id].to_s.strip
      tipo = params[:tipo].to_s.upcase
      return error_param("piloto_id inválido") unless piloto_id.match?(/\A[0-9a-fA-F]{24}\z/)
      return error_param("tipo inválido") unless Gamification::Engine::TIPOS.include?(tipo)
      meses = [[params[:meses].to_i, 1].max, MESES_MAX].min
      meses = 6 if params[:meses].blank?
      t0 = Time.now
      filas = Gamification::Servicio.historial(piloto_id, tipo, meses, hoy_bogota)
      render json: limpiar({ ok: true, piloto_id: piloto_id, tipo: tipo, meses: filas, t_seg: (Time.now - t0).round(1) })
    rescue => e
      Rails.logger.error("[GamificationController#historial] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── Buscar: quién es + su score ─────────────────────────────────────────
    TIPOS_BUSQUEDA = { "id_usuario" => "ID de usuario", "documento" => "Número de documento", "placa" => "Placa",
                       "celular" => "Número de celular", "correo" => "Correo electrónico" }.freeze
    LIMITE = 50
    MAX_LARGO = 120

    def buscar
      tipo  = params[:tipo].to_s.strip.downcase
      valor = params[:valor].to_s.strip
      return error_param("Tipo de búsqueda inválido. Opciones: #{TIPOS_BUSQUEDA.keys.join(', ')}") unless TIPOS_BUSQUEDA.key?(tipo)
      return error_param("Escribí un valor para buscar") if valor.empty?
      return error_param("El valor es demasiado largo (máx. #{MAX_LARGO} caracteres)") if valor.length > MAX_LARGO
      corte = corte_param
      return if performed?

      condicion = condicion_para(tipo, valor)
      return error_param(condicion[:error]) if condicion.is_a?(Hash)

      sql   = QueriesService.format(QueriesService::Q_CONSULTA_DATOS, condicion: condicion, limite: LIMITE)
      filas = ch.query(sql, timeout: 120).map { |f| ficha(f) }
      # Con el dataset del corte en memoria el score sale de ahí; si no, se calcula al
      # momento para cada resultado (consultas filtradas por piloto: segundos), con tope
      # para no encadenar decenas de extracciones en una búsqueda ambigua.
      dataset_listo = !Gamification::Servicio.dataset(corte).nil?
      filas.each_with_index do |f, i|
        f["scores"] = (dataset_listo || i < 5) ? Gamification::Servicio.scores_de(corte, f["id_user"]) : nil
      end

      audit!(tipo: "api_call", modulo: "gamification",
             accion: "buscó piloto por #{TIPOS_BUSQUEDA[tipo]}: #{valor}",
             detalles: { tipo: tipo, valor: valor, resultados: filas.size, corte: corte.iso8601 })

      render json: limpiar({ ok: true, tipo: tipo, valor: valor, corte: corte.iso8601, dataset_listo: dataset_listo,
                             resultados: filas })
    rescue => e
      Rails.logger.error("[GamificationController#buscar] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    def validar_rol
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: { ok: false, error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}" },
             status: :forbidden
    end

    def error_param(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    def hoy_bogota
      Time.now.in_time_zone("America/Bogota").to_date
    end

    # Fecha de corte: hoy por defecto; nunca en el futuro.
    def corte_param
      s = params[:corte].to_s.strip
      return hoy_bogota if s.empty?
      d = Date.strptime(s, "%Y-%m-%d")
      return error_param("La fecha de corte no puede ser futura") if d > hoy_bogota
      d
    rescue ArgumentError
      error_param("Fecha de corte inválida (usá AAAA-MM-DD)")
      nil
    end

    # Mismas condiciones que Api::ConsultaDatosController#condicion_para (la placa se
    # resuelve con su misma detección de columna).
    def condicion_para(tipo, valor)
      v = esc(valor)
      case tipo
      when "id_usuario" then "toString(p._id) = '#{v}'"
      when "documento"  then "trim(toString(pwd.cod_identification)) = '#{v}'"
      when "correo"     then "lower(trim(toString(pwd.txt_email))) = '#{esc(valor.downcase)}'"
      when "celular"
        digitos = valor.gsub(/\D/, "")
        return { error: "El celular debe tener al menos un dígito" } if digitos.empty?
        "replaceRegexpAll(toString(pwd.txt_phone), '[^0-9]', '') = '#{esc(digitos)}'"
      when "placa"
        col = Api::ConsultaDatosController.col_placa
        return { error: "No se pudo ubicar la columna de placa en picapmongoprod.vehicles" } unless col
        QueriesService.format(QueriesService::Q_CONSULTA_DATOS_POR_PLACA, col_placa: col, placa: esc(valor.upcase.gsub(/\s+/, "")))
      end
    end

    # v3.3.170 (incidente 2026-10-01): esta función tenía su propia versión del
    # escape — `gsub("'", "''")` — que es exactamente la que el incidente probó
    # insuficiente en ClickHouse: un `\'` en la entrada reabre la inyección.
    # Había SEIS copias distintas repartidas por los controllers y arreglar una
    # no arreglaba las otras. Ahora todas delegan en el único escape auditado.
    def esc(valor) = QueriesService.lit(valor)

    def ficha(f)
      {
        "id_user" => f["id_user"].to_s, "nombre" => f["name_user"].to_s, "creacion_cuenta" => f["creacion_cuenta"].to_s,
        "documento" => f["cod_identification"].to_s, "correo" => f["txt_email"].to_s, "celular" => f["txt_phone"].to_s,
        "tipo_cuenta" => (f["status_enrollment"].to_s == "3" ? "Piloto" : "Pasajero"),
        "vinculacion" => { "asociado" => bool_ch(f["is_associated_driver"]), "dedicado" => bool_ch(f["is_dedicated_driver"]) },
        "estado" => { "expulsado" => bool_ch(f["status_expelled"]), "suspendido" => bool_ch(f["suspended_user"]),
                      "piloto_suspendido" => bool_ch(f["is_driver_suspended"]), "desactivado" => bool_ch(f["is_deactivated"]),
                      "sesion_bloqueada" => bool_ch(f["blocked_session"]) },
        "foto_url" => f["pssg_photo_url"].to_s,
      }
    end

    def bool_ch(v)
      s = v.to_s.strip.downcase
      return nil if s.empty? || s == "null"
      %w[true 1 t yes si sí].include?(s)
    end
  end
end
