# v1.0: PICAP CAMPAÑAS ACTIVAS — todas las campañas de picapmongoprod.campaigns,
# clasificadas Activa/Vencida en el frontend según una fecha de referencia.
# Endpoint: GET /api/campanas_activas/cargar
# Devuelve TODAS las campañas (dedup por _id) con fechas crudas. El dataset es
# chico (~8k filas) → respuesta síncrona; filtros/KPIs/gráficas son client-side.
# Roles permitidos: admin, monitoreo, financiero, sac, marketing.
module Api
  class CampanasActivasController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol

    # v3.3.122: - operaciones (pedido de Héctor: ese rol no debe ver campañas)
    ROLES_PERMITIDOS = %w[admin monitoreo financiero sac marketing it_tech].freeze

    # GET /api/campanas_activas/cargar
    def cargar
      t0 = Time.now
      rows = ch.query(QueriesService::Q_CAMPANAS_ACTIVAS, timeout: 300)
      Rails.logger.info("[CampanasActivas] CH OK: #{rows.size} filas en #{(Time.now - t0).round(1)}s")
      render json: limpiar({ ok: true, rows: rows.size, data: rows })
    rescue => e
      Rails.logger.error("[CampanasActivas] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/campanas_activas/ganadores?desde=YYYY-MM-DD&hasta=YYYY-MM-DD
    # Pilotos ganadores por campaña (pagos de campaña en el rango): veces y valor.
    def ganadores
      # v3.3.170: fechas validadas (antes crudas a toDateTime('%{fecha_desde}'))
      desde = params[:desde].present? ? QueriesService.fecha!(params[:desde], campo: "desde") : (Date.today - 30).to_s
      hasta = params[:hasta].present? ? QueriesService.fecha!(params[:hasta], campo: "hasta") : Date.today.to_s
      desde, hasta = hasta, desde if desde > hasta  # swap defensivo si viene invertido

      sql = QueriesService.format(
        QueriesService::Q_CAMPANAS_GANADORES,
        fecha_desde: "#{desde} 00:00:00",
        fecha_hasta: "#{hasta} 23:59:59"
      )
      t0 = Time.now
      rows = ch.query(sql, timeout: 300)
      Rails.logger.info("[CampanasActivas ganadores] #{rows.size} filas en #{(Time.now - t0).round(1)}s (#{desde}→#{hasta})")
      render json: limpiar({ ok: true, rows: rows.size, desde: desde, hasta: hasta, data: rows })
    rescue => e
      Rails.logger.error("[CampanasActivas ganadores] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/campanas_activas/servicios_piloto?driver_id=&desde=&hasta=
    # v3.3.140: servicios que hizo UN piloto ganador en el rango — con qué
    # pasajero, con qué IMEI, si llegó al destino y si repitió pasajero en el
    # mismo día. Es el desglose que se abre al hacer clic en el piloto, tanto en
    # el Top 10 como en el detalle general.
    #
    # Reutiliza Q_CV_SERVICIOS_PILOTO (la misma del Campaign Validator) a
    # propósito: si el criterio de "llegó al destino" viviera dos veces, los dos
    # módulos terminarían diciendo cosas distintas del mismo servicio.
    def servicios_piloto
      driver_id = params[:driver_id].to_s.strip
      unless driver_id =~ /\A[a-fA-F0-9]{24}\z/
        return render(json: { ok: false, error: "driver_id inválido (hex de 24 caracteres)" },
                      status: :bad_request)
      end
      desde = params[:desde].present? ? QueriesService.fecha!(params[:desde], campo: "desde") : (Date.today - 30).to_s
      hasta = params[:hasta].present? ? QueriesService.fecha!(params[:hasta], campo: "hasta") : Date.today.to_s
      desde, hasta = hasta, desde if desde > hasta

      sql = QueriesService.format(
        QueriesService::Q_CV_SERVICIOS_PILOTO,
        fecha_desde:   "#{desde} 00:00:00",
        fecha_hasta:   "#{hasta} 23:59:59",
        filtro_driver: "AND b.driver_id = '#{driver_id}'",
        limite:        5000
      )

      t0   = Time.now
      rows = ch.query(sql, timeout: 120)
      Rails.logger.info("[CampanasActivas servicios_piloto] #{rows.size} filas en #{(Time.now - t0).round(1)}s (driver=#{driver_id})")

      # El repetido se resuelve acá y no en el front para que el Excel, la
      # pantalla y cualquier otro consumidor cuenten lo mismo.
      data = rows.map do |r|
        pax  = r["servicios_mismo_pasajero_dia"].to_i
        imei = r["servicios_mismo_imei_dia"].to_i
        sin_imei = r["imei"].to_s.strip.empty?
        r.merge(
          "repite_pasajero_dia" => pax > 1 || imei > 1,
          "repite_por"          => [("pasajero" if pax > 1), ("IMEI" if imei > 1)].compact.join(" y "),
          # Medido el 2026-08-14 sobre un día completo: de 597 servicios con
          # pasajero repetido, 580 no tenían IMEI. Sin marcarlo, la fila se lee
          # como "el dispositivo no coincide" cuando en realidad no hay dato —
          # y un pasajero que se repite SIN dispositivo registrado es
          # justamente lo que Monitoreo quiere mirar.
          "imei_ausente"        => sin_imei,
        )
      end

      render json: limpiar({
        ok:        true,
        driver_id: driver_id,
        desde:     desde,
        hasta:     hasta,
        rows:      data.size,
        repetidos: data.count { |r| r["repite_pasajero_dia"] },
        # repetidos cuyo pasajero NO tiene dispositivo registrado: el caso que
        # no se puede confirmar por IMEI y el que más suele interesar.
        repetidos_sin_imei: data.count { |r| r["repite_pasajero_dia"] && r["imei_ausente"] },
        data:      data,
      })
    rescue => e
      Rails.logger.error("[CampanasActivas servicios_piloto] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/campanas_activas/exportar_ganadores
    # v3.3.141: export completo del submódulo Pilotos Ganadores, en `csv` o
    # `xlsx`, con una hoja (o sección, en CSV) por cada tarjeta de la pantalla.
    #
    # Recibe en el body lo que el front YA tiene calculado y en pantalla (KPIs,
    # top 10, agregado por piloto y por campaña, con los filtros de país/moneda/
    # campaña aplicados) y le agrega los servicios de TODOS los pilotos
    # ganadores del rango, que la pantalla carga de a un piloto por vez.
    # El porqué del reparto está explicado en CampanasGanadoresExportService.
    def exportar_ganadores
      formato = params[:formato].to_s.strip.downcase
      formato = "xlsx" unless %w[csv xlsx].include?(formato)

      # Se lee el body crudo en vez de `params`: el payload trae miles de
      # pilotos con su detalle, y pasarlo por ActionController::Parameters
      # (permit! + to_h) lo recorre entero de nuevo para nada — acá no se usa
      # ningún valor como SQL salvo los driver_id, que el service valida contra
      # /\A[a-fA-F0-9]{24}\z/ antes de armar el IN.
      payload = JSON.parse(request.raw_post.presence || "{}")
      if Array(payload["pilotos"]).empty?
        return render(json: { ok: false, error: "No hay pilotos ganadores para exportar" },
                      status: :bad_request)
      end

      t0  = Time.now
      exp = CampanasGanadoresExportService.new(payload)
      exp.desde; exp.hasta # valida las fechas antes de construir nada (400 si no)
      archivo = formato == "csv" ? exp.csv : exp.xlsx
      Rails.logger.info(
        "[CampanasActivas exportar_ganadores] #{formato} · #{Array(payload['pilotos']).size} pilotos · " \
        "#{exp.servicios.size} servicios · #{archivo[:data].bytesize} bytes en #{(Time.now - t0).round(1)}s"
      )

      # send_xlsx audita la descarga (vive en ApplicationController justamente
      # para que ningún export nuevo se olvide de auditar). El CSV pasa por el
      # mismo camino: el nombre habla de xlsx, pero lo que hace es auditar +
      # send_data con el mimetype que trae el archivo.
      send_xlsx(archivo)
    rescue => e
      Rails.logger.error("[CampanasActivas exportar_ganadores] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/campanas_activas/novedades
    # Histórico COMPLETO de novedades de pago (pilotos que no debieron ganar la
    # campaña). Es chico, así que se filtra y se cruza en el front, igual que
    # el resto del submódulo. `disponible: false` = falta correr el DDL.
    def novedades
      rows = CampanasNovedades.historial
      render json: limpiar({ ok: true, disponible: !rows.nil?, rows: Array(rows).size, data: Array(rows) })
    rescue => e
      Rails.logger.error("[CampanasActivas novedades] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/campanas_activas/novedades  body: { registros: [ {...}, ... ] }
    # Carga la lista que llena Monitoreo. Todo o nada: si una fila no valida no
    # se inserta ninguna y se devuelve qué fila y por qué. No hay endpoint de
    # borrado ni de edición: es un histórico.
    def registrar_novedades
      payload   = JSON.parse(request.raw_post.presence || "{}")
      registros = Array(payload["registros"])
      if registros.empty?
        return render(json: { ok: false, error: "No hay registros para guardar" }, status: :bad_request)
      end
      if registros.size > CampanasNovedades::MAX_LOTE
        return render(json: { ok: false, error: "Máximo #{CampanasNovedades::MAX_LOTE} registros por envío" },
                      status: :bad_request)
      end

      filas, errores = CampanasNovedades.validar(registros)
      if errores.any?
        return render(json: { ok: false, error: "Hay #{errores.size} fila(s) con errores; no se guardó nada",
                              errores: errores }, status: :unprocessable_entity)
      end

      n = CampanasNovedades.registrar(filas, usuario: current_usuario)
      audit!(
        tipo: "button", modulo: controller_name,
        accion: "registró #{n} novedad(es) de pago de campañas",
        detalles: { registros: n, meses: filas.map { |f| f[:mes_revision] }.uniq,
                    valor_total: filas.sum { |f| f[:valor_pagado] }.round(2) },
      )
      Rails.logger.info("[CampanasActivas novedades] #{current_usuario} registró #{n} filas")
      render json: { ok: true, guardados: n }
    rescue JSON::ParserError
      render json: { ok: false, error: "JSON inválido" }, status: :bad_request
    rescue => e
      Rails.logger.error("[CampanasActivas registrar_novedades] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/campanas_activas/novedades_informe
    # Informe gerencial (.xlsx) de "pagado bien vs no debió pagarse". El front
    # manda lo que ya cruzó con los filtros en pantalla (KPIs, tendencia y las
    # novedades vigentes con su cruce); acá solo se arma el Excel. Ver
    # CampanasNovedadesInformeBuilder.
    def novedades_informe
      payload = JSON.parse(request.raw_post.presence || "{}")
      if Array(payload["novedades"]).empty?
        return render(json: { ok: false, error: "No hay novedades para el informe con los filtros elegidos" },
                      status: :bad_request)
      end
      archivo = CampanasNovedadesInformeBuilder.new(payload, usuario: current_usuario).xlsx
      Rails.logger.info("[CampanasActivas novedades_informe] #{Array(payload['novedades']).size} novedades · #{archivo[:data].bytesize} bytes")
      send_xlsx(archivo)
    rescue JSON::ParserError
      render json: { ok: false, error: "JSON inválido" }, status: :bad_request
    rescue => e
      Rails.logger.error("[CampanasActivas novedades_informe] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/campanas_activas/novedades_tendencia?desde=YYYY-MM&hasta=YYYY-MM
    # Total pagado en campañas por mes y moneda (pagado, reversado, neto), para
    # la tendencia "pagado bien vs no debió pagarse". Por defecto los últimos
    # 12 meses. Se cachea un rato: son meses cerrados salvo el actual.
    def novedades_tendencia
      hoy   = Date.today
      hasta = mes_param(params[:hasta]) || hoy.beginning_of_month
      desde = mes_param(params[:desde]) || (hasta << 11)
      desde, hasta = hasta, desde if desde > hasta
      desde = hasta << 35 if desde < (hasta << 35)   # tope: 36 meses

      sql = QueriesService.format(
        QueriesService::Q_CAMPANAS_PAGADO_MENSUAL,
        fecha_desde: "#{desde} 00:00:00",
        fecha_hasta: "#{hasta.end_of_month} 23:59:59"
      )
      t0   = Time.now
      rows = Rails.cache.fetch("campanas_pagado_mensual_v1|#{desde}|#{hasta}", expires_in: 15.minutes) do
        ch.query(sql, timeout: 300)
      end
      Rails.logger.info("[CampanasActivas tendencia] #{rows.size} filas en #{(Time.now - t0).round(1)}s (#{desde}→#{hasta})")
      render json: limpiar({ ok: true, desde: desde.strftime("%Y-%m"), hasta: hasta.strftime("%Y-%m"), data: rows })
    rescue => e
      Rails.logger.error("[CampanasActivas tendencia] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    def mes_param(v)
      s = v.to_s.strip
      return nil unless s =~ CampanasNovedades::MES_RE
      Date.new(s[0, 4].to_i, s[5, 2].to_i, 1)
    end

    def validar_rol
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: { ok: false, error: "Acceso restringido — roles: #{ROLES_PERMITIDOS.join(', ')}" }, status: :forbidden
    end

    def limpiar(obj) = ClickhouseClient.limpiar(obj)
  end
end
