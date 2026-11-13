# app/controllers/api/auditoria_controller.rb
# Auditoría comercial — Comisiones + Créditos (api.py 4047-4395).
# Comparte la query Q_AUDITORIA_BASE (companies × fare_configs).
# Diferencia: cada endpoint clasifica con reglas distintas.

module Api
  class AuditoriaController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_tarifas, only: %i[tarifas exportar_tarifas enviar_email_tarifas marcar_tarifa_ajustada]

    # v3.3.152 — Roles del submódulo Tarifas. Espeja el gate del sidebar
    # (`sbg-auditoria` en dashboard.js): si cambia uno, cambiar el otro. El
    # del frontend es cosmética; ESTE es el que manda.
    ROLES_TARIFAS = %w[admin monitoreo financiero pibox operaciones it_tech].freeze

    # GET /api/auditoria/comisiones
    def comisiones
      rows = run_auditoria
      filtrar_por_id!(rows, "company")
      resumen = resumen_alertas(rows, :alertas_comision)
      alertas = rows.reject { |r| r[:ok_comision] || r[:resuelto_comision] }
                    .sort_by { |r| -r[:alertas_comision].size }
      # Cuando hay búsqueda activa (q con ≥4 chars), también devolver las filas
      # que están OK o ya fueron marcadas como ajustadas — para que el usuario
      # vea el estado completo de la company/tarifa que busca.
      search_active = params[:q].to_s.strip.length >= 4
      observaciones = if search_active
        rows.select { |r| r[:ok_comision] || r[:resuelto_comision] }
            .map { |r| r.merge(estado_observacion: r[:resuelto_comision] ? "ajustado" : "ok") }
      else
        []
      end
      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        resumen: resumen,
        alertas: alertas.first(500),
        observaciones: observaciones.first(500),
        search_active: search_active,
        total_filas: rows.size,
        resueltas_count: rows.count { |r| r[:resuelto_comision] },
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#comisiones] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/auditoria/resolver { tarifa_id, ambito (comision|credito), motivo? }
    # Marca una alerta como ajustada por el comercial. Quita la fila del listado
    # de alertas hasta que alguien la desmarque (DELETE) o el dato fuente cambie.
    def resolver
      tarifa_id = params[:tarifa_id].to_s.strip
      ambito    = params[:ambito].to_s.strip.downcase
      motivo    = params[:motivo].to_s.strip[0, 500]

      return render(json: { ok: false, error: "tarifa_id requerido" }, status: :bad_request) if tarifa_id.empty?
      # v3.3.149: + sin_tarifa. Para ese ámbito la clave que llega en
      # `tarifa_id` es el COMPANY ID — ver AMBITO_SIN_TARIFA.
      # v3.3.152: + tarifa_baja. Para ese ámbito la clave que llega en
      # `tarifa_id` es "<fare_config _id>|<modalidad>" — ver AMBITO_TARIFA.
      return render(json: { ok: false, error: "ambito debe ser 'comision', 'credito', 'sin_tarifa' o 'tarifa_baja'" }, status: :bad_request) unless %w[comision credito sin_tarifa tarifa_baja].include?(ambito)

      AuditoriaResolucion.registrar(tarifa_id: tarifa_id, ambito: ambito, motivo: motivo, por: current_usuario)
      render json: { ok: true, tarifa_id: tarifa_id, ambito: ambito }
    rescue => e
      Rails.logger.error("[AuditoriaController#resolver] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # DELETE /api/auditoria/resolver?tarifa_id=...&ambito=...
    # Desmarca: inserta un nuevo registro con activo=0 (más nuevo gana).
    def desresolver
      tarifa_id = params[:tarifa_id].to_s.strip
      ambito    = params[:ambito].to_s.strip.downcase

      return render(json: { ok: false, error: "tarifa_id requerido" }, status: :bad_request) if tarifa_id.empty?
      return render(json: { ok: false, error: "ambito inválido" }, status: :bad_request) unless %w[comision credito sin_tarifa tarifa_baja].include?(ambito)

      AuditoriaResolucion.registrar(tarifa_id: tarifa_id, ambito: ambito, por: current_usuario, activo: 0)
      render json: { ok: true, tarifa_id: tarifa_id, ambito: ambito }
    rescue => e
      Rails.logger.error("[AuditoriaController#desresolver] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/auditoria/tarifas/ajustada { tarifa_id, modalidad }
    # El botón "✅ Ya quedó ajustada" de las tarjetas de Google Chat abre
    # /tarifa_ajustada/, y esa página llama acá. Deja la misma marca que el
    # botón del submódulo (ámbito tarifa_baja, clave "<tarifa>|<modalidad>") y
    # avisa en el espacio. El ✅ definitivo lo da Tarifas::ReporteChat cuando
    # la réplica muestra el valor nuevo.
    def marcar_tarifa_ajustada
      tarifa_id = params[:tarifa_id].to_s.strip
      modalidad = params[:modalidad].to_s.strip
      unless tarifa_id.match?(/\A[0-9a-f]{24}\z/) && TARIFAS_REFERENCIA.key?(modalidad)
        return render(json: { ok: false, error: "Tarifa o modalidad inválida" }, status: :bad_request)
      end

      AuditoriaResolucion.registrar(tarifa_id: "#{tarifa_id}|#{modalidad}", ambito: AMBITO_TARIFA,
                                    motivo: "Marcada desde Google Chat", por: current_usuario)

      res = Tarifas::ReporteChat.marcada_desde_chat(tarifa_id: tarifa_id, modalidad: modalidad,
                                                    usuario: current_usuario.to_s)
      render json: limpiar({ ok: true, **res })
    rescue => e
      Rails.logger.error("[AuditoriaController#marcar_tarifa_ajustada] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/auditoria/tarifas/reporte_chat { modo: diario|verificar|avance|cierre, forzar }
    # Dispara el reporte a mano (solo admin). Corre en un hilo: el diario
    # publica una tarjeta por segundo y no cabe en el timeout del request.
    def reporte_chat_tarifas
      return require_admin! unless current_rol == "admin"

      modo   = %w[diario verificar avance cierre].include?(params[:modo].to_s) ? params[:modo].to_s : "diario"
      forzar = params[:forzar].to_s == "1"
      Thread.new do
        Rails.application.executor.wrap do
          res = Tarifas::ReporteChat.ejecutar(modo: modo, forzar: forzar)
          Rails.logger.info("[reporte_chat_tarifas] #{res.inspect}")
        rescue => e
          Rails.logger.error("[reporte_chat_tarifas] #{e.class}: #{e.message}")
        end
      end
      render json: { ok: true, queued: true, modo: modo }, status: :accepted
    end

    # GET /api/auditoria/creditos
    def creditos
      rows = run_auditoria
      filtrar_por_id!(rows, "company")
      resumen = resumen_alertas(rows, :alertas_credito)
      alertas = rows.reject { |r| r[:ok_credito] || r[:resuelto_credito] }
                    .sort_by { |r| -(r[:credit] || 0).abs }
      search_active = params[:q].to_s.strip.length >= 4
      observaciones = if search_active
        rows.select { |r| r[:ok_credito] || r[:resuelto_credito] }
            .map { |r| r.merge(estado_observacion: r[:resuelto_credito] ? "ajustado" : "ok") }
      else
        []
      end
      dist = {
        credit_9999: rows.count { |r| r[:credit] == 9999 },
        credit_0:    rows.count { |r| r[:credit] == 0 },
        credit_pos:  rows.count { |r| (r[:credit] || 0) > 0 && r[:credit] != 9999 },
        v_total_credito: rows.reject { |r| [0, 9999].include?(r[:credit]) }.sum { |r| r[:credit] || 0 }.round(2),
      }
      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        resumen: resumen,
        alertas: alertas.first(500),
        observaciones: observaciones.first(500),
        search_active: search_active,
        dist_credito: dist,
        total_filas: rows.size,
        resueltas_count: rows.count { |r| r[:resuelto_credito] },
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#creditos] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/sin_tarifas
    # v3.3.149 — Clientes Sin Tarifas. Devuelve la estadística y el detalle en
    # la MISMA respuesta, igual que comisiones y créditos: los dos tabs del
    # submódulo se pintan de una sola carga y no pueden mostrar cortes
    # distintos de los mismos filtros.
    def sin_tarifas
      rows    = run_sin_tarifas
      resumen = resumen_sin_tarifas(rows)
      # El detalle son los clientes CON hallazgo (sin tarifa o en NULL) que el
      # comercial todavía no marcó como resueltos. Los 'ok' nunca son alerta:
      # están acá para que la estadística tenga denominador y para que una
      # búsqueda por nombre muestre también al cliente que sí está bien.
      alertas = rows.reject { |r| r[:clase] == "ok" || r[:resuelto] }
      search_active = params[:busqueda].to_s.strip.length >= 3
      observaciones = if search_active
        rows.select { |r| r[:clase] == "ok" || r[:resuelto] }
            .map { |r| r.merge(estado_observacion: r[:resuelto] ? "ajustado" : "ok") }
      else
        []
      end

      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        resumen: resumen,
        alertas: alertas.first(2000),
        observaciones: observaciones.first(500),
        search_active: search_active,
        total_filas: rows.size,
        resueltas_count: rows.count { |r| r[:resuelto] },
        truncado: alertas.size > 2000,
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#sin_tarifas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/tarifas
    # v3.3.152 — Auditoría de la tarifa mínima. Devuelve la estadística y el
    # detalle en la MISMA respuesta, igual que los otros submódulos: los dos
    # tabs se pintan de una sola carga y no pueden mostrar cortes distintos.
    def tarifas
      rows    = run_tarifas
      resumen = resumen_tarifas(rows)
      # El detalle son las líneas con hallazgo que el comercial todavía no
      # marcó. Las 'ok' y las 'sin_referencia' NO son alerta: siempre entran en
      # la estadística (son el denominador) pero sólo se listan si quien
      # consulta prendió su botón.
      #
      # ⚠️ El recorte por clase se hace acá y no en la query a propósito: la
      # estadística tiene que salir SIEMPRE del universo completo. Filtrando en
      # SQL, prender sólo "Tarifa baja" dejaría el "% con hallazgo" en 100%.
      clases = params[:clases].to_s.split(",").map(&:strip)
                              .select { |c| TARIFAS_CLASES.include?(c) }.uniq
      clases = TARIFAS_CLASES_ALERTA if clases.empty?
      alertas = rows.select { |r| clases.include?(r[:clase]) }
                    .reject { |r| r[:resuelto] }
                    .sort_by { |r| [TARIFAS_CLASES.index(r[:clase]) || 9, r[:brecha] || 0] }
      search_active = params[:busqueda].to_s.strip.length >= 3
      observaciones = if search_active
        rows.select { |r| !clases.include?(r[:clase]) || r[:resuelto] }
            .map { |r| r.merge(estado_observacion: r[:resuelto] ? "ajustado" : r[:clase]) }
      else
        []
      end

      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        resumen: resumen,
        alertas: alertas.first(TARIFAS_LIMITE_ALERTAS),
        observaciones: observaciones.first(500),
        search_active: search_active,
        clases: clases,
        total_filas: rows.size,
        resueltas_count: rows.count { |r| r[:resuelto] },
        truncado: alertas.size > TARIFAS_LIMITE_ALERTAS,
        # La tabla de referencia viaja con la respuesta para que la pantalla
        # pueda mostrar contra qué se está comparando. Sin esto, el usuario ve
        # un "esperado 7.300" sin forma de saber de dónde salió.
        referencia: TARIFAS_REFERENCIA,
        tolerancia: TARIFAS_TOLERANCIA,
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#tarifas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/tarifas/exportar
    def exportar_tarifas
      rows = run_tarifas
      xlsx = build_tarifas_xlsx(rows, desde_param, hasta_param)
      send_xlsx(xlsx)
    rescue => e
      Rails.logger.error("[AuditoriaController#exportar_tarifas] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # POST /api/auditoria/tarifas/enviar_email
    def enviar_email_tarifas
      to_list  = BackgroundMailerHelper.parse_email_list(params[:email] || params[:to])
      cc_list  = BackgroundMailerHelper.parse_email_list(params[:cc])
      bcc_list = BackgroundMailerHelper.parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      usuario  = current_usuario.to_s
      hoy      = Time.now.strftime("%Y-%m-%d")
      desde    = desde_param
      hasta    = hasta_param

      return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request) if to_list.empty?
      _v, invalids = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      return render(json: { ok: false, error: "Email(s) inválido(s): #{invalids.join(', ')}" }, status: :bad_request) if invalids.any?

      # Las filas se calculan ANTES de encolar: dentro del bloque en background
      # no hay request, y `params` ya no existiría para rearmar los filtros.
      rows = run_tarifas

      BackgroundMailerHelper.run("AuditoriaTarifas") do
        xlsx = build_tarifas_xlsx(rows, desde, hasta)
        filename = "Picap_Auditoria_Tarifas_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Auditoría de Tarifas · #{desde} → #{hasta}" : asunto,
          html: html_email_v321("🧾 Auditoría de Tarifas", "linear-gradient(90deg,#0ea5e9,#0c4a6e)", "#0ea5e9", "#F0F9FF",
                                desde, hasta, mensaje, usuario,
                                "Tarifas configuradas por debajo del mínimo acordado con Comercial " \
                                "(distancia, horas y paquetería). El adjunto trae la estadística, la tabla " \
                                "de referencia contra la que se compara y el detalle línea por línea."),
          attachment_bytes: xlsx[:data], attachment_filename: filename,
        )
      end

      render json: { ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Informe en proceso. El email llegará en unos minutos." }, status: :accepted
    rescue => e
      Rails.logger.error("[AuditoriaController#enviar_email_tarifas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/comerciales
    # v3.3.150 — Reparto de la cartera por comercial (KAM).
    #
    # Devuelve la estadística Y la lista completa de clientes en la misma
    # respuesta: al hacer clic en un comercial el detalle se abre SIN otro viaje
    # al servidor, y así la tarjeta y el listado no pueden discrepar (si la
    # tarjeta dice 40 clientes, salen esos 40).
    def comerciales
      rows = run_comerciales
      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        resumen:  resumen_comerciales(rows),
        clientes: rows.first(20_000),
        total_filas: rows.size,
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#comerciales] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/comerciales/cliente?company_id=...
    # La ficha de UN cliente: sus tarifas con el desglose completo, sus sedes y
    # sus administradores. Los datos escalares (razón social, NIT, crédito…) ya
    # viajaron en #comerciales, así que acá sólo va lo que no cabía por cliente.
    def comerciales_cliente
      cid = params[:company_id].to_s.strip
      unless cid =~ /\A[a-fA-F0-9]{24}\z/
        return render(json: { ok: false, error: "company_id inválido" }, status: :bad_request)
      end

      tarifas = ch.query(QueriesService.format(QueriesService::Q_AUDITORIA_CLIENTE_TARIFAS, company_id: cid))
      entorno = ch.query(QueriesService.format(QueriesService::Q_AUDITORIA_CLIENTE_ENTORNO, company_id: cid))

      # Mismo motivo que en #comerciales_pilotos: la lista de administradores
      # trae el correo real de cada persona.
      audit!(
        tipo: "api_call", modulo: "auditoria_comerciales",
        accion: "abrió la ficha del cliente #{cid}",
        detalles: { company_id: cid, tarifas: tarifas.size, entorno: entorno.size },
      )

      render json: limpiar({
        ok: true,
        company_id: cid,
        tarifas: tarifas.map { |t| fila_tarifa(t) },
        sedes:   entorno.select { |e| e["tipo"] == "sede"  }.map { |e| fila_entorno(e) },
        admins:  entorno.select { |e| e["tipo"] == "admin" }.map { |e| fila_entorno(e) },
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#comerciales_cliente] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/comerciales/pilotos?company_id=&desde=&hasta=
    # v3.3.151 — Los pilotos que le prestaron servicio a un cliente.
    #
    # Va en su propio endpoint y no dentro de #comerciales_cliente porque es la
    # consulta más cara de la ficha: agrupa TODOS los bookings del cliente en la
    # ventana. Cruz Verde tiene 53.083 pilotos distintos en 18 meses, así que
    # cargarla siempre haría lenta una ficha que casi siempre se abre para ver
    # las tarifas.
    LIMITE_PILOTOS_CLIENTE = 300

    def comerciales_pilotos
      cid = params[:company_id].to_s.strip
      unless cid =~ /\A[a-fA-F0-9]{24}\z/
        return render(json: { ok: false, error: "company_id inválido" }, status: :bad_request)
      end

      filas = ch.query(QueriesService.format(
        QueriesService::Q_AUDITORIA_CLIENTE_PILOTOS,
        company_id: cid, desde: desde_param, hasta: hasta_param,
        limite: LIMITE_PILOTOS_CLIENTE,
      ), timeout: 180)

      # ⚠️ Este listado muestra DATOS PERSONALES reales (correo y celular de
      # hasta 300 pilotos). El módulo Consulta de Datos audita cada consulta de
      # PII y acá tiene que ser igual: si mañana hay que responder quién vio los
      # contactos de los pilotos de un cliente, la respuesta tiene que existir.
      audit!(
        tipo: "api_call", modulo: "auditoria_comerciales",
        accion: "consultó los pilotos (con contacto) del cliente #{cid}",
        detalles: { company_id: cid, resultados: filas.size },
      )

      render json: limpiar({
        ok: true,
        company_id: cid,
        # `total` sale de la query, no del largo del listado: con el recorte
        # activo son cifras distintas y decir el largo sería mentir.
        total: filas.first ? filas.first["total_pilotos"].to_i : 0,
        limite: LIMITE_PILOTOS_CLIENTE,
        pilotos: filas.map { |f|
          { piloto_id: f["piloto_id"].to_s, nombre: f["nombre"].to_s,
            celular: f["celular"].to_s, correo: f["correo"].to_s,
            expulsado: f["expulsado"].to_i == 1, suspendido: f["suspendido"].to_i == 1,
            servicios: f["servicios"].to_i, ultimo_servicio: f["ultimo_servicio"].to_s[0, 16] }
        },
      })
    rescue => e
      Rails.logger.error("[AuditoriaController#comerciales_pilotos] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/sin_tarifas/exportar
    # v3.3.149 — Informe de Clientes Sin Tarifas: portada con la estadística y
    # una hoja de detalle con las mismas columnas del listado.
    #
    # Va como endpoint propio y no como una hoja más de #exportar porque los dos
    # submódulos se filtran con parámetros distintos (acá hay creación de la
    # company, país y clase). Colgarlo del otro obligaría a correr también la
    # query de tarifas para un archivo que no la usa.
    def exportar_sin_tarifas
      rows  = run_sin_tarifas
      xlsx  = build_sin_tarifas_xlsx(rows, desde_param, hasta_param)
      send_xlsx(xlsx)
    rescue => e
      Rails.logger.error("[AuditoriaController#exportar_sin_tarifas] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # POST /api/auditoria/sin_tarifas/enviar_email
    def enviar_email_sin_tarifas
      to_list  = BackgroundMailerHelper.parse_email_list(params[:email] || params[:to])
      cc_list  = BackgroundMailerHelper.parse_email_list(params[:cc])
      bcc_list = BackgroundMailerHelper.parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      desde    = desde_param
      hasta    = hasta_param
      usuario  = current_usuario.to_s

      return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request) if to_list.empty?
      _v, invalids = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      return render(json: { ok: false, error: "Email(s) inválido(s): #{invalids.join(', ')}" }, status: :bad_request) if invalids.any?

      # Las filas se calculan ANTES de encolar: dentro del bloque en background
      # no hay request, y `params` ya no existiría para rearmar los filtros.
      rows = run_sin_tarifas

      BackgroundMailerHelper.run("AuditoriaSinTarifas") do
        xlsx = build_sin_tarifas_xlsx(rows, desde, hasta)
        filename = "Picap_Clientes_Sin_Tarifas_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Clientes Sin Tarifas · #{desde} → #{hasta}" : asunto,
          html: html_email_v321("🏷️ Clientes Sin Tarifas", "linear-gradient(90deg,#f59e0b,#92400e)", "#f59e0b", "#FFFBEB",
                                desde, hasta, mensaje, usuario,
                                "Clientes que no tienen tarifas creadas o las tienen sin utilidad cargada. " \
                                "El adjunto trae la estadística y el detalle para trabajarlo con los comerciales."),
          attachment_bytes: xlsx[:data], attachment_filename: filename,
        )
      end

      render json: { ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Informe en proceso. El email llegará en unos minutos." }, status: :accepted
    rescue => e
      Rails.logger.error("[AuditoriaController#enviar_email_sin_tarifas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/auditoria/exportar?desde=&hasta=&moneda=&company_id=&tarifa_id=&last_desde=&last_hasta=
    # Puerto del Python api.py:4751-4841 (auditoria_exportar). 2 hojas: Comisiones + Créditos.
    def exportar
      rows = run_auditoria
      filtrar_por_id!(rows, "company")
      desde = desde_param
      hasta = hasta_param

      xlsx = ExcelExportService.build("Auditoria_Pibox") do |x|
        # ── Hoja 1: Comisiones ──
        x.add_sheet("Comisiones") do |s|
          s.banner("Auditoría Pibox — Comisiones",
                   "#{desde} → #{hasta}  ·  Total filas: #{rows.size}", 13)
          s.headers([
            "Estado", "Company ID", "Tarifa ID", "Línea de negocio", "KAM",
            "Tipo servicio", "Ciudad", "Moneda", "Comisión (%)",
            "Utilidad corp. (%)", "Crédito", "Alertas", "Último servicio",
          ])

          wb = s.ws.workbook
          style_alerta = wb.styles.add_style(
            b: true, sz: 10, fg_color: "991B1B", bg_color: "FEE2E2",
            alignment: { horizontal: :center, vertical: :center, wrap_text: true },
            border: { style: :thin, color: "EEEEEE" }
          )
          style_ok = wb.styles.add_style(
            b: true, sz: 10, fg_color: "166534", bg_color: "DCFCE7",
            alignment: { horizontal: :center, vertical: :center },
            border: { style: :thin, color: "EEEEEE" }
          )
          style_validacion = wb.styles.add_style(
            b: true, sz: 10, fg_color: "5B21B6", bg_color: "EDE9FE",
            alignment: { horizontal: :center, vertical: :center, wrap_text: true },
            border: { style: :thin, color: "EEEEEE" }
          )

          rows.each do |r|
            alertas_txt = r[:alertas_comision].join(", ")
            s.data_row(
              [
                r[:estado], r[:id_company], r[:tarifa_id], r[:linea_de_negocio],
                r[:name_manager], r[:type_service], r[:ciudad], r[:moneda],
                r[:comission], r[:utilidad_corporativa], r[:credit],
                alertas_txt, r[:last_service],
              ],
              cell_styles: { 12 => (r[:ok_comision] ? style_ok : solo_validacion?(r[:alertas_comision]) ? style_validacion : style_alerta) },
              right_align: [9, 10, 11],
            )
          end
          s.finalize(freeze_row: 4)
        end

        # ── Hoja 2: Créditos ──
        x.add_sheet("Créditos", tab_color: "7C3AED") do |s|
          s.banner("Auditoría Pibox — Créditos",
                   "#{desde} → #{hasta}  ·  Total filas: #{rows.size}", 13)
          s.headers([
            "Estado", "Company ID", "Tarifa ID", "Línea de negocio", "KAM",
            "Tipo servicio", "Ciudad", "Moneda", "Crédito",
            "Utilidad corp. (%)", "Comisión (%)", "Alertas crédito", "Último servicio",
          ])

          wb = s.ws.workbook
          style_alerta = wb.styles.add_style(
            b: true, sz: 10, fg_color: "991B1B", bg_color: "FEE2E2",
            alignment: { horizontal: :center, vertical: :center, wrap_text: true },
            border: { style: :thin, color: "EEEEEE" }
          )
          style_ok = wb.styles.add_style(
            b: true, sz: 10, fg_color: "166534", bg_color: "DCFCE7",
            alignment: { horizontal: :center, vertical: :center },
            border: { style: :thin, color: "EEEEEE" }
          )
          style_validacion = wb.styles.add_style(
            b: true, sz: 10, fg_color: "5B21B6", bg_color: "EDE9FE",
            alignment: { horizontal: :center, vertical: :center, wrap_text: true },
            border: { style: :thin, color: "EEEEEE" }
          )

          rows.each do |r|
            alertas_txt = r[:alertas_credito].join(", ")
            s.data_row(
              [
                r[:estado], r[:id_company], r[:tarifa_id], r[:linea_de_negocio],
                r[:name_manager], r[:type_service], r[:ciudad], r[:moneda],
                r[:credit], r[:utilidad_corporativa], r[:comission],
                alertas_txt, r[:last_service],
              ],
              cell_styles: { 12 => (r[:ok_credito] ? style_ok : solo_validacion?(r[:alertas_credito]) ? style_validacion : style_alerta) },
              right_align: [9, 10, 11],
            )
          end
          s.finalize(freeze_row: 4)
        end
      end

      send_xlsx(xlsx)
    rescue => e
      Rails.logger.error("[AuditoriaController#exportar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    private


    def run_auditoria
      filtros = QueriesService.auditoria_filtros(
        company_id: params[:company_id].to_s.strip,
        tarifa_id:  params[:tarifa_id].to_s.strip,
        moneda:     params[:moneda].to_s,
        anti_test:  true,
        last_desde: params[:last_desde].to_s,
        last_hasta: params[:last_hasta].to_s,
      )
      sql = QueriesService.format(
        QueriesService::Q_AUDITORIA_BASE,
        desde: desde_param, hasta: hasta_param, **filtros
      )
      raw_rows = ch.query(sql)

      # Cargar (tarifa_id, ambito) ya marcadas como resueltas
      resolved = load_resoluciones
      key      = ->(t, a) { [t.to_s, a] }

      # Red de seguridad: una línea sin tarifa no es auditable (no hay nada que
      # ajustar ni que marcar como resuelto). La query ya las excluye; esto
      # evita que vuelvan a colarse si el JOIN cambia de forma.
      raw_rows = raw_rows.reject { |r| r["tarifa_id"].to_s.strip.empty? }

      raw_rows.map do |r|
        row = {}
        # Numéricos
        %w[base_fare minimum_fare distance_fare hour_fare extra_stop_fare package_fare
           hour_base_fare hour_standby_fare comission utilidad_corporativa credit
           valor_declarado].each do |k|
          row[k.to_sym] = (r[k] || 0).to_f.round(4)
        end
        # Strings
        %w[estado id_company linea_de_negocio commercial_manager name_manager
           tarifa_id type_service ciudad moneda].each do |k|
          row[k.to_sym] = r[k].to_s
        end
        row[:last_service] = r["last_service"].to_s[0, 16]
        row[:name_manager] = "Sin comercial" if row[:name_manager].strip.empty?

        row[:alertas_comision] = clasificar_comision(row)
        row[:alertas_credito]  = clasificar_credito(row)
        row[:ok_comision]      = row[:alertas_comision] == ["Correcto"]
        row[:ok_credito]       = row[:alertas_credito]  == ["Correcto"]
        # Marcas de ajuste manual del comercial
        row[:resuelto_comision] = resolved[key.(row[:tarifa_id], "comision")] || nil
        row[:resuelto_credito]  = resolved[key.(row[:tarifa_id], "credito")]  || nil
        row
      end
    end

    # ── Comerciales (v3.3.150) ───────────────────────────────────────────

    def run_comerciales
      filtros = QueriesService.auditoria_comerciales_filtros(
        kam:      params[:kam].to_s,
        pais:     params[:pais].to_s,
        cliente:  params[:cliente].to_s,
        busqueda: params[:busqueda].to_s,
        anti_test: true,
      )
      sql = QueriesService.format(
        QueriesService::Q_AUDITORIA_COMERCIALES,
        desde: desde_param, hasta: hasta_param, **filtros
      )
      ch.query(sql).map do |r|
        row = {}
        %w[id_company cliente razon_social nit kam_id kam pais moneda forma_pago estado].each do |k|
          row[k.to_sym] = r[k].to_s
        end
        %w[credito valor_declarado utilidad_media].each { |k| row[k.to_sym] = (r[k] || 0).to_f.round(2) }
        %w[n_tarifas n_tarifas_ok svc_total svc_finalizados svc_cancelados svc_expirados].each do |k|
          row[k.to_sym] = r[k].to_i
        end
        row[:creado_en]    = r["creado_en"].to_s[0, 16]
        row[:last_service] = r["last_service"].to_s[0, 16]
        row[:moneda]       = "—" if row[:moneda].strip.empty?
        row
      end
    end

    # Estadística del reparto de cartera. La pregunta que contesta es "cómo está
    # repartida" y "cuántos no tienen dueño", que es lo que pidió Comercial.
    def resumen_comerciales(rows)
      total = rows.size
      sin_kam = rows.count { |r| r[:kam] == "Sin comercial" }

      por_kam = rows.group_by { |r| r[:kam] }.map do |kam, cs|
        {
          kam:        kam,
          kam_id:     cs.first[:kam_id].to_s,
          clientes:   cs.size,
          # El porcentaje es sobre el total de la cartera consultada, que es lo
          # que se está mirando en pantalla — no sobre el padrón entero.
          pct:        total > 0 ? (cs.size.to_f / total * 100).round(1) : 0,
          con_tarifa:    cs.count { |r| r[:n_tarifas_ok] > 0 },
          sin_tarifa:    cs.count { |r| r[:n_tarifas].zero? },
          con_credito:   cs.count { |r| r[:forma_pago] == "Crédito" },
          # "Operando" = pidió al menos un servicio en la ventana. Un comercial
          # con 300 clientes de los que operan 4 no tiene la misma cartera que
          # otro con 30 que operan 28, y el conteo pelado no lo distingue.
          operando:      cs.count { |r| r[:svc_total] > 0 },
          svc_finalizados: cs.sum { |r| r[:svc_finalizados] },
          credito_total:   cs.sum { |r| r[:credito] }.round,
        }
      end.sort_by { |k| -k[:clientes] }

      {
        total_clientes: total,
        total_kams:     por_kam.count { |k| k[:kam] != "Sin comercial" },
        sin_kam:        sin_kam,
        pct_sin_kam:    total > 0 ? (sin_kam.to_f / total * 100).round(1) : 0,
        operando:       rows.count { |r| r[:svc_total] > 0 },
        con_credito:    rows.count { |r| r[:forma_pago] == "Crédito" },
        por_kam:        por_kam,
        por_pais:       rows.group_by { |r| r[:pais] }
                            .map { |p, cs| { label: p, clientes: cs.size,
                                             pct: total > 0 ? (cs.size.to_f / total * 100).round(1) : 0 } }
                            .sort_by { |p| -p[:clientes] },
      }
    end

    # Una tarifa, con las seis casillas que muestra la app + las de hora.
    #
    # ⚠️ No se devuelve "activa" ni la vigencia: `fare_configs.is_enabled` viene
    # VACÍA en la réplica y no hay columna de vencimiento. Ver
    # Q_AUDITORIA_CLIENTE_TARIFAS.
    def fila_tarifa(t)
      {
        tarifa_id:     t["tarifa_id"].to_s,
        tipo_servicio: t["tipo_servicio"].to_s,
        ciudad:        t["ciudad"].to_s,
        moneda:        t["moneda"].to_s,
        utilidad:      t["utilidad"].nil? ? nil : t["utilidad"].to_f.round(2),
        base:          t["base"].to_f.round,
        por_km:        t["por_km"].to_f.round,
        por_minuto:    t["por_minuto"].to_f.round,
        minimo:        t["minimo"].to_f.round,
        por_paquete:   t["por_paquete"].to_f.round,
        por_parada:    t["por_parada"].to_f.round,
        por_hora:      t["por_hora"].to_f.round,
        hora_base:     t["hora_base"].to_f.round,
        hora_espera:   t["hora_espera"].to_f.round,
        creada_en:     t["creada_en"].to_s[0, 10],
        actualizada_en: t["actualizada_en"].to_s[0, 10],
        # Qué variables cobra de verdad esta tarifa. Es lo que pidió Comercial
        # ("qué tipo de tarifa tiene: por distancia, horas, qué variables"), y
        # se deduce de cuáles de los seis campos son distintos de cero en vez de
        # obligar a leerlos uno por uno.
        cobra: [
          (t["base"].to_f       > 0 ? "Base"      : nil),
          (t["por_km"].to_f     > 0 ? "Distancia" : nil),
          (t["por_minuto"].to_f > 0 ? "Minutos"   : nil),
          (t["por_hora"].to_f   > 0 || t["hora_base"].to_f > 0 ? "Horas" : nil),
          (t["por_paquete"].to_f > 0 ? "Paquete"  : nil),
          (t["por_parada"].to_f  > 0 ? "Paradas"  : nil),
        ].compact,
      }
    end

    def fila_entorno(e)
      { id: e["id"].to_s, nombre: e["nombre"].to_s, detalle: e["detalle"].to_s,
        ciudad: e["ciudad"].to_s, pais: e["pais"].to_s, extra: e["extra"].to_s }
    end

    def validar_rol_tarifas
      return if ROLES_TARIFAS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_TARIFAS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    # ── Auditoría de Tarifas (v3.3.152) ──────────────────────────────────
    #
    # LA TABLA DE REFERENCIA. Es el acuerdo comercial vigente, no un dato de
    # la base: vive acá, en Ruby, para que actualizar una revisión de precios
    # sea cambiar un número y no reescribir SQL. Fuente: tarifario que pasó
    # Comercial el 2026-08-31.
    #
    # ── Los dos escalones de ciudad ──────────────────────────────────────
    # El tarifario tiene exactamente dos filas por modalidad: "Bogotá -
    # Nacional" y la lista de nueve ciudades. "Nacional" es literal: es la
    # tarifa que aplica en el resto del país, así que TODA ciudad colombiana
    # que no esté en TARIFAS_CIUDADES_CON_TARIFA_PROPIA —y toda tarifa de
    # geocerca de país, que llega sin ciudad— cae en el escalón
    # `bogota_nacional`. Soacha, Chía, Funza y Mosquera (846 tarifas entre las
    # cuatro) entran por ahí, no por el de Medellín.
    #
    # ── Distancia ────────────────────────────────────────────────────────
    # Se audita el "Cobro base", que es la base de 3 km en Moto y la de 10 km
    # en Carry. NHR no tiene fila de distancia en el tarifario: sus tarifas de
    # distancia quedan como `sin_referencia`, no como "ok" (decir "está bien"
    # de algo que no se comparó contra nada sería mentir en la estadística).
    #
    # ── Horas ────────────────────────────────────────────────────────────
    # Se audita la TARIFA POR HORA (columna "TARIFA HORA (km Base)" del
    # tarifario), que la query ya deja en esa unidad dividiendo el bloque
    # entre las horas negociadas cuando hace falta — ver Q_AUDITORIA_TARIFAS.
    # Moto va con el mismo valor en todo el país: el tarifario dice "Colombia"
    # en esa fila, no una ciudad.
    #
    # ⚠️ Los radios de 15 km ($18.900) y 20 km ($21.400) de la fila de Moto NO
    # se auditan: son variantes del mismo cobro por hora y `fare_configs` tiene
    # UNA sola casilla de hora, así que no hay forma de saber cuál de los tres
    # radios se negoció. Se audita contra el más bajo (el de km base), que es
    # el que Comercial pidió como mínimo.
    #
    # ── Paquetería ───────────────────────────────────────────────────────
    # ⚠️ Los mínimos que dio Comercial son POR TAMAÑO DE PAQUETE ($6.050
    # Pequeño, $5.850 Muy pequeño) y son IGUALES en las dos listas de
    # ciudades — o sea que acá la ciudad no cambia el umbral. Y el tamaño del
    # paquete NO existe en `fare_configs`: la tabla tiene
    # `package_quantity_threshold` ("se activa la tarifa por paquetes desde"),
    # que es otra cosa. Verificado el 2026-08-31 sobre las 49 columnas.
    #
    # Por eso el piso duro es el de Muy pequeño ($5.850 → umbral $5.550): es el
    # único que se puede afirmar sin inventar el tamaño. La banda intermedia
    # —entre $5.550 y $5.750— queda en una clase propia, `revisar_paquete`:
    # esas tarifas están mal SI el paquete es Pequeño y bien si es Muy pequeño,
    # y quien las revise necesita saber que la duda es esa y no otra.
    TARIFAS_TOLERANCIA = 300.0

    TARIFAS_REFERENCIA = {
      "distancia" => {
        "bogota_nacional" => { "moto" =>  6_650.0, "carry" => 70_000.0 },
        "ciudades"        => { "moto" =>  7_300.0, "carry" => 76_000.0 },
      },
      "horas" => {
        "bogota_nacional" => { "moto" => 16_400.0, "carry" => 33_150.0, "nhr" => 42_000.0 },
        "ciudades"        => { "moto" => 16_400.0, "carry" => 38_000.0, "nhr" => 46_900.0 },
      },
      "paquete" => {
        "bogota_nacional" => { "moto" =>  5_850.0, "carry" =>  5_850.0, "nhr" =>  5_850.0 },
        "ciudades"        => { "moto" =>  5_850.0, "carry" =>  5_850.0, "nhr" =>  5_850.0 },
      },
    }.freeze

    # El mínimo del paquete Pequeño. Ver el ⚠️ de paquetería.
    TARIFAS_PAQUETE_PEQUENO = 6_050.0

    # Las nueve ciudades con tarifa propia, normalizadas (sin tildes ni
    # diéresis, en minúscula) porque la réplica escribe "Itagüi" y el tarifario
    # "Itaguí".
    TARIFAS_CIUDADES_CON_TARIFA_PROPIA = %w[
      medellin envigado itagui bello sabaneta
      barranquilla bucaramanga cali cartagena
    ].freeze

    # Tipo de servicio → tipo de vehículo del tarifario. Lista blanca a
    # propósito: lo que no está mapeado sale `sin_referencia` en vez de
    # compararse contra la fila de Moto "porque se le parece". MEDIDO el
    # 2026-08-31, las tres que cubren el 88% de las tarifas son Mensajería
    # (5.454), Carga Carry (953) y Carga NHR (254).
    #
    # ⚠️ Quedan FUERA a propósito: "Mensajería en bicicleta" (una bici no
    # cobra como una moto), "Carga Moto-Vagón" (es carga, no mensajería), y
    # todo lo de carro/grúa/taxi/subasta, que el tarifario no cubre.
    TARIFAS_TIPO_VH = {
      "mensajeria"      => "moto",
      "picap moto"      => "moto",
      "moto economica"  => "moto",
      "moto favor"      => "moto",
      "moto queen"      => "moto",
      "moto vip"        => "moto",
      "mototaxi"        => "moto",
      "rapidin"         => "moto",
      "carga carry"     => "carry",
      "carga nhr"       => "nhr",
      "nhr refrigerada" => "nhr",
    }.freeze

    # En Trump el mismo tipo de servicio aparece con la modalidad de entrega
    # pegada al nombre ("Mensajería next_day", "Carga Carry same_day"). Es el
    # mismo vehículo: el sufijo se recorta antes de buscar en el mapa.
    TARIFAS_SUFIJOS_MODALIDAD = /\s+(next_day|same_day|express)\z/.freeze

    TARIFAS_MODALIDAD_LABEL = {
      # ⚠️ "cobro mínimo", no "cobro base": son dos casillas distintas del
      # formulario de Trump y la que hace de piso es la primera. Ver el ⚠️ de
      # Q_AUDITORIA_TARIFAS.
      "distancia" => "Distancia · cobro mínimo",
      "horas"     => "Horas · tarifa por hora",
      "paquete"   => "Paquetería · cobro por paquete",
    }.freeze

    # Por qué se eligió esa referencia. Es la "observación" que pidió Comercial
    # para saber POR QUÉ está baja la tarifa.
    TARIFAS_MOTIVO_LABEL = {
      "ciudad_vh" => "ciudad + tipo VH",
      "vh"        => "tipo VH",
      "ciudad"    => "ciudad",
    }.freeze

    # Las clases que cuentan como hallazgo. `ok` y `sin_referencia` viajan al
    # frontend pero nunca son alerta.
    TARIFAS_CLASES_ALERTA = %w[tarifa_baja revisar_paquete].freeze
    TARIFAS_CLASES        = %w[tarifa_baja revisar_paquete ok sin_referencia].freeze
    TARIFAS_LIMITE_ALERTAS = 3_000

    # El ámbito con el que se guarda "ya la ajusté" en auditoria_resoluciones.
    # ⚠️ La clave NO es el tarifa_id solo sino "<tarifa_id>|<modalidad>": una
    # misma tarifa puede estar bien en distancia y mal en horas, y marcar una
    # no puede tapar la otra. La columna `tarifa_id` de la tabla guarda esa
    # clave compuesta; el `ambito` la separa del universo de comisiones y
    # créditos, igual que con AMBITO_SIN_TARIFA.
    AMBITO_TARIFA = "tarifa_baja".freeze

    # Quita tildes/diéresis y baja a minúscula. La réplica y el tarifario no
    # escriben igual los nombres propios ("Itagüi" vs "Itaguí", "Medellin" vs
    # "Medellín"), así que comparar en crudo perdería ciudades enteras.
    def self.norm_tarifas(txt)
      txt.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "").downcase.strip
    end

    def tipo_vh_de(tipo_servicio)
      clave = self.class.norm_tarifas(tipo_servicio).sub(TARIFAS_SUFIJOS_MODALIDAD, "")
      TARIFAS_TIPO_VH[clave]
    end

    # Una ciudad de la lista de nueve usa su propio escalón; TODO lo demás
    # —incluida la tarifa sin ciudad, que es la de geocerca de país— usa el de
    # "Bogotá - Nacional". Ver el comentario de TARIFAS_REFERENCIA.
    def tier_de_ciudad(ciudad)
      TARIFAS_CIUDADES_CON_TARIFA_PROPIA.include?(self.class.norm_tarifas(ciudad)) ? "ciudades" : "bogota_nacional"
    end

    # Decide contra qué se compara la fila y la clasifica. Muta y devuelve la
    # fila. Las tres observaciones que pidió Comercial salen de acá:
    #
    #   ciudad_vh → la referencia salió de una fila de ciudad Y de un tipo de
    #               vehículo del tarifario. Es la comparación exacta.
    #   vh        → el tipo de vehículo está en el tarifario pero la ciudad no
    #               tiene fila propia: se comparó contra "Bogotá - Nacional".
    #   ciudad    → la ciudad SÍ tiene fila propia pero el tipo de vehículo no
    #               está en el tarifario (un Carro Mensajería en Medellín, por
    #               ejemplo). Se compara contra el PISO de esa ciudad, que es
    #               la fila de Moto. Es la comparación más floja de las tres y
    #               por eso se etiqueta distinto: quien revise tiene que saber
    #               que la referencia fue la ciudad, no su vehículo.
    def clasificar_tarifa!(row)
      ref  = TARIFAS_REFERENCIA[row[:modalidad]]
      vh   = row[:tipo_vh]
      tier = row[:tier]

      esperado, motivo =
        if ref.nil? || row[:moneda] != "COP"
          # Otra moneda: el tarifario está en pesos colombianos y compararlo
          # contra un peso mexicano diría "tarifa baja" por el tipo de cambio.
          [nil, nil]
        elsif vh && ref[tier] && ref[tier][vh]
          [ref[tier][vh], tier == "ciudades" ? "ciudad_vh" : "vh"]
        elsif vh.nil? && tier == "ciudades"
          [ref["ciudades"].values.min, "ciudad"]
        else
          [nil, nil]
        end

      if esperado.nil?
        row[:clase]    = "sin_referencia"
        row[:esperado] = nil
        row[:umbral]   = nil
        row[:motivo]   = nil
        row[:brecha]   = nil
        row[:alerta]   = "Sin referencia en el tarifario"
        return row
      end

      umbral = (esperado - TARIFAS_TOLERANCIA).round(2)
      row[:esperado] = esperado
      row[:umbral]   = umbral
      row[:motivo]   = motivo
      row[:brecha]   = (row[:valor] - umbral).round(2)

      if row[:valor] < umbral
        row[:clase]  = "tarifa_baja"
        row[:alerta] = "Tarifa baja por #{TARIFAS_MOTIVO_LABEL[motivo]}"
      elsif row[:modalidad] == "paquete" && row[:valor] < (TARIFAS_PAQUETE_PEQUENO - TARIFAS_TOLERANCIA)
        # Entre el piso de "Muy pequeño" y el de "Pequeño". Ver el ⚠️ de
        # paquetería en TARIFAS_REFERENCIA.
        row[:clase]  = "revisar_paquete"
        row[:alerta] = "Revisar tamaño de paquete"
      else
        row[:clase]  = "ok"
        row[:alerta] = "Todo ok"
      end
      row
    end

    # Las mismas filas clasificadas que ve el submódulo, pero sin request: las
    # pide Tarifas::ReporteChat (el reporte diario a Google Chat) para que la
    # pantalla, el Excel y el chat digan exactamente lo mismo.
    def self.tarifas_auditadas(desde:, hasta:, **filtros)
      new.send(:tarifas_clasificadas, desde, hasta,
               QueriesService.auditoria_tarifas_filtros(**filtros))
    end

    def run_tarifas
      filtros = QueriesService.auditoria_tarifas_filtros(
        company_id:    params[:company_id].to_s.strip,
        busqueda:      params[:busqueda].to_s.strip,
        last_desde:    params[:last_desde].to_s.strip,
        last_hasta:    params[:last_hasta].to_s.strip,
        # Sin el parámetro, COP. Con `moneda=` vacío explícito, todas — y las
        # que no son COP salen `sin_referencia`.
        moneda:        params.key?(:moneda) ? params[:moneda].to_s.strip : "COP",
        ciudad:        params[:ciudad].to_s.strip,
        tipo_servicio: params[:tipo_servicio].to_s.strip,
        anti_test:     true,
      )
      tarifas_clasificadas(desde_param, hasta_param, filtros)
    end

    def tarifas_clasificadas(desde, hasta, filtros)
      sql = QueriesService.format(
        QueriesService::Q_AUDITORIA_TARIFAS,
        desde: desde, hasta: hasta, **filtros
      )
      raw = ch.query(sql)

      resueltas = load_resoluciones

      raw.map do |r|
        row = {}
        %w[tarifa_id id_company cliente commercial_manager name_manager
           tipo_servicio ciudad geo_tipo moneda modalidad].each { |k| row[k.to_sym] = r[k].to_s }
        row[:n_servicios]  = r["n_servicios"].to_i
        row[:last_service] = r["last_service"].to_s[0, 16]
        %w[valor v_distancia v_base v_minimo v_km v_parada v_hora v_hora_cargada
           v_hora_bloque horas_bloque v_paquete].each { |k| row[k.to_sym] = (r[k] || 0).to_f.round(2) }
        # De cuál de las dos casillas salió el valor auditado de distancia. La
        # pantalla y el Excel lo muestran: un "42.200" sin decir que vino del
        # Cobro mínimo y no del Cobro base no se puede contrastar contra Trump.
        row[:origen_distancia] = row[:v_minimo] > 0 ? "Cobro mínimo" : "Cobro base"
        row[:utilidad]       = r["utilidad"].nil? ? nil : r["utilidad"].to_f
        row[:creada_en]      = r["creada_en"].to_s[0, 16]
        row[:actualizada_en] = r["actualizada_en"].to_s[0, 16]
        row[:name_manager]   = "Sin comercial" if row[:name_manager].strip.empty?
        row[:cliente]        = "(sin nombre)"  if row[:cliente].strip.empty?
        row[:tipo_servicio]  = "Sin tipo"      if row[:tipo_servicio].strip.empty?
        # La tarifa de geocerca de país llega sin ciudad. Se etiqueta
        # "Nacional" para la pantalla, pero `ciudad` se deja crudo porque es lo
        # que decide el escalón.
        row[:ciudad_label]   = row[:ciudad].strip.empty? ? "Nacional" : row[:ciudad]
        row[:tipo_vh]        = tipo_vh_de(row[:tipo_servicio])
        row[:tipo_vh_label]  = row[:tipo_vh] ? row[:tipo_vh].upcase : "—"
        row[:tier]           = tier_de_ciudad(row[:ciudad])
        row[:modalidad_label] = TARIFAS_MODALIDAD_LABEL[row[:modalidad]] || row[:modalidad]
        # La marca del comercial va por TARIFA + MODALIDAD — ver AMBITO_TARIFA.
        row[:clave_resolucion] = "#{row[:tarifa_id]}|#{row[:modalidad]}"
        row[:resuelto]         = resueltas[[row[:clave_resolucion], AMBITO_TARIFA]] || nil
        clasificar_tarifa!(row)
        row
      end
    end

    # Estadística del submódulo. Mantiene la forma de resumen_alertas
    # (total / correctos / con_error / distribucion / por_kam) para poder
    # reutilizar los componentes del frontend, y agrega lo propio de este
    # corte: reparto por modalidad, por ciudad y por tipo de servicio.
    def resumen_tarifas(rows)
      auditables = rows.reject { |r| r[:clase] == "sin_referencia" }
      bajas      = rows.count { |r| r[:clase] == "tarifa_baja" }
      revisar    = rows.count { |r| r[:clase] == "revisar_paquete" }
      ok         = rows.count { |r| r[:clase] == "ok" }
      sin_ref    = rows.count { |r| r[:clase] == "sin_referencia" }
      resueltos  = rows.count { |r| r[:resuelto] }
      con_error  = bajas + revisar

      # El % se calcula sobre las AUDITABLES, no sobre el total. Meter las
      # `sin_referencia` en el denominador diluiría el indicador con filas que
      # nunca se compararon contra nada.
      pct = auditables.size > 0 ? (con_error.to_f / auditables.size * 100).round(1) : 0

      agrupar = lambda do |campo|
        h = Hash.new { |hash, k| hash[k] = { total: 0, tarifa_baja: 0, revisar_paquete: 0, ok: 0, sin_referencia: 0 } }
        rows.each do |r|
          k = r[campo].to_s
          k = "—" if k.empty?
          h[k][:total] += 1
          h[k][r[:clase].to_sym] += 1 if h[k].key?(r[:clase].to_sym)
        end
        h.sort_by { |_, v| -(v[:tarifa_baja] + v[:revisar_paquete]) }
         .map { |k, v| v.merge(label: k, con_error: v[:tarifa_baja] + v[:revisar_paquete]) }
      end

      # Cuánta plata separa a la tarifa configurada de su umbral, sumada. Es lo
      # que vuelve comparables dos comerciales con la misma cantidad de
      # hallazgos: 40 tarifas $50 por debajo no es lo mismo que 40 tarifas
      # $20.000 por debajo.
      brecha_total = rows.select { |r| r[:clase] == "tarifa_baja" }
                         .sum { |r| (r[:umbral] || 0) - r[:valor] }.round(2)

      # Una tarifa mal cobrada que además está facturando es plata corriendo
      # ahora; una de un cliente que no pidió nada en la ventana puede esperar.
      # Mismo criterio que "Con hallazgo Y operando" en Clientes Sin Tarifas.
      con_servicios = rows.count { |r| TARIFAS_CLASES_ALERTA.include?(r[:clase]) && r[:n_servicios].to_i > 0 }
      servicios_afectados = rows.select { |r| TARIFAS_CLASES_ALERTA.include?(r[:clase]) }
                                .group_by { |r| r[:id_company] }
                                .sum { |_, v| v.first[:n_servicios].to_i }

      {
        total:          rows.size,
        auditables:     auditables.size,
        correctos:      ok,
        con_error:      con_error,
        tarifa_baja:    bajas,
        revisar_paquete: revisar,
        sin_referencia: sin_ref,
        resueltos:      resueltos,
        pct_error:      pct,
        brecha_total:   brecha_total,
        con_servicios:  con_servicios,
        servicios_afectados: servicios_afectados,
        distribucion: [
          { alerta: "Tarifa baja",             count: bajas },
          { alerta: "Revisar tamaño de paquete", count: revisar },
        ].reject { |d| d[:count].zero? },
        por_modalidad: TARIFAS_MODALIDAD_LABEL.keys.map do |m|
          filas = rows.select { |r| r[:modalidad] == m }
          {
            modalidad: m,
            label:     TARIFAS_MODALIDAD_LABEL[m],
            total:     filas.size,
            con_error: filas.count { |r| TARIFAS_CLASES_ALERTA.include?(r[:clase]) },
            ok:        filas.count { |r| r[:clase] == "ok" },
            sin_referencia: filas.count { |r| r[:clase] == "sin_referencia" },
          }
        end,
        por_motivo: TARIFAS_MOTIVO_LABEL.map do |k, label|
          { motivo: k, label: label,
            count: rows.count { |r| r[:motivo] == k && TARIFAS_CLASES_ALERTA.include?(r[:clase]) } }
        end.reject { |d| d[:count].zero? },
        # Sin recorte: el selector de comerciales del frontend se arma con esta
        # lista y un KAM que no aparezca no se puede consultar. Mismo criterio
        # que resumen_alertas y resumen_sin_tarifas.
        por_kam:            agrupar.(:name_manager),
        por_ciudad:         agrupar.(:ciudad_label),
        por_tipo_servicio:  agrupar.(:tipo_servicio),
      }
    end

    # Libro del informe de Tarifas: Resumen + Referencia + Detalle.
    # Lo comparten la descarga directa y el envío por email, para que el
    # archivo que se baja y el que llega adjunto sean el mismo.
    def build_tarifas_xlsx(rows, desde = nil, hasta = nil)
      resumen = resumen_tarifas(rows)
      ventana = (desde && hasta) ? "servicios #{desde} → #{hasta}" : "configuración vigente"
      detalle = rows.select { |r| TARIFAS_CLASES_ALERTA.include?(r[:clase]) }
      moneda_fmt = ->(v) { v.nil? ? "" : v }

      ExcelExportService.build("Picap_Auditoria_Tarifas") do |x|
        x.add_sheet("Resumen", tab_color: "0EA5E9") do |s|
          s.banner("Auditoría Pibox — Tarifas",
                   "#{resumen[:auditables]} líneas auditadas  ·  #{resumen[:con_error]} con hallazgo  ·  #{ventana}", 4)
          s.kpi_section("Estado de las tarifas", [
            ["Líneas analizadas (tarifa × modalidad)", resumen[:total]],
            ["Líneas auditables",                      resumen[:auditables]],
            ["Tarifa baja",                            resumen[:tarifa_baja]],
            ["Revisar tamaño de paquete",              resumen[:revisar_paquete]],
            ["Todo ok",                                resumen[:correctos]],
            ["Sin referencia en el tarifario",         resumen[:sin_referencia]],
            ["% con hallazgo (sobre auditables)",      "#{resumen[:pct_error]}%"],
            ["Brecha acumulada (COP)",                 resumen[:brecha_total]],
            ["Con hallazgo Y operando",                resumen[:con_servicios]],
            ["Servicios de los clientes afectados",     resumen[:servicios_afectados]],
            ["Marcadas como ajustadas",                resumen[:resueltos]],
            ["Generado",                               Time.now.strftime("%Y-%m-%d %H:%M")],
          ], ncols: 2)

          s.headers(["Modalidad", "Líneas", "Con hallazgo", "Todo ok", "Sin referencia"])
          resumen[:por_modalidad].each do |m|
            s.data_row([m[:label], m[:total], m[:con_error], m[:ok], m[:sin_referencia]],
                       right_align: [2, 3, 4, 5])
          end

          s.headers(["Comercial (KAM)", "Líneas", "Tarifa baja", "Revisar paquete", "Con hallazgo"])
          resumen[:por_kam].each do |k|
            s.data_row([k[:label], k[:total], k[:tarifa_baja], k[:revisar_paquete], k[:con_error]],
                       right_align: [2, 3, 4, 5])
          end
          s.finalize(freeze_row: 4)
        end

        # La hoja de referencia va en el archivo a propósito: sin ella, quien
        # recibe el Excel ve un "esperado 7.300" y no tiene cómo saber de dónde
        # salió ni qué revisión de precios se usó.
        x.add_sheet("Tarifario de referencia", tab_color: "0C4A6E") do |s|
          s.banner("Contra qué se compara",
                   "Tolerancia aplicada: #{TARIFAS_TOLERANCIA.to_i} COP por debajo del valor de la tabla", 5)
          s.headers(["Modalidad", "Escalón de ciudad", "Tipo de vehículo", "Mínimo (COP)", "Umbral (COP)"])
          TARIFAS_REFERENCIA.each do |modalidad, tiers|
            tiers.each do |tier, vhs|
              vhs.each do |vh, valor|
                s.data_row([TARIFAS_MODALIDAD_LABEL[modalidad],
                            tier == "ciudades" ? "Medellín / Envigado / Itagüí / Bello / Sabaneta / Barranquilla / Bucaramanga / Cali / Cartagena" : "Bogotá - Nacional",
                            vh.upcase, valor, (valor - TARIFAS_TOLERANCIA)],
                           right_align: [4, 5])
              end
            end
          end
          s.headers(["Nota"])
          s.data_row(["Paquetería: el mínimo de la tabla es el del paquete MUY PEQUEÑO ($5.850). El de PEQUEÑO es $6.050, pero el tamaño del paquete no existe en fare_configs, así que las tarifas entre $5.550 y $5.750 salen como 'Revisar tamaño de paquete'."])
          s.data_row(["Distancia: se audita el COBRO MÍNIMO, no el cobro base. Son dos casillas distintas del formulario de Trump y la que hace de piso es el mínimo (el base es el componente fijo al que después se le suman los kilómetros). Cuando el mínimo viene en 0 no está configurado y se usa la base, que es el único piso que queda."])
          s.data_row(["Horas: se audita la tarifa POR HORA. Cuando sólo está cargado el bloque, se divide entre las horas negociadas (4 por defecto, 8 en NHR)."])
          s.finalize(freeze_row: 4)
        end

        x.add_sheet("Detalle", tab_color: "0369A1") do |s|
          s.banner("Líneas con hallazgo", "#{detalle.size} líneas (tarifa × modalidad)  ·  #{ventana}", 22)
          s.headers([
            "Hallazgo", "Observación", "Modalidad", "Tarifa ID", "Company ID",
            "Cliente", "Comercial (KAM)", "Ciudad", "Tipo de servicio", "Tipo VH",
            "Configurado", "Sale de", "Cobro mínimo", "Cobro base",
            "Mínimo esperado", "Umbral", "Diferencia vs umbral",
            "Moneda", "Último servicio", "# Servicios", "Actualizada",
            "Acción del comercial",
          ])
          detalle.each do |r|
            s.data_row(
              [
                r[:clase] == "tarifa_baja" ? "Tarifa baja" : "Revisar tamaño de paquete",
                r[:alerta], r[:modalidad_label], r[:tarifa_id], r[:id_company],
                r[:cliente], r[:name_manager], r[:ciudad_label], r[:tipo_servicio],
                r[:tipo_vh_label],
                r[:valor],
                # Sólo la distancia tiene dos casillas de las cuales salir; en
                # horas y paquetería el campo es uno solo y la columna sobra.
                r[:modalidad] == "distancia" ? r[:origen_distancia] : "",
                r[:modalidad] == "distancia" ? r[:v_minimo] : "",
                r[:modalidad] == "distancia" ? r[:v_base]   : "",
                moneda_fmt.(r[:esperado]), moneda_fmt.(r[:umbral]),
                moneda_fmt.(r[:brecha]), r[:moneda],
                r[:last_service], r[:n_servicios], r[:actualizada_en],
                # Se va en blanco a propósito cuando nadie la marcó, para que
                # el archivo sirva de checklist.
                r[:resuelto] ? "Ajustada · #{r[:resuelto][:por]} · #{r[:resuelto][:en]}" : "",
              ],
              right_align: [11, 13, 14, 15, 16, 17, 20],
              # Los dos IDs van como TEXTO: si no, caxlsx autodetecta el hex de
              # 24 como número y lo escribe en notación científica.
              text_cols: [4, 5],
            )
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # ── Clientes Sin Tarifas (v3.3.149) ──────────────────────────────────
    #
    # Etiquetas de la clase que devuelve la query. Se traducen acá y no en el
    # SQL para que el texto que ve Comercial viva junto al resto de los textos
    # de alerta del módulo.
    CLASE_LABEL = {
      "sin_tarifa" => "Sin tarifa creada",
      "null"       => "Tarifa sin utilidad cargada (NULL)",
      "ok"         => "Correcto",
    }.freeze

    # El ámbito con el que se guarda "ya le creé la tarifa" en
    # auditoria_resoluciones.
    #
    # ⚠️ La tabla tiene la clave en una columna llamada `tarifa_id`, pero un
    # cliente sin tarifas no tiene una — por definición. Acá se guarda el
    # COMPANY ID en esa columna. El nombre queda impropio y se deja así a
    # propósito: renombrar la columna obligaría a migrar los ~300 registros
    # vivos de comisiones y créditos por una etiqueta. El `ambito` es lo que
    # separa los universos y nunca se cruzan, porque un company_id y un
    # fare_config _id no colisionan.
    AMBITO_SIN_TARIFA = "sin_tarifa".freeze

    def run_sin_tarifas
      filtros = QueriesService.auditoria_sin_tarifas_filtros(
        company_id:   params[:company_id].to_s.strip,
        busqueda:     params[:busqueda].to_s.strip,
        moneda:       params[:moneda].to_s,
        pais:         params[:pais].to_s,
        clases:       params[:clases].to_s.split(",").map(&:strip),
        anti_test:    true,
        creado_desde: params[:creado_desde].to_s,
        creado_hasta: params[:creado_hasta].to_s,
        last_desde:   params[:last_desde].to_s,
        last_hasta:   params[:last_hasta].to_s,
      )
      sql = QueriesService.format(
        QueriesService::Q_AUDITORIA_SIN_TARIFAS,
        desde: desde_param, hasta: hasta_param, **filtros
      )
      raw = ch.query(sql)

      resueltas = load_resoluciones

      raw.map do |r|
        row = {}
        %w[estado id_company linea_de_negocio commercial_manager name_manager
           pais moneda clase].each { |k| row[k.to_sym] = r[k].to_s }
        %w[comission credit valor_declarado].each { |k| row[k.to_sym] = (r[k] || 0).to_f.round(4) }
        %w[n_servicios n_tarifas n_tarifas_ok n_tarifas_null].each { |k| row[k.to_sym] = r[k].to_i }

        row[:creado_en]    = r["creado_en"].to_s[0, 16]
        row[:last_service] = r["last_service"].to_s[0, 16]
        row[:name_manager] = "Sin comercial" if row[:name_manager].strip.empty?
        row[:pais]         = "Sin país"      if row[:pais].strip.empty?
        row[:moneda]       = "—"             if row[:moneda].strip.empty?
        row[:alerta]       = CLASE_LABEL[row[:clase]] || row[:clase]
        # La marca del comercial va por COMPANY ID — ver AMBITO_SIN_TARIFA.
        row[:resuelto]     = resueltas[[row[:id_company], AMBITO_SIN_TARIFA]] || nil
        row
      end
    end

    # Estadística del submódulo. Mantiene la forma de resumen_alertas (total,
    # correctos, con_error, distribucion, por_kam) para que el frontend pueda
    # reutilizar los mismos componentes, y agrega lo propio de este corte:
    # reparto por país/moneda y por antigüedad del cliente.
    def resumen_sin_tarifas(rows)
      total     = rows.size
      sin_t     = rows.count { |r| r[:clase] == "sin_tarifa" }
      nulos     = rows.count { |r| r[:clase] == "null" }
      ok        = rows.count { |r| r[:clase] == "ok" }
      resueltos = rows.count { |r| r[:resuelto] }
      con_error = sin_t + nulos

      # "Activo" acá NO es el estado de la company sino si facturó en la
      # ventana: un cliente sin tarifas que además nunca pidió un servicio es
      # una cuenta muerta, y un cliente sin tarifas que SÍ está operando es una
      # urgencia. Separarlos es lo que hace accionable el listado — de otro modo
      # los ~4.700 sin tarifa se leen todos igual.
      con_serv = rows.count { |r| r[:clase] != "ok" && r[:n_servicios] > 0 }

      agrupar = lambda do |campo|
        h = Hash.new { |hash, k| hash[k] = { total: 0, sin_tarifa: 0, null: 0, ok: 0 } }
        rows.each do |r|
          k = r[campo].to_s
          k = "—" if k.empty?
          h[k][:total] += 1
          h[k][r[:clase].to_sym] += 1 if h[k].key?(r[:clase].to_sym)
        end
        h.sort_by { |_, v| -(v[:sin_tarifa] + v[:null]) }
         .map { |k, v| v.merge(label: k, con_error: v[:sin_tarifa] + v[:null]) }
      end

      {
        total:         total,
        correctos:     ok,
        con_error:     con_error,
        sin_tarifa:    sin_t,
        nulos:         nulos,
        resueltos:     resueltos,
        con_servicios: con_serv,
        pct_error:     total > 0 ? (con_error.to_f / total * 100).round(1) : 0,
        distribucion: [
          { alerta: CLASE_LABEL["sin_tarifa"], count: sin_t },
          { alerta: CLASE_LABEL["null"],       count: nulos },
        ].reject { |d| d[:count].zero? },
        # Sin recorte: el selector de comerciales del frontend se arma con esta
        # lista y un KAM que no aparezca no se puede consultar. Mismo criterio
        # que resumen_alertas.
        por_kam:    agrupar.(:name_manager),
        por_pais:   agrupar.(:pais),
        por_moneda: agrupar.(:moneda),
        # Reparto por año de creación del cliente: es lo que muestra que el
        # grueso de los "sin tarifa" son cuentas viejas que nunca arrancaron.
        por_anio:   rows.reject { |r| r[:clase] == "ok" }
                        .group_by { |r| r[:creado_en].to_s[0, 4] }
                        .reject { |k, _| k.to_s.empty? }
                        .sort_by { |k, _| k }
                        .map { |k, v| { label: k, con_error: v.size,
                                        con_servicios: v.count { |r| r[:n_servicios] > 0 } } },
      }
    end

    # Devuelve { [tarifa_id, ambito] => {motivo, por, en} } de las resoluciones activas
    # (más recientes por tarifa_id+ambito según actualizado_en). Viven en Mongo
    # (AuditoriaResolucion), no en ClickHouse.
    def load_resoluciones
      AuditoriaResolucion.vigentes
    rescue => e
      Rails.logger.warn("[AuditoriaController#load_resoluciones] #{e.message}")
      {}
    end

    # ── Reglas vigentes desde el modelo de "utilidad por tarifa" ──────────
    # El desarrollo del mes pasado desacopló el crédito de la utilidad: al
    # cliente SIEMPRE se le cobra una utilidad por tarifa (la diferencia entre
    # el cobro al cliente y el pago al piloto), tenga cupo de crédito o no.
    # Por eso desaparecen las reglas cruzadas crédito↔utilidad, y en su lugar:
    #   1. la utilidad por tarifa no puede quedar por debajo del mínimo (3%);
    #   2. la comisión global de `companies` es residuo del modelo anterior y
    #      no debería seguir activa en ninguna línea.
    # El cupo de crédito en sí ya NO es un hallazgo: se deja como esté.
    UTILIDAD_MINIMA_PCT = 3.0

    # Anotación (no error) para líneas de compañías que no facturan este año:
    # la utilidad baja ahí la revisa Comercial antes de tocar la tarifa.
    ALERTA_VALIDACION_COMERCIAL = "En validación por el equipo comercial"

    # Corte de actividad: 1 de enero del año en curso.
    def corte_actividad
      @corte_actividad ||= Date.new(Date.today.year, 1, 1)
    end

    # true si la compañía no registra servicios desde el corte. `last_service`
    # es el máximo created_at DENTRO de la ventana consultada, así que vacío
    # también significa "sin servicios" (la ventana por defecto son 539 días,
    # de sobra para cubrir el corte).
    def sin_servicios_del_anio?(r)
      ls = r[:last_service].to_s.strip
      return true if ls.empty?
      fecha = begin
        Date.parse(ls[0, 10])
      rescue ArgumentError, TypeError
        nil
      end
      fecha.nil? || fecha < corte_actividad
    end

    # Alertas por utilidad por tarifa, compartidas por comisiones y créditos.
    # En compañías sin servicios del año la alerta se reemplaza por la
    # anotación de validación comercial, para no cargarle el error al KAM.
    def alertas_utilidad(r)
      utilidad = r[:utilidad_corporativa].to_f
      return [] if utilidad >= UTILIDAD_MINIMA_PCT
      return [ALERTA_VALIDACION_COMERCIAL] if sin_servicios_del_anio?(r)
      return ["Sin utilidad por tarifa"] if utilidad == 0
      ["Utilidad por tarifa menor al 3%"]
    end

    # Reglas de comisiones
    def clasificar_comision(r)
      comision = r[:comission].to_f
      alertas  = []
      alertas << "Comisión global activa" if comision > 0
      alertas.concat(alertas_utilidad(r))
      alertas.empty? ? ["Correcto"] : alertas
    end

    # Reglas de créditos
    def clasificar_credito(r)
      credit  = r[:credit].to_f
      alertas = []
      alertas << "Validación de crédito" if credit == 9999
      alertas.concat(alertas_utilidad(r))
      alertas.empty? ? ["Correcto"] : alertas
    end

    # Una línea "en validación comercial" y nada más no es un error: se cuenta
    # aparte para que no infle el % de error ni el marcador del KAM.
    def solo_validacion?(alertas)
      alertas == [ALERTA_VALIDACION_COMERCIAL]
    end

    # Resumen estadístico (replica _resumen_alertas del Python)
    def resumen_alertas(rows, campo)
      total    = rows.size
      correct  = rows.count { |r| r[campo] == ["Correcto"] }
      en_val   = rows.count { |r| solo_validacion?(r[campo]) }
      con_err  = total - correct - en_val

      dist = Hash.new(0)
      rows.each { |r| r[campo].each { |a| dist[a] += 1 unless a == "Correcto" } }

      kam_map = Hash.new { |h, k| h[k] = { total: 0, error: 0, correctos: 0, en_validacion: 0 } }
      rows.each do |r|
        kam = r[:name_manager].to_s.empty? ? "Sin comercial" : r[:name_manager]
        kam_map[kam][:total] += 1
        if r[campo] == ["Correcto"]
          kam_map[kam][:correctos] += 1
        elsif solo_validacion?(r[campo])
          kam_map[kam][:en_validacion] += 1
        else
          kam_map[kam][:error] += 1
        end
      end
      # Sin recorte: el filtro de comerciales del frontend se arma con esta
      # lista, y un KAM que no aparezca no se puede consultar. Los paneles que
      # la pintan como gráfico ya se quedan con los primeros.
      por_kam = kam_map.sort_by { |_, v| -v[:error] }.map { |k, v| v.merge(kam: k) }

      ciudad_map       = Hash.new(0)
      ciudad_error_map = Hash.new(0)
      rows.each do |r|
        c = r[:ciudad].to_s.empty? ? "Sin ciudad" : r[:ciudad]
        ciudad_map[c] += 1
        ciudad_error_map[c] += 1 unless r[campo] == ["Correcto"] || solo_validacion?(r[campo])
      end
      por_ciudad = ciudad_map.sort_by { |_, n| -n }.first(20).map do |c, n|
        { ciudad: c, total: n, error: ciudad_error_map[c], correctos: n - ciudad_error_map[c] }
      end

      {
        total:         total,
        correctos:     correct,
        con_error:     con_err,
        en_validacion: en_val,
        pct_error:    total > 0 ? (con_err.to_f / total * 100).round(1) : 0,
        distribucion: dist.sort_by { |_, v| -v }.map { |k, v| { alerta: k, count: v } },
        por_kam:      por_kam,
        por_ciudad:   por_ciudad,
      }
    end

    def filtrar_por_id!(rows, default_tipo)
      q_id   = params[:q].to_s.strip
      return if q_id.length < 4
      q_low  = q_id.downcase
      q_tipo = params[:tipo].to_s.strip
      q_tipo = default_tipo unless %w[booking company tarifa].include?(q_tipo)
      campo = { "booking" => :id_company, "company" => :id_company, "tarifa" => :tarifa_id }[q_tipo]
      rows.select! { |r| r[campo].to_s.downcase.include?(q_low) }
    end

    public

    # POST /api/auditoria/enviar_email — v3.3.21
    def enviar_email
      to_list  = BackgroundMailerHelper.parse_email_list(params[:email] || params[:to])
      cc_list  = BackgroundMailerHelper.parse_email_list(params[:cc])
      bcc_list = BackgroundMailerHelper.parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      desde    = desde_param
      hasta    = hasta_param
      usuario  = current_usuario.to_s

      return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request) if to_list.empty?
      _v, invalids = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      return render(json: { ok: false, error: "Email(s) inválido(s): #{invalids.join(', ')}" }, status: :bad_request) if invalids.any?

      BackgroundMailerHelper.run("AuditoriaComercial") do
        xlsx = build_auditoria_snapshot_xlsx(desde, hasta)
        filename = "Picap_Auditoria_Comercial_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Reporte Auditorías Comerciales · #{desde} → #{hasta}" : asunto,
          html: html_email_v321("📋 Auditorías Comerciales", "linear-gradient(90deg,#16a34a,#14532d)", "#16a34a", "#F0FDF4",
                                desde, hasta, mensaje, usuario,
                                "Te compartimos el resumen de auditorías comerciales del período. El detalle interactivo (comisiones + créditos) está en el portal."),
          attachment_bytes: xlsx[:data], attachment_filename: filename,
        )
      end

      render json: { ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Reporte en proceso. El email llegará en unos minutos." }, status: :accepted
    rescue => e
      Rails.logger.error("[AuditoriaController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    # Libro del informe de Clientes Sin Tarifas: Resumen + Detalle.
    # Lo comparten la descarga directa y el envío por email, para que el archivo
    # que se baja y el que llega adjunto sean el mismo.
    def build_sin_tarifas_xlsx(rows, desde, hasta)
      resumen = resumen_sin_tarifas(rows)
      detalle = rows.reject { |r| r[:clase] == "ok" }

      ExcelExportService.build("Picap_Clientes_Sin_Tarifas") do |x|
        x.add_sheet("Resumen", tab_color: "F59E0B") do |s|
          s.banner("Auditoría Pibox — Clientes Sin Tarifas",
                   "Servicios #{desde} → #{hasta}  ·  #{resumen[:total]} clientes analizados", 4)
          s.kpi_section("Estado de las tarifas", [
            ["Clientes analizados",            resumen[:total]],
            ["Sin tarifa creada",              resumen[:sin_tarifa]],
            ["Tarifa sin utilidad (NULL)",     resumen[:nulos]],
            ["Con tarifa correcta",            resumen[:correctos]],
            ["% con hallazgo",                 "#{resumen[:pct_error]}%"],
            ["Con hallazgo Y con servicios",   resumen[:con_servicios]],
            ["Marcados como resueltos",        resumen[:resueltos]],
            ["Generado",                       Time.now.strftime("%Y-%m-%d %H:%M")],
          ], ncols: 2)

          # "Con hallazgo Y con servicios" es la cifra que importa: un cliente
          # sin tarifas que además nunca pidió un servicio es una cuenta muerta;
          # uno que SÍ está operando sin tarifa es lo urgente.
          s.headers(["Comercial (KAM)", "Total", "Sin tarifa", "NULL", "Con hallazgo"])
          resumen[:por_kam].each do |k|
            s.data_row([k[:label], k[:total], k[:sin_tarifa], k[:null], k[:con_error]],
                       right_align: [2, 3, 4, 5])
          end
          s.finalize(freeze_row: 4)
        end

        x.add_sheet("Detalle", tab_color: "B45309") do |s|
          s.banner("Clientes con hallazgo",
                   "#{detalle.size} clientes  ·  servicios #{desde} → #{hasta}", 13)
          s.headers([
            "Hallazgo", "Estado", "Company ID", "Cliente", "Comercial (KAM)",
            "País", "Moneda", "Creado", "Último servicio", "# Servicios",
            "Tarifas", "Tarifas en NULL", "Crédito", "Acción del comercial",
          ])
          detalle.each do |r|
            s.data_row(
              [
                r[:alerta], r[:estado], r[:id_company], r[:linea_de_negocio],
                r[:name_manager], r[:pais], r[:moneda], r[:creado_en],
                r[:last_service], r[:n_servicios], r[:n_tarifas], r[:n_tarifas_null],
                r[:credit],
                # La columna de acción: si el comercial ya marcó el cliente,
                # queda escrito quién y cuándo; si no, se va en blanco a
                # propósito, para que el archivo sirva de checklist.
                r[:resuelto] ? "Tarifa creada · #{r[:resuelto][:por]} · #{r[:resuelto][:en]}" : "",
              ],
              right_align: [10, 11, 12, 13],
              text_cols: [3],
            )
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    def build_auditoria_snapshot_xlsx(desde, hasta)
      ExcelExportService.build("Picap_Auditoria_Comercial") do |x|
        x.add_sheet("Resumen") do |s|
          s.banner("Auditorías Pibox Comerciales", "Período: #{desde} → #{hasta}", 2)
          s.kpi_section("Datos del período", [
            ["Período", "#{desde} → #{hasta}"],
            ["Generado", Time.now.strftime("%Y-%m-%d %H:%M")],
            ["Nota", "Detalle interactivo en monitoring.picap.io → Auditorías"],
          ], ncols: 2)
          s.finalize
        end
      end
    end

    # v3.3.21: template HTML genérico para módulos sin maquetación propia.
    def html_email_v321(titulo, gradient, color_main, bg_color, desde, hasta, mensaje_usuario, usuario, descripcion)
      msj_html = MensajeEmailService.bloque(mensaje_usuario)
      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#{bg_color};color:#1F2937">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#{bg_color};padding:20px 0"><tr><td align="center">
            <table cellpadding="0" cellspacing="0" border="0" width="620" style="background:#fff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
              <tr><td style="background:#{gradient};padding:24px 28px;color:#fff">
                <div style="font-size:20px;font-weight:700">#{titulo}</div>
                <div style="font-size:12px;opacity:0.92;margin-top:4px">Período: #{desde} → #{hasta}</div>
              </td></tr>
              <tr><td style="padding:28px">
                <p style="margin:0 0 16px;font-size:14px">Hola,</p>
                <p style="margin:0 0 16px;font-size:14px;line-height:1.5">#{descripcion}</p>
                #{msj_html}
                <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 Excel adjunto. Detalle interactivo en <a href="https://monitoring.picap.io" style="color:#{color_main}">monitoring.picap.io</a>.</p>
              </td></tr>
              <tr><td style="background:#F9FAFB;padding:12px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                <strong style="color:#{color_main}">Picap Monitoreo</strong> · #{Time.now.strftime('%d/%m/%Y %H:%M')} · Por: #{ERB::Util.h(usuario)}
              </td></tr>
            </table>
          </td></tr></table>
        </body></html>
      HTML
    end
  end
end
