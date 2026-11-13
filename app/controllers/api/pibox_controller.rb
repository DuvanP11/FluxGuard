# app/controllers/api/pibox_controller.rb
# Auditoría Pibox B2B — Alertas de fraude (api.py 6770-7351).
# Robot que detecta:
#   - Tiempo < 5 min (no recogió/no entregó)
#   - Mismo punto GPS sin retorno a origen ni reserva
#   - Montos excesivos por tipo de servicio (CO)
# Excluye clientes test/qa/demo/onboarding (con excepción Cruz Verde Integración).

module Api
  class PiboxController < ApplicationController
    before_action :authenticate_user!

    # Config (paridad PIBOX_CONFIG Python)
    TIEMPO_MINIMO       = 5      # minutos
    TOLERANCIA_GPS      = 0.001  # grados (≈ 100m)
    MONTOS_ALERTA = {
      "mensajeria"             => 400_000,
      "carga_carry"            => 800_000,
      "carga_moto"             => 600_000,
      "cruz_verde_mostrador"   => 80_000,
    }.freeze
    SERVICE_TYPE_IDS = {
      "mensajeria"  => "5c71b03a58b9ba10fa6393cf",
      "carga_carry" => "62e2ae08790a6a0004ab0a3b",
      "carga_moto"  => "62e2ae08790a6a0004ab0a3a",
    }.freeze
    SERVICE_TYPE_NAMES = {
      "5c71b03a58b9ba10fa6393cf" => "Mensajería",
      "62e2ae08790a6a0004ab0a3b" => "Carga Carry",
      "62e2ae08790a6a0004ab0a3a" => "Carga Moto-Vagón",
      "57b28033f0350b00035d0ade" => "Moto Mensajería",
      "62e2ae08790a6a0004ab0a3c" => "Carga NHR",
      "57b27f84f0350b00035d0ad9" => "Otro tipo",
    }.freeze
    # Compañías de Cruz Verde (Mostrador e Integración). La modalidad de cada
    # servicio se saca del NOMBRE del cliente (AlertasCreacion::Motor.modalidad_cv).
    CV_COMPANY_IDS = %w[624dd6cdac8991004cafc881 60bfe7d575970c0108014b12].freeze
    CLIENTES_EXCLUIDOS  = ["tada"].freeze
    KEYWORDS_EXCLUIR    = %w[test prueba qa onboarding demo].freeze
    EXCEPCION_CLIENTE   = "cruz verde integración"
    PILOTOS_REVISION = {
      "67bb692f4623a92a61b4e1c1" => "Guilio Rene Velandia Suarez",
      "597c0cbc53bd7c0004e5d58f" => "Yonattan Camilo Galeano Moreno",
      "64c3e4891262d800573e6b12" => "Jairo Reyes",
      "634cb1add50da600442ea6f7" => "Anderson Gutierrez Mendez",
      "5c2723e43eb16b0030a160fd" => "Miguel Angel Galvis Guerrero",
      "65f4d3619b0bac0062fa0277" => "Carlos Augusto Hernandez Higuita",
      "64b2b4999bef87004d5ea234" => "Anyelo David Mendoza",
      "67899fc21ed419d3cb491b76" => "Alfredo Goez Ibarra",
      "662087a3ee8f1f0046b398b2" => "Ender Armando Pinzon Gonzalez",
      "6610408315a5e60062358606" => "Heber Méndez Santos",
    }.freeze

    # GET /api/pibox/servicios?desde=&hasta=&pais=&cliente_id=&piloto_id=
    def servicios
      servicios = cargar_servicios
      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        total: servicios.size,
        servicios: servicios.first(2000),
      })
    rescue => e
      Rails.logger.error("[PiboxController#servicios] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/pibox/alertas?desde=&hasta=&pais=&cliente_id=&piloto_id=
    def alertas
      servicios = cargar_servicios
      umbral = umbral_inactividad
      alertas_out = []
      stats = {
        total_servicios:           0,
        total_alertas:             0,
        alertas_tiempo:            0,
        alertas_inactividad:       0,
        alertas_recorrido:         0,
        alertas_evidencia:         0,
        alertas_pago:              0,
        falsos_positivos:          0,
        umbral_inactividad:        umbral,
        tipos_alerta:              {},
        descartados_retorno_origen: 0,
        descartados_con_reserva:    0,
      }

      servicios.each do |servicio|
        next if debe_excluirse?(servicio)
        stats[:total_servicios] += 1

        analizar_servicio(servicio, umbral).each do |alerta|
          alertas_out << alerta
          if alerta[:es_falso_positivo]
            stats[:falsos_positivos] += 1
            next
          end
          tipo = alerta[:tipo_alerta]
          case tipo
          when "Tiempo"      then stats[:alertas_tiempo]      += 1
          when "Inactividad" then stats[:alertas_inactividad] += 1
          when "GPS"         then stats[:alertas_recorrido]   += 1
          when "Fotos"       then stats[:alertas_evidencia]   += 1
          when "Pagos"       then stats[:alertas_pago]        += 1
          end
          stats[:tipos_alerta][tipo] = (stats[:tipos_alerta][tipo] || 0) + 1
        end
      end
      # total_alertas = alertas reales (excluye falsos positivos)
      stats[:total_alertas] = alertas_out.count { |a| !a[:es_falso_positivo] }

      render json: limpiar({
        ok: true,
        fecha_desde: desde_param,
        fecha_hasta: hasta_param,
        alertas: alertas_out,
        estadisticas: stats,
      })
    rescue => e
      Rails.logger.error("[PiboxController#alertas] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/pibox/export?desde=&hasta=&pais=&cliente_id=&piloto_id=
    # Puerto del Python api.py:7356-7471 (pibox_export). 1 hoja con alertas detectadas.
    def export
      servicios = cargar_servicios
      umbral = umbral_inactividad
      alertas_out = []
      servicios.each do |servicio|
        next if debe_excluirse?(servicio)
        analizar_servicio(servicio, umbral).each { |alerta| alertas_out << alerta }
      end

      if alertas_out.empty?
        render json: { ok: false, error: "No hay alertas para exportar en este período" },
               status: :not_found
        return
      end

      xlsx = ExcelExportService.build("alertas_pibox") do |x|
        x.add_sheet("Alertas Pibox") do |s|
          s.banner("Alertas Pibox B2B — Auditoría de Fraude",
                   "#{desde_param} → #{hasta_param}  ·  Alertas: #{alertas_out.size}", 12)
          s.headers([
            "Booking ID", "Fecha", "País", "Ciudad", "Piloto", "Piloto ID",
            "Cliente", "Tipo servicio", "Tipo vehículo", "Tipo alerta",
            "Severidad", "¿Falso positivo?", "Observación",
          ])

          wb = s.ws.workbook
          style_alta = wb.styles.add_style(
            b: true, sz: 10, fg_color: "991B1B", bg_color: "FEE2E2",
            alignment: { horizontal: :center, vertical: :center },
            border: { style: :thin, color: "EEEEEE" }
          )
          style_media = wb.styles.add_style(
            b: true, sz: 10, fg_color: "92400E", bg_color: "FEF3C7",
            alignment: { horizontal: :center, vertical: :center },
            border: { style: :thin, color: "EEEEEE" }
          )
          style_ok = wb.styles.add_style(
            b: true, sz: 10, fg_color: "166534", bg_color: "DCFCE7",
            alignment: { horizontal: :center, vertical: :center },
            border: { style: :thin, color: "EEEEEE" }
          )

          alertas_out.each do |a|
            sev = a[:severidad].to_s
            fp  = a[:es_falso_positivo]
            sev_style = fp ? style_ok : (sev == "ALTA" ? style_alta : style_media)
            fp_text   = fp ? "Sí — #{a[:motivo_falso_positivo]}" : "No"
            s.data_row(
              [
                a[:booking_id], a[:fecha_servicio].to_s[0, 16],
                a[:pais], a[:ciudad], a[:piloto_nombre], a[:piloto_id],
                a[:cliente_nombre], a[:tipo_servicio_nombre], a[:tipo_vehiculo],
                a[:tipo_alerta], sev, fp_text, a[:observacion],
              ],
              cell_styles: { 10 => sev_style, 11 => sev_style },
            )
          end
          s.finalize(freeze_row: 4)
        end
      end

      send_xlsx(xlsx)
    rescue => e
      Rails.logger.error("[PiboxController#export] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # v3.3.114: Verificación de Servicios Pibox B2B
    # Devuelve 1 fila por servicio (no por alerta) con datos de wallet,
    # Llegó/No llegó (perímetro 450m), Tipo de alerta combinado.
    # GET /api/pibox/verificacion_b2b?desde=&hasta=&pais=&ciudad=&severidad=&tipo_obs=&q=
    def verificacion_b2b
      servicios = cargar_servicios

      # v3.3.118: el pago al piloto/cobro al comercio ya viene en cada servicio
      # (CTE pagos_wallet en Q_PIBOX_BASE) — sin batches en Ruby.
      booking_ids = servicios.map { |s| s["booking_id"].to_s }.reject(&:empty?).uniq
      umbral = umbral_inactividad

      # Coordenadas del cliente (drop-off) por booking — para calcular Llegó/No llegó
      coords = coords_destino_por_bookings(booking_ids)

      severidad_filter = params[:severidad].to_s.strip.upcase
      tipo_obs_filter  = params[:tipo_obs].to_s.strip.upcase
      q_search         = params[:q].to_s.strip.downcase
      ciudad_filter    = params[:ciudad].to_s.strip.downcase

      filas = []
      servicios.each do |s|
        next if debe_excluirse?(s)

        bid       = s["booking_id"].to_s
        ciudad    = s["ciudad"].to_s
        next if !ciudad_filter.empty? && !ciudad.downcase.include?(ciudad_filter)

        minutos = s["minutos_servicio"].to_i
        alertas_tipos = []
        alertas_tipos << "Tiempo" if minutos.positive? && minutos < TIEMPO_MINIMO
        # Inactividad (umbral configurable): demora en recoger o recogió sin finalizar
        recogido   = s["ev_recogido"].to_s
        finalizado = s["ev_finalizado"].to_s
        m_recoger  = s["minutos_a_recoger"].to_i
        m_sinfin   = s["minutos_sin_finalizar"].to_i
        inact = (!recogido.empty? && m_recoger >= umbral) ||
                (!recogido.empty? && finalizado.empty? && m_sinfin >= umbral)
        alertas_tipos << "Inactividad" if inact
        alertas_tipos << "GPS"    if s["flag_alerta_mismo_punto"].to_i == 1
        # Falso positivo: mismo punto pero con devolución (return_to_origin) o reserva
        mismo_punto = s["flag_mismo_punto"].to_i == 1
        falso_positivo = if mismo_punto && s["return_to_origin"].to_i == 1
                           "Sí (devolución)"
                         elsif mismo_punto && s["tiene_reserva"].to_i == 1
                           "Sí (reserva)"
                         else
                           "No"
                         end

        # Filtros de severidad / tipo de observación
        severidad = alertas_tipos.any? ? "ALTA" : "—"
        next if !severidad_filter.empty? && severidad != severidad_filter
        next if !tipo_obs_filter.empty?  && !alertas_tipos.any? { |t| t.upcase == tipo_obs_filter }

        # Llegó/No llegó (450m desde drop-off del cliente)
        co = coords[bid] || {}
        llego = if co[:dist_destino_m] && co[:dist_destino_m] > 0
                  co[:dist_destino_m] <= 450 ? "Llegó" : "No Llegó"
                else
                  "N/A"
                end

        type_id = s["requested_service_type_id"].to_s
        tipo_alerta = alertas_tipos.empty? ? "Sin alerta" : alertas_tipos.join("+")
        revisar = alertas_tipos.any? ? "Sí — revisar evidencias" : "No"

        fila = {
          fecha_servicio:         s["fecha_servicio"].to_s,
          id_booking:             bid,
          id_piloto:              s["driver_id"].to_s,
          name_piloto:            s["piloto_nombre"].to_s.presence || "N/A",
          id_comercio:            s["company_id"].to_s,
          name_comercio:          s["cliente_nombre"].to_s.presence || "N/A",
          tipo_servicio:          SERVICE_TYPE_NAMES[type_id] || "Desconocido",
          valor_pagado_piloto:    s["pagado_piloto"].to_f.round(0),
          valor_cobrado_comercio: s["cobrado_comercio"].to_f.round(0),
          duracion_minutos:       minutos,
          llego_al_punto:         llego,
          tipo_alerta:            tipo_alerta,
          falso_positivo:         falso_positivo,
          revisar_evidencias:     revisar,
          severidad:              severidad,
          pais:                   s["pais"].to_s,
          ciudad:                 ciudad,
          moneda:                 s["moneda"].to_s,
        }

        # Filtro de búsqueda libre (id_comercio, id_booking o id_piloto)
        if !q_search.empty?
          haystack = [bid, fila[:id_piloto], fila[:id_comercio], fila[:name_piloto].to_s.downcase, fila[:name_comercio].to_s.downcase].join(" ").downcase
          next unless haystack.include?(q_search)
        end

        filas << fila
      end

      render json: { ok: true, fecha_desde: desde_param, fecha_hasta: hasta_param, filas: filas, total: filas.size }
    rescue => e
      Rails.logger.error("[PiboxController#verificacion_b2b] #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
      render_error_publico(e)
    end

    private

    # v3.3.115: batch en chunks de 500 ids para no superar max_query_size de CH
    BATCH_SIZE = 500

    # Resumen wallet por booking_id. Devuelve { booking_id => { pagado_piloto:, cobrado_comercio: } }
    def resumen_wallet_por_bookings(ids)
      return {} if ids.empty?
      result = {}
      ids.each_slice(BATCH_SIZE) do |chunk|
        ids_sql = chunk.map { |i| "'#{QueriesService.lit(i)}'" }.join(",")
        sql = <<~SQL
          SELECT
            toString(booking_id) AS bid,
            sumIf(intDiv(toInt64OrZero(JSONExtractString(amount,'cents')),100), _type = 'WalletAccountTransactionBookingDriverPayment')  AS pagado_piloto,
            sumIf(intDiv(toInt64OrZero(JSONExtractString(amount,'cents')),100), _type = 'WalletAccountTransactionBookingCompanyCharge') AS cobrado_comercio
          FROM picapmongoprod.wallet_account_transactions
          WHERE toString(booking_id) IN (#{ids_sql})
          GROUP BY booking_id
        SQL
        ch.query(sql, timeout: 60).each do |r|
          result[r["bid"]] = { pagado_piloto: r["pagado_piloto"].to_f, cobrado_comercio: r["cobrado_comercio"].to_f }
        end
      end
      result
    end

    # v3.3.116: la tabla bookings no tiene 'destination_geojson' (solo origin_geojson y
    # end_geojson). Sin un campo de "destino solicitado por el cliente" no podemos
    # calcular Llegó/No llegó. Pendiente: confirmar nombre del campo (puede estar en
    # booking_stops u otra tabla relacionada). Hasta entonces, devolver hash vacío
    # para que la columna muestre "N/A".
    def coords_destino_por_bookings(_ids)
      {}
    end


    def cargar_servicios
      # v3.3.171: el país entraba como `pais[0,2].upcase` SIN escapar ni validar
      # (`'` + `\` en los dos primeros caracteres rompían el literal). Ahora sale
      # de iso_pais (lista cerrada PAIS_A_ISO): un valor fuera de la lista es 400.
      iso        = iso_pais
      cliente_id = params[:cliente_id].to_s.strip
      piloto_id  = params[:piloto_id].to_s.strip
      filtros = []
      filtros << "AND b.g_country = '#{iso}'"                                              unless iso.empty?
      filtros << "AND b.company_id = '#{QueriesService.lit(cliente_id)}'"                  unless cliente_id.empty?
      filtros << "AND b.driver_id = '#{QueriesService.lit(piloto_id)}'"                    unless piloto_id.empty?

      sql = QueriesService.format(
        QueriesService::Q_PIBOX_BASE,
        fecha_desde:         desde_param,
        fecha_hasta:         hasta_param,
        tolerancia_gps:      TOLERANCIA_GPS,
        filtros_adicionales: filtros.join(" "),
      )
      # Pibox usa FINAL en 6 tablas (bookings + passengers + companies +
      # driver_vehicle_enrollments + vehicles + vehicle_types) sobre 30 días
      # de bookings B2B — costoso. 600s para tener margen.
      rows = ch.query(sql, timeout: 600)
      # v3.3.118: SOLO lo que ya tuvo pago al piloto (>0). Lo no pagado no se
      # muestra en el módulo ni en la exportación de Excel.
      rows.select { |s| s["pagado_piloto"].to_f > 0 }
    end

    # v3.3.118: umbral configurable (minutos) para la alerta de inactividad. Default 20.
    def umbral_inactividad
      v = params[:umbral_inactividad].to_i
      v.positive? ? v : 20
    end

    # Lógica de exclusión por nombre de cliente (paridad _pibox_debe_excluirse)
    def debe_excluirse?(servicio)
      nombre = servicio["cliente_nombre"].to_s.downcase
      return false if nombre.include?(EXCEPCION_CLIENTE)
      return true  if CLIENTES_EXCLUIDOS.any? { |c| nombre.include?(c) }
      return true  if KEYWORDS_EXCLUIR.any?    { |k| nombre.include?(k) }
      false
    end

    # Analiza un servicio y genera las alertas (paridad _pibox_analizar_servicio)
    # v3.3.118: + umbral_inact (alerta de inactividad) y check de falso positivo (GPS).
    def analizar_servicio(servicio, umbral_inact = 20)
      out = []
      type_id   = servicio["requested_service_type_id"].to_s
      tipo_nbr  = SERVICE_TYPE_NAMES[type_id] || "Desconocido"
      driver_id = servicio["driver_id"].to_s
      revision  = PILOTOS_REVISION.key?(driver_id) ? "Sí" : "No"
      monto     = servicio["monto_pagado"].to_f
      moneda    = servicio["moneda"].to_s
      cliente   = servicio["cliente_nombre"].to_s.downcase

      base = {
        booking_id:            servicio["booking_id"].to_s,
        piloto_nombre:         (servicio["piloto_nombre"].to_s.empty? ? "N/A" : servicio["piloto_nombre"]),
        piloto_id:             driver_id,
        cliente_nombre:        (servicio["cliente_nombre"].to_s.empty? ? "N/A" : servicio["cliente_nombre"]),
        tipo_servicio:         type_id,
        tipo_servicio_nombre:  tipo_nbr,
        tipo_vehiculo:         (servicio["tipo_vehiculo"].to_s.empty? ? "N/A" : servicio["tipo_vehiculo"]),
        monto:                 monto,
        fecha_servicio:        servicio["fecha_servicio"].to_s,
        pais:                  servicio["pais"].to_s,
        ciudad:                servicio["ciudad"].to_s,
        posible_revision:      revision,
        es_falso_positivo:     false,
        valor_pagado_piloto:   servicio["pagado_piloto"].to_f.round(0),
      }

      # 1. Tiempo — servicio completado demasiado rápido (no recogió/no entregó)
      minutos = servicio["minutos_servicio"]
      if minutos && minutos.to_i.positive? && minutos.to_i < TIEMPO_MINIMO
        out << base.merge(
          tipo_alerta: "Tiempo",
          observacion: "Servicio completado en #{minutos.to_i} minutos (menos de #{TIEMPO_MINIMO} min)",
          severidad:   "ALTA",
        )
      end

      # 1b. Inactividad — el piloto tardó demasiado (umbral configurable). Indica el motivo:
      #     (a) creación→recogida ≥ umbral, o (b) recogió pero no registró finalización.
      recogido   = servicio["ev_recogido"].to_s
      finalizado = servicio["ev_finalizado"].to_s
      m_recoger  = servicio["minutos_a_recoger"]
      m_sinfin   = servicio["minutos_sin_finalizar"]
      razones_inact = []
      if !recogido.empty? && m_recoger && m_recoger.to_i >= umbral_inact
        razones_inact << "tardó #{m_recoger.to_i} min en recoger el paquete (creación→recogida)"
      end
      if !recogido.empty? && finalizado.empty? && m_sinfin && m_sinfin.to_i >= umbral_inact
        razones_inact << "recogió pero no registró finalización del servicio (#{m_sinfin.to_i} min sin cierre)"
      end
      if razones_inact.any?
        out << base.merge(
          tipo_alerta: "Inactividad",
          observacion: "Inactividad ≥ #{umbral_inact} min: #{razones_inact.join('; ')}",
          severidad:   "MEDIA",
        )
      end

      # 2. GPS — mismo punto de inicio/fin. Check de FALSO POSITIVO:
      #    si el servicio TENÍA devolución (return_to_origin) o reserva, el mismo punto
      #    es esperado → falso positivo (se muestra marcado). Si no, es alerta real.
      if servicio["flag_mismo_punto"].to_i == 1
        tiene_devolucion = servicio["return_to_origin"].to_i == 1
        con_reserva      = servicio["tiene_reserva"].to_i == 1
        if tiene_devolucion
          out << base.merge(
            tipo_alerta: "GPS", es_falso_positivo: true, motivo_falso_positivo: "Devolución marcada",
            observacion: "Falso positivo: mismo punto de inicio/fin, pero el servicio TENÍA devolución marcada (retorno a origen) — devolución legítima.",
            severidad: "OK", return_to_origin: true, tiene_reserva: con_reserva,
          )
        elsif con_reserva
          out << base.merge(
            tipo_alerta: "GPS", es_falso_positivo: true, motivo_falso_positivo: "Reserva asociada",
            observacion: "Falso positivo: mismo punto de inicio/fin, pero con reserva asociada.",
            severidad: "OK", return_to_origin: false, tiene_reserva: true,
          )
        else
          out << base.merge(
            tipo_alerta: "GPS", es_falso_positivo: false,
            observacion: "Mismo punto de inicio y finalización (sin devolución ni reserva asociada).",
            severidad: "ALTA", return_to_origin: false, tiene_reserva: false,
          )
        end
      end

      # 3. Pagos (solo COP)
      if moneda == "COP"
        # Mensajería > 400k
        if type_id == SERVICE_TYPE_IDS["mensajeria"] && monto > MONTOS_ALERTA["mensajeria"]
          out << base.merge(
            tipo_alerta: "Pagos",
            observacion: "Monto excesivo $#{fmt_money(monto)} COP para Mensajería (umbral $#{fmt_money(MONTOS_ALERTA["mensajeria"])})",
            severidad:   "MEDIA",
          )
        end
        # Carga Carry > 800k
        if type_id == SERVICE_TYPE_IDS["carga_carry"] && monto > MONTOS_ALERTA["carga_carry"]
          out << base.merge(
            tipo_alerta: "Pagos",
            observacion: "Monto excesivo $#{fmt_money(monto)} COP para Carga Carry (umbral $#{fmt_money(MONTOS_ALERTA["carga_carry"])})",
            severidad:   "MEDIA",
          )
        end
        # Carga Moto > 600k
        if type_id == SERVICE_TYPE_IDS["carga_moto"] && monto > MONTOS_ALERTA["carga_moto"]
          out << base.merge(
            tipo_alerta: "Pagos",
            observacion: "Monto excesivo $#{fmt_money(monto)} COP para Carga Moto (umbral $#{fmt_money(MONTOS_ALERTA["carga_moto"])})",
            severidad:   "MEDIA",
          )
        end
        # Cruz Verde Mostrador > 80k
        if cliente.include?("cruz verde mostrador") && monto > MONTOS_ALERTA["cruz_verde_mostrador"]
          out << base.merge(
            tipo_alerta: "Pagos",
            observacion: "Monto excesivo $#{fmt_money(monto)} COP para Cruz Verde Mostrador (umbral $#{fmt_money(MONTOS_ALERTA["cruz_verde_mostrador"])})",
            severidad:   "MEDIA",
          )
        end
      end

      out
    end

    def fmt_money(n)
      n.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
    end

    public

    # ══════════════════════════════════════════════════════════════════════
    # SUBMÓDULO "Alertas por Creación de Servicios" (motor de reglas modular)
    #   Regla 1: creación en madrugada (23:00–06:00) — todos los clientes.
    #   Regla 2: creación fuera del horario permitido por sede (Cruz Verde).
    # ══════════════════════════════════════════════════════════════════════

    # GET /api/pibox/creacion?desde=&hasta=&pais=&cliente=&sede=&solo_cv=&ciudad=&tipo_cv=
    def creacion
      res = analizar_creacion
      filas = res[:filas].sort_by { |f| f[:tiene_alerta] ? 0 : 1 } # alertas primero
      render json: limpiar({
        ok: true,
        fecha_desde: desde_param, fecha_hasta: hasta_param,
        total: filas.size,
        filas: filas.first(8000),
        truncado: filas.size > 8000,
        estadisticas: res[:estadisticas],
        ciudades: res[:ciudades],
      })
    rescue => e
      Rails.logger.error("[PiboxController#creacion] #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
      render_error_publico(e)
    end

    # GET /api/pibox/creacion_sedes_cv — todas las tiendas de Cruz Verde para
    # el autocompletado del filtro Tienda/Sede. Cambia poco: caché de 6 h.
    def creacion_sedes_cv
      sedes = Rails.cache.fetch("pibox/creacion_sedes_cv/v1", expires_in: 6.hours) do
        sql = QueriesService.format(QueriesService::Q_PIBOX_CREACION_SEDES_CV,
                                    companias_cv: CV_COMPANY_IDS.map { |id| "'#{id}'" }.join(","))
        ch.query(sql, timeout: 120).map do |r|
          { sede: r["sede_nombre"].to_s,
            modalidad: AlertasCreacion::Motor.modalidad_cv(r["cliente_nombre"]).to_s }
        end.uniq { |x| x[:sede] }
      end
      render json: { ok: true, sedes: sedes }
    rescue => e
      Rails.logger.error("[PiboxController#creacion_sedes_cv] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # GET /api/pibox/creacion_historico?meses=12&... — tendencia mes a mes de
    # los últimos N meses con los mismos filtros de la pantalla (menos las
    # fechas). Corre el motor MES POR MES para no cargar un año de servicios en
    # memoria de una vez, y cachea los meses cerrados (ya no cambian).
    def creacion_historico
      meses = params[:meses].to_i.clamp(2, 24)
      fin   = begin Date.iso8601(hasta_param) rescue Date.today end
      serie = (0...meses).map { |i| (fin << i).beginning_of_month }.reverse.map do |ini|
        f_fin  = [ini.end_of_month, fin].min
        cerrado = ini.end_of_month < Date.today
        key = ["pibox/creacion_historico/v1", ini.strftime("%Y-%m"), f_fin.to_s, filtros_creacion_key].join("|")
        calc = lambda do
          res = analizar_creacion(desde: ini.to_s, hasta: f_fin.to_s)
          fila = AlertasCreacion::Motor.por_mes(res[:filas]).first
          fila || { mes: ini.strftime("%Y-%m"), total: 0, alertas: 0, madrugada: 0, horario: 0 }
        end
        # Bloque normal y no `&calc`: Rails.cache.fetch le pasa (key, options)
        # al bloque, y un lambda con aridad 0 revienta con ArgumentError.
        cerrado ? Rails.cache.fetch(key, expires_in: 24.hours) { calc.call } : calc.call
      end
      render json: limpiar({ ok: true, meses: meses, por_mes: serie })
    rescue => e
      Rails.logger.error("[PiboxController#creacion_historico] #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
      render_error_publico(e)
    end

    # GET /api/pibox/creacion_export?... — Excel de los servicios con alerta.
    def creacion_export
      res = analizar_creacion
      alertas = res[:filas].select { |f| f[:tiene_alerta] }
      if alertas.empty?
        return render(json: { ok: false, error: "No hay alertas de creación para exportar en este período" }, status: :not_found)
      end
      send_xlsx(build_creacion_xlsx(alertas, res[:estadisticas]))
    rescue => e
      Rails.logger.error("[PiboxController#creacion_export] #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
      render_error_publico(e)
    end

    # POST /api/pibox/creacion_email — envía el Excel de creación por correo.
    def creacion_email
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

      BackgroundMailerHelper.run("PiboxCreacion") do
        res = analizar_creacion
        alertas = res[:filas].select { |f| f[:tiene_alerta] }
        xlsx = build_creacion_xlsx(alertas.empty? ? res[:filas].first(50) : alertas, res[:estadisticas])
        filename = "Picap_Alertas_Creacion_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Alertas por Creación de Servicios · #{desde} → #{hasta}" : asunto,
          html: html_email_simple_v321("🕒 Alertas por Creación de Servicios", "linear-gradient(90deg,#7c3aed,#5b21b6)", "#7c3aed", "#F5F3FF",
                                       desde, hasta, mensaje, usuario,
                                       "Te compartimos las alertas por creación de servicios (madrugada + horario por sede) del período."),
          attachment_bytes: xlsx[:data], attachment_filename: filename,
        )
      end
      render json: { ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Reporte en proceso. El email llegará en unos minutos." }, status: :accepted
    rescue => e
      Rails.logger.error("[PiboxController#creacion_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/pibox/enviar_email — v3.3.21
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

      BackgroundMailerHelper.run("PiboxB2B") do
        xlsx = ExcelExportService.build("Picap_Pibox_B2B") do |x|
          x.add_sheet("Resumen") do |s|
            s.banner("Auditorías Servicios Pibox B2B", "Período: #{desde} → #{hasta}", 2)
            s.kpi_section("Datos del período", [
              ["Período", "#{desde} → #{hasta}"],
              ["Generado", Time.now.strftime("%Y-%m-%d %H:%M")],
              ["Nota", "Detalle interactivo (alertas + GPS + fotos) en monitoring.picap.io → Pibox"],
            ], ncols: 2)
            s.finalize
          end
        end
        filename = "Picap_Pibox_B2B_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Reporte Pibox B2B · #{desde} → #{hasta}" : asunto,
          html: html_email_simple_v321("📦 Auditorías Servicios Pibox B2B", "linear-gradient(90deg,#ea580c,#9a3412)", "#ea580c", "#FFF7ED",
                                       desde, hasta, mensaje, usuario,
                                       "Te compartimos el resumen de auditorías Pibox B2B del período. Para alertas/GPS/fotos, abrí el módulo en el portal."),
          attachment_bytes: xlsx[:data], attachment_filename: filename,
        )
      end

      render json: { ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Reporte en proceso. El email llegará en unos minutos." }, status: :accepted
    rescue => e
      Rails.logger.error("[PiboxController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    # Tipo de tienda CV pedido: "Mostrador" | "Integración" | nil.
    def tipo_cv_param
      { "mostrador" => "Mostrador", "integracion" => "Integración" }[params[:tipo_cv].to_s.strip.downcase]
    end

    # Ciudades pedidas (varias separadas por coma), en minúscula para comparar.
    def ciudades_param
      params[:ciudad].to_s.split(",").map { |c| c.strip.downcase }.reject(&:empty?).uniq
    end

    # Firma de los filtros (sin fechas) para la caché del histórico.
    def filtros_creacion_key
      %i[pais solo_cv estados cliente sede ciudad tipo_cv].map { |k| params[k].to_s.strip.downcase }.join("~")
    end

    # Corre la query base + el motor de reglas de creación con los filtros del
    # request. Devuelve además `ciudades`: las del período ANTES de aplicar el
    # filtro de ciudad, para que el selector no se achique al elegir una.
    def analizar_creacion(desde: desde_param, hasta: hasta_param)
      filtros = []
      # v3.3.171: país validado contra PAIS_A_ISO (antes `pais[0,2]` crudo).
      iso = iso_pais
      filtros << "AND b.g_country = '#{iso}'" unless iso.empty?
      if %w[1 true].include?(params[:solo_cv].to_s) || tipo_cv_param
        filtros << "AND b.company_id IN (#{CV_COMPANY_IDS.map { |id| "'#{id}'" }.join(',')})"
      end
      # Estado: por defecto solo completados (paridad con el módulo). Con
      # estados=todos se quita el filtro para incluir creaciones canceladas/en
      # curso (relevante para la Regla 1 de madrugada).
      filtro_estado = if params[:estados].to_s == "todos"
                        ""
                      else
                        "AND b.status_cd IN (4, 107, 108)"
                      end
      sql = QueriesService.format(
        QueriesService::Q_PIBOX_CREACION,
        fecha_desde: desde, fecha_hasta: hasta,
        filtro_estado: filtro_estado,
        filtros_adicionales: filtros.join(" "),
      )
      servicios = ch.query(sql, timeout: 300)
      cli  = params[:cliente].to_s.strip.downcase
      sede = params[:sede].to_s.strip.downcase
      servicios = servicios.select { |s| s["cliente_nombre"].to_s.downcase.include?(cli) }  unless cli.empty?
      servicios = servicios.select { |s| s["sede_nombre"].to_s.downcase.include?(sede) }     unless sede.empty?
      if (mod = tipo_cv_param)
        servicios = servicios.select { |s| AlertasCreacion::Motor.modalidad_cv(s["cliente_nombre"]) == mod }
      end
      ciudad_de = ->(s) { s["ciudad"].to_s.presence || "Sin ciudad" }
      ciudades  = servicios.map(&ciudad_de).uniq.sort
      unless (cs = ciudades_param).empty?
        servicios = servicios.select { |s| cs.include?(ciudad_de.call(s).downcase) }
      end
      AlertasCreacion::Motor.analizar(servicios).merge(ciudades: ciudades)
    end

    # Excel de alertas de creación (mismas columnas que la tabla del submódulo).
    def build_creacion_xlsx(filas, _stats)
      ExcelExportService.build("alertas_creacion") do |x|
        x.add_sheet("Alertas Creación") do |s|
          s.banner("Alertas por Creación de Servicios",
                   "#{desde_param} → #{hasta_param}  ·  Servicios con alerta: #{filas.count { |f| f[:tiene_alerta] }}", 17)
          s.headers([
            "Fecha", "Hora", "País", "Ciudad", "Cliente", "Tipo CV", "Tienda/Sede", "Booking ID",
            "Usuario (cuenta)", "Estado", "Coordenadas", "Tipo alerta", "Descripción",
            "Horario permitido", "Hora real creación", "Valor servicio", "Moneda", "Resultado",
          ])
          wb = s.ws.workbook
          style_alerta = wb.styles.add_style(
            b: true, sz: 10, fg_color: "5B21B6", bg_color: "EDE9FE",
            alignment: { horizontal: :center, vertical: :center },
            border: { style: :thin, color: "EEEEEE" }
          )
          filas.each do |f|
            s.data_row(
              [
                f[:fecha], f[:hora], f[:pais], f[:ciudad], f[:cliente_nombre],
                f[:modalidad] ? "CV #{f[:modalidad]}" : "", f[:sede_nombre],
                f[:booking_id], f[:passenger_id], f[:estado], f[:coordenadas], f[:tipo_alerta],
                f[:descripcion], f[:horario_permitido], f[:hora_real], f[:valor_servicio], f[:moneda],
                f[:resultado],
              ],
              # Índices 1-based (ver ExcelExportService#data_row): 12 = Tipo alerta.
              cell_styles: { 12 => style_alerta }, money_cols: [16], text_cols: [8, 9],
            )
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # v3.3.21: template HTML genérico inline (no compartido para evitar Module dependencies).
    def html_email_simple_v321(titulo, gradient, color_main, bg_color, desde, hasta, mensaje_usuario, usuario, descripcion)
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
                <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 Excel adjunto. Detalle en <a href="https://monitoring.picap.io" style="color:#{color_main}">monitoring.picap.io</a>.</p>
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
