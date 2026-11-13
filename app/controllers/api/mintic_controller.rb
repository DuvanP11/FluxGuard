# app/controllers/api/mintic_controller.rb
# v3.3.24 — Reporte MINTIC trimestral.
#
# Tres vistas:
#   • detallado_query     → filas crudas de la Q_MINTIC (bookings B2B Pibox CO del trimestre).
#   • detallado_facturas  → facturas PDF extraídas (botón "Convertir PDFs" o el extractor viejo).
#                            Se guardan en ClickHouse (MinticStore) y se ACUMULAN entre trimestres.
#   • informe_general     → cruce de query + facturas por NIT+período + columnas calculadas
#                            (CIUDAD REAL, CODIGO POSTAL, VALOR COBRADO = GMV / n_paquetes).
#
# El selector de período usa trimestres calendario:
#   1T: 01/01–31/03  |  2T: 01/04–30/06  |  3T: 01/07–30/09  |  4T: 01/10–31/12
#
# Permisos: admin / monitoreo / financiero.

module Api
  class MinticController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_mintic

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze
    LIMIT_UI         = 5_000

    ORDINAL_TRIMESTRE = { 1 => "1er", 2 => "2do", 3 => "3er", 4 => "4to" }.freeze

    # Storage en memoria de jobs async. Persiste mientras vive el proceso del
    # Rails (suficiente para queries de 1-5 min). Cleanup automático a los 30 min.
    # Cada pod tiene su propio @@jobs: con 2 réplicas el polling caía en el pod
    # equivocado y daba 404 (2026-10-01). Por eso el estado se replica también
    # en ClickHouse (JobsCompartidos) y job_status lo busca ahí si no lo tiene.
    @@jobs = {}
    @@jobs_mutex = Mutex.new

    JOB_TTL_SEC = 1_800  # 30 min — después se descartan automáticamente

    # Mapeo ciudad → código postal (según convención MINTIC).
    CIUDAD_A_CODIGO_POSTAL = {
      "bogota"        => "11001", "bogotá"   => "11001", "bogota d.c." => "11001", "bogotá d.c." => "11001",
      "envigado"      => "11001",
      "chia"          => "11001", "chía"     => "11001",
      "cali"          => "76001",
      "medellin"      => "5001",  "medellín" => "5001",
    }.freeze

    # Ciudades "alrededores" que se normalizan a Bogotá en la columna CIUDAD REAL.
    CIUDAD_REAL_BOGOTA = %w[
      bogota bogotá envigado chia chía soacha mosquera funza madrid facatativa facatativá
      zipaquira zipaquirá tocancipa tocancipá
    ].freeze

    CIUDAD_REAL_MEDELLIN = %w[
      medellin medellín bello itagui itagüí sabaneta rionegro
    ].freeze

    # GET /api/mintic/detallado_query?trimestre=2&anio=2026
    # ASYNC: devuelve 202 + job_id. Thread ejecuta la query en background.
    # Frontend hace polling vía GET /api/mintic/job_status/:job_id.
    def detallado_query
      kind  = "detallado_query"
      cache_key = "#{kind}_#{rango_cache_suffix}"

      # Si ya hay un job done para esta combinación, devolverlo directo.
      hit = buscar_job_done(cache_key)
      return render(json: hit[:result]) if hit

      # El rango de bookings sale del scope de facturas (auto-widen en trimestre,
      # rango elegido en modo meses). Ver rango_bookings.
      desde, hasta = rango_bookings(facturas_del_periodo(cargar_facturas_xlsx))

      job_id = lanzar_job(cache_key, kind, trimestre_param, anio_param) do
        # OPTIMIZACIÓN OOM: NO cargar las ~190k filas en RAM (reventaba el pod a
        # 1-2Gi). Los KPIs se agregan EN ClickHouse (GROUP BY empresa×ciudad → unos
        # cientos de filas) y la tabla en pantalla trae solo LIMIT_UI vía SQL.
        # Antes: rows = ejecutar_query(...) → 190k hashes en Ruby → OOMKill.
        body, settings = q_mintic_dividido(desde, hasta)
        stats = stats_query_agg(ejecutar_query_stats(body, settings))
        filas = ejecutar_query_detalle(body, settings, LIMIT_UI)
        limpiar({
          ok: true, async: false,
          trimestre: trimestre_param, anio: anio_param,
          desde: desde, hasta: hasta,
          total: stats[:total_paquetes],
          filas: filas,
          stats: stats,
        })
      end

      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    rescue => e
      Rails.logger.error("[MinticController#detallado_query] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/mintic/detallado_facturas?trimestre=2&anio=2026
    def detallado_facturas
      facturas = cargar_facturas_xlsx
      filtradas = facturas_del_periodo(facturas)   # emisión (trimestre) o solape de período (meses)
      desde, hasta = rango_bookings(filtradas)
      render json: limpiar({
        ok: true,
        trimestre: trimestre_param,
        anio: anio_param,
        modo: rango_meses_param ? "meses" : "trimestre",
        desde: desde, hasta: hasta,
        total_disponibles: facturas.size,
        total_periodo: filtradas.size,
        filas: filtradas.first(LIMIT_UI),
        stats: stats_facturas(filtradas),
      })
    rescue => e
      Rails.logger.error("[MinticController#detallado_facturas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/mintic/informe_general?trimestre=2&anio=2026
    # ASYNC: devuelve 202 + job_id (corre la Q_MINTIC en background + match facturas).
    def informe_general
      kind  = "informe_general"
      cache_key = "#{kind}_#{rango_cache_suffix}"

      hit = buscar_job_done(cache_key)
      return render(json: hit[:result]) if hit

      scope = facturas_del_periodo(cargar_facturas_xlsx)
      desde, hasta = rango_bookings(scope)
      calendario = periodo_sin_factura

      job_id = lanzar_job(cache_key, kind, trimestre_param, anio_param) do
        _informe_general_compute(desde, hasta, scope, periodo_sin_factura: calendario)
      end

      render json: { ok: true, async: true, job_id: job_id, status: "queued" }, status: :accepted
    rescue => e
      Rails.logger.error("[MinticController#informe_general] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/mintic/job_status/:job_id
    # Polling del estado de un job lanzado por detallado_query / informe_general.
    # Devuelve:
    #   - 202 + {status: 'running', elapsed: Xs}      → aún corriendo
    #   - 200 + {ok: true, ...resultado...}           → terminado OK
    #   - 500 + {ok: false, error: msg}               → falló
    #   - 404 + {ok: false, error: 'job no existe'}   → no encontrado o expirado
    def job_status
      job_id = params[:job_id].to_s
      cleanup_old_jobs
      job = @@jobs_mutex.synchronize { @@jobs[job_id]&.dup }
      # No está en la memoria de este pod: lo lanzó otro (o este se reinició).
      job ||= JobsCompartidos.leer(job_id)
      return render(json: { ok: false, error: "Job no encontrado o expirado (>30 min)" }, status: :not_found) if job.nil?
      case job[:status]
      when :done
        render json: job[:result]
      when :error
        render json: { ok: false, error: job[:error], job_id: job_id }, status: :internal_server_error
      else
        elapsed = (Time.now - job[:t0]).round(1)
        render json: {
          ok: true, async: true, status: "running",
          elapsed_sec: elapsed, job_id: job_id,
          kind: job[:kind], trimestre: job[:trimestre], anio: job[:anio],
        }, status: :accepted
      end
    end

    private

    # Helper: lanza un job en background. Devuelve job_id.
    # El estado se guarda en @@jobs (camino rápido) y además en dashboard_jobs
    # vía JobsCompartidos, para que el polling funcione aunque caiga en otro pod.
    def lanzar_job(cache_key, kind, trimestre, anio, &block)
      job_id = SecureRandom.hex(16)
      t0 = Time.now
      @@jobs_mutex.synchronize do
        @@jobs[job_id] = {
          status: :running,
          kind: kind, trimestre: trimestre, anio: anio,
          cache_key: cache_key,
          t0: t0,
        }
      end
      meta = { modulo: "mintic", kind: kind, cache_key: cache_key, t0: t0 }
      JobsCompartidos.registrar(job_id, **meta)
      Thread.new do
        begin
          result = block.call
          @@jobs_mutex.synchronize do
            @@jobs[job_id][:status] = :done
            @@jobs[job_id][:result] = result
            @@jobs[job_id][:t_elapsed] = Time.now - @@jobs[job_id][:t0]
          end
          Rails.logger.info("[MinticJob #{job_id}] #{kind} OK en #{@@jobs[job_id][:t_elapsed].round(1)}s")
          JobsCompartidos.terminar(job_id, **meta, resultado: result)
        rescue => e
          Rails.logger.error("[MinticJob #{job_id}] #{e.class}: #{e.message}")
          Rails.logger.error(e.backtrace.first(8).join("\n"))
          @@jobs_mutex.synchronize do
            @@jobs[job_id][:status] = :error
            @@jobs[job_id][:error] = ApplicationController.error_publico(e)
          end
          JobsCompartidos.fallar(job_id, **meta, error: ApplicationController.error_publico(e))
        end
      end
      job_id
    end

    # Si existe un job done para esta cache_key (≤30 min) lo devuelve para reuso.
    # Primero en memoria; si no, el que haya terminado en otro pod.
    def buscar_job_done(cache_key)
      local = @@jobs_mutex.synchronize do
        @@jobs.values.find { |j| j[:cache_key] == cache_key && j[:status] == :done }
      end
      local || JobsCompartidos.buscar_done(cache_key, ttl_sec: JOB_TTL_SEC)
    end

    def cleanup_old_jobs
      now = Time.now
      @@jobs_mutex.synchronize do
        @@jobs.delete_if { |_id, job| now - job[:t0] > JOB_TTL_SEC }
      end
    end

    # Lógica original de informe_general extraída para reuso desde el Thread.
    # scope_facturas = facturas en scope (ver facturas_del_periodo). El cruce se
    # hace SOLO contra ellas.
    #
    # OPTIMIZACIÓN OOM: en vez de traer las 33 columnas de las ~190k filas y armar
    # otro array de ~190k hashes de salida (reventaba el pod), se hace:
    #   1) query SLIM: solo las 8 columnas necesarias para el cruce.
    #   2) procesamiento INCREMENTAL: se acumulan reconciliación por factura/empresa
    #      y solo se guarda una MUESTRA de LIMIT_UI filas para la tabla.
    #
    # Reparto proporcional (garantiza Σ VALOR COBRADO por factura = Total_Pagar):
    #   %booking = GMV_booking / ΣGMV_factura ; valor_pq = %booking × Total / n_paq
    # periodo_sin_factura: [Date, Date] o nil. Las filas SIN factura fuera de ese
    # período se omiten (ver periodo_sin_factura); las facturadas entran siempre.
    def _informe_general_compute(desde, hasta, scope_facturas, periodo_sin_factura: nil)
      body, settings = q_mintic_dividido(desde, hasta)
      slim_sql = <<~SQL
        SELECT Booking_ID, NIT, Fecha_VERDADERA, GMV, Ciudad, Nombre_Compania, Estado_Paquete, id_paquete
        FROM (
        #{body}
        ) AS t
        #{settings}
      SQL
      t0 = Time.now
      bookings = ch.query(slim_sql, timeout: 600)
      Rails.logger.info("[MinticController] Q_MINTIC informe (slim) OK: #{bookings.size} filas en #{(Time.now - t0).round(1)}s")

      facturas_por_nit = scope_facturas.group_by { |f| nit_normalizar(f["NIT_Cliente"]) }
      facturas_idx     = scope_facturas.index_by { |f| f["Numero_Factura"].to_s }

      # Paquetes por booking (contador simple, sin materializar grupos).
      paquetes_por_booking = Hash.new(0)
      bookings.each { |b| paquetes_por_booking[b["Booking_ID"]] += 1 }

      # PASO 1: asignar factura a cada booking ÚNICO + ΣGMV por factura.
      factura_por_booking = {}
      gmv_por_factura     = Hash.new(0.0)
      visto_booking       = {}
      bookings.each do |b|
        bid = b["Booking_ID"]
        next if visto_booking.key?(bid)
        visto_booking[bid] = true
        nit_b   = nit_normalizar(b["NIT"])
        fecha_b = parse_fecha(b["Fecha_VERDADERA"])
        cand    = facturas_por_nit[nit_b] || []
        f_match = cand.find do |f|
          fi = parse_fecha_dmy(f["Fecha_Inicio_Periodo"])
          ff = parse_fecha_dmy(f["Fecha_Fin_Periodo"])
          fecha_b && fi && ff && fecha_b.between?(fi, ff)
        end
        factura_por_booking[bid] = f_match
        gmv_por_factura[f_match["Numero_Factura"]] += b["GMV"].to_f if f_match
      end

      # PASO 2: recorrer paquetes, dedup por (booking, paquete), calcular VALOR
      # COBRADO y acumular reconciliación. Solo se guardan LIMIT_UI filas de muestra.
      seen        = {}
      muestra     = []
      total_unico = 0
      omitidas_fuera = 0
      con_factura = 0
      valor_total = 0.0
      por_factura_acc = Hash.new { |h, k| h[k] = { paquetes: 0, valor: 0.0 } }
      por_empresa_acc = Hash.new { |h, k| h[k] = { paquetes: 0, valor: 0.0 } }

      # Filas CON factura: son las que van al histórico (y al Excel). Son pocas
      # (~3k por trimestre contra ~200k sin factura), así que se juntan en RAM.
      facturadas = []

      bookings.each do |b|
        bid = b["Booking_ID"]; pid = b["id_paquete"]
        key = "#{bid}|#{pid}"
        next if seen.key?(key)
        seen[key] = true

        f_match      = factura_por_booking[bid]
        # Sin factura y fuera del trimestre calendario: es un servicio de otro
        # trimestre que entró solo porque el rango se ensancha a los períodos de
        # las facturas (ej. junio en el 3T) — ya salió en su propio informe.
        if f_match.nil? && periodo_sin_factura
          fecha_b = parse_fecha(b["Fecha_VERDADERA"])
          unless fecha_b && fecha_b.between?(*periodo_sin_factura)
            omitidas_fuera += 1
            next
          end
        end
        total_unico += 1
        ciudad_pibox = b["Ciudad"].to_s
        n_paquetes   = [paquetes_por_booking[bid] || 1, 1].max
        gmv          = b["GMV"].to_f
        if f_match
          sum_gmv_fac = gmv_por_factura[f_match["Numero_Factura"]]
          total_pagar = f_match["Total_Pagar"].to_f
          pct         = sum_gmv_fac > 0 ? (gmv / sum_gmv_fac) : 0.0
          valor_cobr  = ((pct * total_pagar) / n_paquetes).round(2)
        else
          valor_cobr  = (gmv / n_paquetes).round(2)
        end

        num_fac = f_match ? f_match["Numero_Factura"] : ""
        empresa = b["Nombre_Compania"].to_s
        con_factura += 1 unless num_fac.empty?
        valor_total += valor_cobr
        gf = por_factura_acc[num_fac]; gf[:paquetes] += 1; gf[:valor] += valor_cobr
        ge = por_empresa_acc[empresa]; ge[:paquetes] += 1; ge[:valor] += valor_cobr

        cod_postal = codigo_postal_para(ciudad_pibox)
        fila = {
          "ID SERVICIO"             => bid,
          "ID PAQUETE"              => pid,
          "Factura"                 => num_fac,
          "NIT"                     => b["NIT"],
          "CLIENTE"                 => f_match ? f_match["Cliente"].to_s : "",
          "TIPO SERVICIO"           => "MASIVO",
          "codigo divipola origen"  => "",
          "codigo divipola destino" => "",
          "CIUDAD ORIGEN"           => ciudad_pibox,
          "CIUDAD DESTINO"          => ciudad_pibox,
          "CODIGO POSTAL ORIGEN"    => cod_postal,
          "CODIGO POSTAL DESTINO"   => cod_postal,
          "FECHA RECEPCIÓN"         => b["Fecha_VERDADERA"].to_s,
          "FECHA ENTREGA"           => b["Fecha_VERDADERA"].to_s,
          "PESO_KG"                 => "5KG",
          "EMPRESA"                 => empresa,
          "ESTADO PAQUETE"          => b["Estado_Paquete"],
          "VALOR COBRADO"           => valor_cobr,
          "CIUDAD REAL"             => mapear_ciudad_real(ciudad_pibox),
          "FECHA FACTURACION"       => f_match ? f_match["Fecha_Emision"] : "",
        }
        facturadas << fila unless num_fac.empty?
        muestra << fila if muestra.size < LIMIT_UI
      end

      historico = guardar_en_historico(facturadas, scope_facturas, desde, hasta)

      # Reconciliación por factura (Σ VALOR COBRADO vs Total_Pagar de la factura).
      por_factura = por_factura_acc.map do |num, g|
        tp   = facturas_idx[num] ? facturas_idx[num]["Total_Pagar"].to_f : nil
        suma = g[:valor].round(2)
        diff = tp ? (suma - tp).round(2) : nil
        {
          factura: num.empty? ? "(sin factura)" : num,
          paquetes: g[:paquetes],
          valor_cobrado_query: suma,
          total_pagar_factura: tp,
          diff: diff,
          cuadra: diff.nil? ? nil : diff.abs < 0.5,
        }
      end.sort_by { |h| -h[:paquetes] }

      por_empresa = por_empresa_acc.map do |emp, g|
        { empresa: emp, paquetes: g[:paquetes], valor_cobrado: g[:valor].round(2) }
      end.sort_by { |h| -h[:paquetes] }

      stats = {
        total:          total_unico,
        valor_total:    valor_total.round(2),
        por_factura:    por_factura.first(50),
        por_empresa:    por_empresa.first(30),
        total_facturas: (por_factura.map { |h| h[:factura] } - ["(sin factura)"]).size,
        total_empresas: por_empresa.size,
        reconciliacion: {
          facturas_cuadran:    por_factura.count { |h| h[:cuadra] == true },
          facturas_no_cuadran: por_factura.count { |h| h[:cuadra] == false },
          filas_sin_factura:   por_factura.count { |h| h[:cuadra].nil? },
        },
      }

      limpiar({
        ok: true,
        trimestre: trimestre_param,
        anio: anio_param,
        modo: rango_meses_param ? "meses" : "trimestre",
        desde: desde, hasta: hasta,
        total: total_unico,
        con_factura: con_factura,
        sin_factura: total_unico - con_factura,
        sin_factura_fuera_del_periodo: omitidas_fuera,
        historico: historico,
        filas: muestra,
        stats: stats,
      })
    end

    # Guarda en el histórico (ClickHouse) las filas de las facturas cuyo período
    # de servicio quedó ENTERO dentro del rango consultado. Una factura cortada
    # (modo meses con un rango que la parte) tiene el reparto proporcional mal
    # calculado —falta GMV del resto de su período— y no debe quedar guardada.
    # En modo trimestre el rango se ensancha a los períodos de las facturas, así
    # que entran todas. Si falla no tumba el informe: solo lo avisa.
    def guardar_en_historico(facturadas, scope_facturas, desde, hasta)
      d_ini, d_fin = Date.parse(desde.to_s), Date.parse(hasta.to_s)
      completas = scope_facturas.select do |f|
        fi = parse_fecha_dmy(f["Fecha_Inicio_Periodo"])
        ff = parse_fecha_dmy(f["Fecha_Fin_Periodo"])
        fi && ff && fi >= d_ini && ff <= d_fin
      end.map { |f| f["Numero_Factura"].to_s }.to_set
      filas = facturadas.select { |r| completas.include?(r["Factura"].to_s) }
      n = MinticStore.guardar_historico(filas)
      Rails.logger.info("[MinticController] histórico: #{n} filas de #{completas.size} facturas guardadas")
      { ok: true, filas: n, facturas: completas.size, omitidas: (scope_facturas.size - completas.size) }
    rescue => e
      Rails.logger.error("[MinticController] no se pudo guardar el histórico: #{e.class}: #{e.message}")
      { ok: false, error: ApplicationController.error_publico(e) }
    end

    public

    # POST /api/mintic/upload_facturas
    # Recibe el JSON de facturas (generado por mintic_facturas/procesar_facturas_mintic.py)
    # y lo guarda en storage/mintic/facturas.json para uso del controller.
    def upload_facturas
      archivo = params[:archivo] || params[:file]
      contenido = nil
      if archivo.respond_to?(:read)
        contenido = archivo.read
      elsif params[:json].is_a?(String) && params[:json].present?
        contenido = params[:json]
      elsif request.body.respond_to?(:read)
        request.body.rewind rescue nil
        contenido = request.body.read
      end

      if contenido.blank?
        return render(json: { ok: false, error: "Falta el archivo. Subí el JSON en el campo 'archivo' (multipart) o como body JSON." }, status: :bad_request)
      end

      # multipart files vienen con encoding ASCII-8BIT (binary). Forzarlo a
      # UTF-8 para que JSON.parse + File.write maneje caracteres con tildes/ñ
      # (ej. 'BOLIVAR PATIÑO', 'GOURMET') sin Encoding::UndefinedConversionError.
      contenido = contenido.force_encoding(Encoding::UTF_8) if contenido.respond_to?(:force_encoding)

      begin
        data = JSON.parse(contenido)
        raise "Esperaba un array de facturas" unless data.is_a?(Array)
        raise "Array vacío" if data.empty?
        primera = data.first
        %w[Numero_Factura NIT_Cliente Cliente Total_Pagar Fecha_Inicio_Periodo Fecha_Fin_Periodo Fecha_Emision].each do |campo|
          raise "Falta el campo '#{campo}' en las facturas (la primera tiene: #{primera.keys.join(', ')})" unless primera.key?(campo)
        end
      rescue JSON::ParserError => e
        return render(json: { ok: false, error: "JSON inválido" }, status: :bad_request)
      rescue RuntimeError => e
        # Solo los `raise "..."` de validación de arriba (mensajes propios).
        return render(json: { ok: false, error: e.message }, status: :bad_request)
      rescue => e
        return render_error_publico(e, status: :bad_request)
      end

      # Se guardan en ClickHouse y se ACUMULAN: antes el JSON iba a tmp/ del pod,
      # se perdía en cada deploy y cada subida pisaba la anterior (las facturas
      # del trimestre pasado desaparecían). Si ClickHouse falla, queda el
      # respaldo viejo en tmp/ para no bloquear el trabajo del día.
      guardado_en = "ClickHouse (dashboard_mintic_facturas)"
      begin
        MinticStore.guardar_facturas(data, usuario: current_usuario)
      rescue => e
        Rails.logger.error("[MinticController#upload_facturas] ClickHouse falló, uso tmp/: #{e.class}: #{e.message}")
        path = mintic_facturas_path
        FileUtils.mkdir_p(path.dirname)
        File.write(path, contenido)
        guardado_en = "tmp/mintic/facturas.json (temporal: ClickHouse no respondió — se pierde en el próximo deploy)"
      end

      # Pre-cómputo de stats útiles para mostrar al usuario.
      total_pagar = data.sum { |f| f["Total_Pagar"].to_f }.round(2)
      clientes_uniques = data.map { |f| f["Cliente"] }.uniq.compact.size
      facturas_min = data.map { |f| f["Numero_Factura"] }.compact.min
      facturas_max = data.map { |f| f["Numero_Factura"] }.compact.max

      render json: {
        ok: true,
        total_cargadas: data.size,
        total_pagar_acumulado: total_pagar,
        clientes_distintos: clientes_uniques,
        rango_facturas: "#{facturas_min} → #{facturas_max}",
        guardado_en: guardado_en,
        mensaje: "✓ Facturas guardadas. Se suman a las de trimestres anteriores y ya no se pierden con los deploys.",
      }
    rescue => e
      Rails.logger.error("[MinticController#upload_facturas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/mintic/enviar_email — pendiente Fase 3
    def enviar_email
      render json: { ok: false, error: "Email aún no implementado — pendiente Fase 3" }, status: :not_implemented
    end

    # GET /api/mintic/exportar?trimestre=2&anio=2026  (o mes_desde/mes_hasta)
    # Informe trimestral en .xlsx con el formato que se entregaba a mano
    # (Resumen, Informe General facturado, Historico y Reconciliacion). Se arma
    # desde ClickHouse, así que funciona desde cualquier pod y después de un
    # deploy; lo único que hace falta es haber cargado una vez el Informe
    # General del período (ahí se guardan sus filas en el histórico).
    def exportar
      scope = facturas_del_periodo(cargar_facturas_xlsx)
      if scope.empty?
        return render(json: { ok: false, codigo: "sin_facturas",
                              error: "No hay facturas cargadas para este período. Subí las facturas (o convertí los PDF) primero." },
                      status: :not_found)
      end

      nums = scope.map { |f| f["Numero_Factura"].to_s }
      t0   = Time.now
      hist = MinticStore.historico(hasta: fin_del_periodo, facturas: nums)
      exp  = MinticInformeExcelBuilder.new(titulo: titulo_periodo, filename: nombre_archivo_export,
                                           facturas: scope, historico: hist)
      if exp.actuales.empty?
        return render(json: { ok: false, codigo: "sin_informe",
                              error: "Todavía no se generó el Informe General de este período. Se carga ahora y después se descarga." },
                      status: :conflict)
      end

      archivo = exp.build
      Rails.logger.info("[MinticController#exportar] #{archivo[:filename]}: #{exp.actuales.size} filas del período, " \
                        "#{hist.size} de histórico, #{archivo[:data].bytesize} bytes en #{(Time.now - t0).round(1)}s")
      send_xlsx(archivo)
    rescue => e
      Rails.logger.error("[MinticController#exportar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    private

    # Último día del período: el histórico del Excel llega hasta acá.
    def fin_del_periodo
      r = rango_meses_param
      r ? r[1] : trimestre_a_fechas(trimestre_param, anio_param)[1]
    end

    def titulo_periodo
      r = rango_meses_param
      return "#{ORDINAL_TRIMESTRE[trimestre_param]} trimestre #{anio_param}" unless r
      "Meses #{r[0][0, 7]} a #{r[1][0, 7]}"
    end

    def nombre_archivo_export
      r = rango_meses_param
      r ? "Informe_MINTIC_#{r[0][0, 7]}_#{r[1][0, 7]}.xlsx" : "Informe_MINTIC_#{trimestre_param}T_#{anio_param}.xlsx"
    end

    def validar_rol_mintic
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    def trimestre_param
      t = params[:trimestre].to_i
      [1, 2, 3, 4].include?(t) ? t : 2  # default 2T
    end

    def anio_param
      a = params[:anio].to_i
      a > 2020 ? a : Date.today.year
    end

    # Devuelve [desde, hasta] como strings "YYYY-MM-DD" para el trimestre dado.
    def trimestre_a_fechas(t, anio)
      ranges = {
        1 => [Date.new(anio,  1,  1), Date.new(anio,  3, 31)],
        2 => [Date.new(anio,  4,  1), Date.new(anio,  6, 30)],
        3 => [Date.new(anio,  7,  1), Date.new(anio,  9, 30)],
        4 => [Date.new(anio, 10,  1), Date.new(anio, 12, 31)],
      }
      d, h = ranges[t]
      [d.strftime("%Y-%m-%d"), h.strftime("%Y-%m-%d")]
    end

    # ── MODO MESES vs TRIMESTRE (filtro flexible) ────────────────────────────
    # Si el front manda mes_desde/mes_hasta ("YYYY-MM") → MODO MESES: rango =
    # [1er día de mes_desde .. último día de mes_hasta]. Si no → MODO TRIMESTRE.
    def rango_meses_param
      md = params[:mes_desde].to_s
      mh = params[:mes_hasta].to_s
      return nil unless md.match?(/\A\d{4}-\d{2}\z/) && mh.match?(/\A\d{4}-\d{2}\z/)
      d = Date.strptime(md, "%Y-%m")
      h = Date.strptime(mh, "%Y-%m").next_month.prev_day  # último día del mes
      return nil if h < d
      [d.strftime("%Y-%m-%d"), h.strftime("%Y-%m-%d")]
    rescue ArgumentError
      nil
    end

    # Facturas EN SCOPE para la selección actual.
    #   • Modo meses     → facturas cuyo PERÍODO de servicio se solapa con el rango.
    #   • Modo trimestre → facturas EMITIDAS dentro del trimestre (Fecha_Emision).
    #     (Las facturas se emiten el mes siguiente al servicio; agrupar por emisión
    #      da el set completo de "facturas del trimestre".)
    def facturas_del_periodo(facturas)
      if (r = rango_meses_param)
        d_ini, d_fin = Date.parse(r[0]), Date.parse(r[1])
        facturas.select do |f|
          fi = parse_fecha_dmy(f["Fecha_Inicio_Periodo"])
          ff = parse_fecha_dmy(f["Fecha_Fin_Periodo"])
          fi && ff && fechas_se_solapan?(fi, ff, d_ini, d_fin)
        end
      else
        d_ini, d_fin = trimestre_a_fechas(trimestre_param, anio_param).map { |s| Date.parse(s) }
        facturas.select do |f|
          em = parse_fecha_dmy(f["Fecha_Emision"])
          em && em.between?(d_ini, d_fin)
        end
      end
    end

    # Rango [desde, hasta] de bookings a consultar.
    #   • Modo meses     → el rango de meses elegido.
    #   • Modo trimestre → AUTO-WIDEN: span de los períodos de servicio de las
    #     facturas del trimestre (captura servicios del mes anterior que cobran las
    #     facturas emitidas en el trimestre). Sin facturas → trimestre calendario.
    def rango_bookings(scope_facturas)
      r = rango_meses_param
      return r if r
      inis = scope_facturas.map { |f| parse_fecha_dmy(f["Fecha_Inicio_Periodo"]) }.compact
      fins = scope_facturas.map { |f| parse_fecha_dmy(f["Fecha_Fin_Periodo"]) }.compact
      q_ini, q_fin = trimestre_a_fechas(trimestre_param, anio_param).map { |s| Date.parse(s) }
      if inis.any? && fins.any?
        # Unión con el trimestre calendario: sin eso el 3T 2026 iba de 01-jun a
        # 15-sep (períodos de sus facturas) y los servicios del 16 al 30 de
        # septiembre no salían en ningún informe.
        [[inis.min, q_ini].min.strftime("%Y-%m-%d"), [fins.max, q_fin].max.strftime("%Y-%m-%d")]
      else
        [q_ini.strftime("%Y-%m-%d"), q_fin.strftime("%Y-%m-%d")]
      end
    end

    # Período en el que se muestran servicios SIN factura en el Informe General.
    #   • Modo trimestre → el trimestre calendario. El rango de bookings se
    #     ensancha a los períodos de las facturas (una factura emitida en julio
    #     cobra junio), pero un servicio de junio SIN factura del 3T ya salió en
    #     el informe del 2T: repetirlo lo mostraba "(sin factura)" dos veces.
    #   • Modo meses → nil (el rango ya es el que eligió el usuario).
    def periodo_sin_factura
      return nil if rango_meses_param
      trimestre_a_fechas(trimestre_param, anio_param).map { |s| Date.parse(s) }
    end

    # Sufijo único para la cache de jobs según modo/rango.
    def rango_cache_suffix
      # "r2": el rango del trimestre cambió (unión con el calendario) y el
      # Informe General filtra los sin factura; invalida resultados viejos.
      r = rango_meses_param
      r ? "r2_m#{r[0]}_#{r[1]}" : "r2_t#{trimestre_param}_#{anio_param}"
    end

    def ejecutar_query(desde, hasta)
      sql = QueriesService.format(QueriesService::Q_MINTIC,
                                  fecha_desde: desde, fecha_hasta: hasta)
      t0 = Time.now
      Rails.logger.info("[MinticController] Q_MINTIC inicio (desde=#{desde} hasta=#{hasta})")
      rows = ch.query(sql, timeout: 600)
      Rails.logger.info("[MinticController] Q_MINTIC OK: #{rows.size} filas en #{(Time.now - t0).round(1)}s")
      rows
    end

    # ── OPTIMIZACIÓN OOM (detallado_query) ───────────────────────────────────
    # Q_MINTIC devuelve ~190k filas y termina en un bloque `SETTINGS ...`. Cargar
    # todo en RAM reventaba el pod (OOMKilled a 1Gi/2Gi). Para agregarla (KPIs) o
    # limitarla (tabla) sin recorrer las 190k en Ruby, partimos la query en
    # [cuerpo, settings] y la recomponemos según el uso. Validado: mismos KPIs que
    # stats_query, pero Ruby retiene cientos de filas en vez de 190k.

    # Divide Q_MINTIC en [cuerpo, settings]. El SETTINGS final debe quedar por
    # fuera para poder envolver el cuerpo como subquery / anexarle un LIMIT.
    def q_mintic_dividido(desde, hasta)
      full = QueriesService.format(QueriesService::Q_MINTIC,
                                   fecha_desde: desde, fecha_hasta: hasta)
      idx = full.rindex(/^\s*SETTINGS\b/)
      raise "Q_MINTIC sin bloque SETTINGS (no se puede optimizar)" unless idx
      [full[0...idx], full[idx..]]
    end

    # KPIs agregados EN ClickHouse (GROUP BY empresa×ciudad). De estos grupos se
    # derivan todos los stats en Ruby, sin traer las filas crudas.
    def ejecutar_query_stats(body, settings)
      sql = <<~SQL
        SELECT
          Nombre_Compania       AS empresa,
          Ciudad                AS ciudad,
          uniqExact(Booking_ID) AS servicios,
          count()               AS paquetes,
          sum(GMV)              AS gmv
        FROM (
        #{body}
        ) AS t
        GROUP BY empresa, ciudad
        #{settings}
      SQL
      t0 = Time.now
      rows = ch.query(sql, timeout: 600)
      Rails.logger.info("[MinticController] Q_MINTIC stats OK: #{rows.size} grupos en #{(Time.now - t0).round(1)}s")
      rows
    end

    # Filas de detalle para la tabla en pantalla: LIMIT aplicado EN SQL (no en Ruby).
    def ejecutar_query_detalle(body, settings, limit)
      sql = "#{body}\nLIMIT #{limit.to_i}\n#{settings}"
      t0 = Time.now
      rows = ch.query(sql, timeout: 600)
      Rails.logger.info("[MinticController] Q_MINTIC detalle OK: #{rows.size} filas (LIMIT #{limit}) en #{(Time.now - t0).round(1)}s")
      rows
    end

    # Deriva los MISMOS stats que stats_query, pero desde los grupos agregados.
    def stats_query_agg(agg)
      {
        total_bookings: agg.sum { |r| r["servicios"].to_i },
        total_paquetes: agg.sum { |r| r["paquetes"].to_i },
        gmv_total:      agg.sum { |r| r["gmv"].to_f }.round(2),
        por_empresa:    agg.group_by { |r| r["empresa"].to_s }
                           .map { |k, g| { empresa: k,
                                           paquetes: g.sum { |r| r["paquetes"].to_i },
                                           gmv: g.sum { |r| r["gmv"].to_f }.round(2) } }
                           .sort_by { |h| -h[:paquetes] }
                           .first(20),
        por_ciudad:     agg.group_by { |r| r["ciudad"].to_s }
                           .map { |k, g| { ciudad: k, paquetes: g.sum { |r| r["paquetes"].to_i } } }
                           .sort_by { |h| -h[:paquetes] }
                           .first(15),
      }
    end

    # Lee facturas extraídas (JSON) del directorio tmp/mintic/.
    # El archivo es generado por el extractor Python (mintic_facturas/procesar_facturas_mintic.py)
    # que escribe un .json paralelo al .xlsx con los mismos campos.
    # Convención: tmp/mintic/facturas.json (acumulativo — el usuario lo sube vía /upload_facturas).
    # OJO: en k8s el directorio /app/storage es read-only, por eso usamos tmp/
    # (Rails.root.join("tmp") siempre es escribible). Trade-off: se pierde
    # al reiniciar el pod — el operador re-sube el JSON.
    # Cada elemento del array tiene los 11 campos del dataclass FacturaExtraida:
    #   Archivo, Numero_Factura, NIT_Cliente, Cliente, Ciudad,
    #   Fecha_Emision, Fecha_Vencimiento, Total_Pagar,
    #   Fecha_Inicio_Periodo, Fecha_Fin_Periodo, Periodo_Completo.
    #
    # Desde que existe MinticStore la fuente es ClickHouse (acumulado de todos
    # los trimestres). El JSON de tmp/ queda como respaldo: si ClickHouse no
    # respondió al subir, sus facturas se suman a las de la tabla.
    def cargar_facturas_xlsx
      @facturas_cache ||= begin
        de_ch  = MinticStore.facturas || []
        de_tmp = File.exist?(mintic_facturas_path) ? JSON.parse(File.read(mintic_facturas_path)) : []
        ya = de_ch.map { |f| f["Numero_Factura"].to_s }.to_set
        de_ch + de_tmp.reject { |f| ya.include?(f["Numero_Factura"].to_s) }
      end
    rescue => e
      Rails.logger.error("[MinticController] Error leyendo facturas: #{e.message}")
      []
    end

    def mintic_facturas_path
      Rails.root.join("tmp", "mintic", "facturas.json")
    end

    # Quita guiones, espacios, y opcionalmente el dígito de verificación (último).
    # Para match: comparar los primeros 9 dígitos del NIT (el DV no es estable).
    def nit_normalizar(nit)
      d = nit.to_s.gsub(/[^\d]/, "")
      return "" if d.empty?
      d.length >= 10 ? d[0..8] : d  # solo los primeros 9 dígitos
    end

    # Parsea "DD/MM/YYYY" → Date.
    def parse_fecha_dmy(s)
      return nil if s.nil? || s.to_s.strip.empty?
      partes = s.to_s.split("/")
      return nil unless partes.size == 3
      Date.new(partes[2].to_i, partes[1].to_i, partes[0].to_i)
    rescue
      nil
    end

    # Parsea "YYYY-MM-DD" o Date → Date.
    def parse_fecha(s)
      return s if s.is_a?(Date)
      Date.parse(s.to_s)
    rescue
      nil
    end

    def fechas_se_solapan?(a_ini, a_fin, b_ini, b_fin)
      return false unless a_ini && a_fin && b_ini && b_fin
      a_ini <= b_fin && b_ini <= a_fin
    end

    def codigo_postal_para(ciudad)
      CIUDAD_A_CODIGO_POSTAL[ciudad.to_s.strip.downcase] || ""
    end

    def mapear_ciudad_real(ciudad)
      c = ciudad.to_s.strip.downcase
      return "Medellin" if CIUDAD_REAL_MEDELLIN.include?(c)
      "Bogota"  # Bogotá + alrededores + cualquier otra
    end

    # Stats agregados sobre las filas crudas del query.
    def stats_query(rows)
      {
        total_bookings:  rows.uniq { |r| r["Booking_ID"] }.size,
        total_paquetes:  rows.size,
        gmv_total:       rows.sum { |r| r["GMV"].to_f }.round(2),
        por_empresa:     rows.group_by { |r| r["Nombre_Compania"].to_s }
                             .map { |k, g| { empresa: k, paquetes: g.size, gmv: g.sum { |r| r["GMV"].to_f }.round(2) } }
                             .sort_by { |h| -h[:paquetes] }
                             .first(20),
        por_ciudad:      rows.group_by { |r| r["Ciudad"].to_s }
                             .map { |k, g| { ciudad: k, paquetes: g.size } }
                             .sort_by { |h| -h[:paquetes] }
                             .first(15),
      }
    end

    def stats_facturas(filas)
      {
        total:        filas.size,
        monto_total:  filas.sum { |f| f["Total_Pagar"].to_f }.round(2),
        por_cliente:  filas.group_by { |f| f["Cliente"].to_s }
                           .map { |k, g| { cliente: k, cant: g.size, monto: g.sum { |f| f["Total_Pagar"].to_f }.round(2) } }
                           .sort_by { |h| -h[:monto] }
                           .first(20),
      }
    end

    def stats_informe(filas, facturas_disponibles = [])
      # Index de facturas por número para poder mostrar el Total_Pagar real.
      facturas_idx = facturas_disponibles.index_by { |f| f["Numero_Factura"].to_s }

      por_factura = filas.group_by { |f| f["Factura"].to_s }
                         .map { |k, g|
                           total_pagar_real = facturas_idx[k] ? facturas_idx[k]["Total_Pagar"].to_f : nil
                           suma_calc        = g.sum { |f| f["VALOR COBRADO"].to_f }.round(2)
                           diff             = total_pagar_real ? (suma_calc - total_pagar_real).round(2) : nil
                           {
                             factura: k.presence || "(sin factura)",
                             paquetes: g.size,
                             valor_cobrado_query: suma_calc,
                             total_pagar_factura: total_pagar_real,
                             diff: diff,
                             cuadra: diff.nil? ? nil : diff.abs < 0.5,  # tolerancia 0.5 COP
                           }
                         }
                         .sort_by { |h| -h[:paquetes] }
      por_empresa = filas.group_by { |f| f["EMPRESA"].to_s }
                         .map { |k, g| {
                           empresa: k,
                           paquetes: g.size,
                           valor_cobrado: g.sum { |f| f["VALOR COBRADO"].to_f }.round(2),
                         } }
                         .sort_by { |h| -h[:paquetes] }

      # Reconciliación global: cuántas facturas cuadran exacto, cuántas no.
      cuadran      = por_factura.count { |h| h[:cuadra] == true }
      no_cuadran   = por_factura.count { |h| h[:cuadra] == false }
      sin_factura  = por_factura.count { |h| h[:cuadra].nil? }

      {
        total:                   filas.size,
        valor_total:             filas.sum { |f| f["VALOR COBRADO"].to_f }.round(2),
        por_factura:             por_factura.first(50),
        por_empresa:             por_empresa.first(30),
        total_facturas:          (por_factura.map { |h| h[:factura] } - ["(sin factura)"]).size,
        total_empresas:          por_empresa.size,
        reconciliacion: {
          facturas_cuadran:      cuadran,
          facturas_no_cuadran:   no_cuadran,
          filas_sin_factura:     sin_factura,
        },
      }
    end

    def limpiar(obj)
      ClickhouseClient.limpiar(obj)
    end
  end
end
