module Api
  # ════════════════════════════════════════════════════════════════════════
  # GANANCIAS PILOTO PIBOX (B2B)
  # Ganancias de pilotos en servicios de mensajeria corporativa (company_id),
  # agregadas por (mes, tipo_vehiculo, piloto) con top-3 clientes pivotados.
  # Roles: admin / monitoreo / financiero.
  # ════════════════════════════════════════════════════════════════════════
  class GananciasPilotoController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_ganancias

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze

    # GET /api/ganancias_piloto/cargar
    # Tabla principal: 1 fila por (mes, tipo_vehiculo, piloto) + top-3 clientes.
    def cargar
      sql = QueriesService.format(
        QueriesService::Q_GANANCIAS_PILOTO,
        fecha_desde:         desde_param,
        fecha_hasta:         hasta_param,
        filtros_adicionales: build_filtros.join("\n              "),
      )
      filas = ch.query(sql, timeout: 600)

      render json: limpiar({
        ok:           true,
        fecha_desde:  desde_param,
        fecha_hasta:  hasta_param,
        filas:        filas,
        total:        filas.size,
        estadisticas: resumen(filas),
      })
    rescue => e
      Rails.logger.error("[GananciasPilotoController#cargar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/ganancias_piloto/estadisticas
    # 6 Top-20: pilotos x vehiculo / operacion, ciudades, clientes x ciudad / operacion / vehiculo.
    # Respuesta: { tops: { pilotos_vehiculo:[...], pilotos_operacion:[...], ciudades:[...],
    #                      clientes_ciudad:[...], clientes_operacion:[...], clientes_vehiculo:[...] } }
    # Cada item: { grupo, etiqueta, detalle, valor, servicios }
    def estadisticas
      sql = QueriesService.format(
        QueriesService::Q_GANANCIAS_STATS,
        fecha_desde:         desde_param,
        fecha_hasta:         hasta_param,
        filtros_adicionales: build_filtros.join("\n              "),
      )
      rows = ch.query(sql, timeout: 600)

      render json: limpiar({
        ok:          true,
        fecha_desde: desde_param,
        fecha_hasta: hasta_param,
        tops:        rows.group_by { |r| r["grupo"] },
      })
    rescue => e
      Rails.logger.error("[GananciasPilotoController#estadisticas] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/ganancias_piloto/permanencia
    # Tabla de permanencia: 1 fila por piloto con su actividad mensual + rachas
    # de #1 consecutivas (global / por vehiculo / por operacion). Tope 200 por pago.
    def permanencia
      sql = QueriesService.format(
        QueriesService::Q_GANANCIAS_PERMANENCIA,
        fecha_desde:         desde_param,
        fecha_hasta:         hasta_param,
        filtros_adicionales: build_filtros.join("\n              "),
      )
      rows = ch.query(sql, timeout: 600)

      meses      = rows.map { |r| r["mes"] }.uniq.sort
      ultimo_mes = meses.last

      tabla = rows.group_by { |r| r["id_piloto"] }.map do |pid, prs|
        prs = prs.sort_by { |r| r["mes"] }
        ult = prs.last
        {
          id_piloto:         pid,
          piloto:            ult["piloto"],
          vehiculo:          ult["vehiculo"],
          operacion:         ult["operacion"],
          meses_activos:     prs.size,
          activo_ultimo_mes: prs.any? { |r| r["mes"] == ultimo_mes },
          servicios:         prs.sum { |r| r["servicios"].to_i },
          pagado:            prs.sum { |r| r["pagado"].to_f },
          ganancia:          prs.sum { |r| r["ganancia"].to_f },
          racha_global:      racha_top(prs, "rank_global"),
          racha_vehiculo:    racha_top(prs, "rank_vehiculo"),
          racha_operacion:   racha_top(prs, "rank_operacion"),
        }
      end

      tabla.sort_by! { |t| -t[:pagado] }

      render json: limpiar({
        ok:          true,
        fecha_desde: desde_param,
        fecha_hasta: hasta_param,
        meses:       meses,
        total_meses: meses.size,
        ultimo_mes:  ultimo_mes,
        tabla:       tabla.first(200),
      })
    rescue => e
      Rails.logger.error("[GananciasPilotoController#permanencia] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/ganancias_piloto/export
    # Exporta a Excel (.xlsx):
    #   1) "Resumen Mensual"      — un renglón por mes del rango, con la variación
    #                               contra el mes anterior.
    #   2) "Detalle"              — todas las filas juntas (para pivotear).
    #   3) una hoja POR MES       — el mismo detalle partido, para leerlo.
    #   4) "Historico Pilotos"    — ganancia por piloto y por mes, con la
    #                               variación en valores y % y una observación.
    #   5) "Estadistica (Top 20)" — los 6 Top-20 de la pestaña Estadísticas.
    #
    # Respeta los mismos filtros (fechas, país, cliente, piloto, ciudad, vehículo)
    # y el umbral opcional de "pago de más" (params sobrepago + solo_sobrepago).
    #
    # Todo lo derivado se calcula en Ruby sobre las mismas filas que ya traía la
    # query: no hay SQL nuevo ni una segunda vuelta a ClickHouse.
    def export
      filtros = build_filtros.join("\n              ")

      # ── Hoja 1: Detalle ─────────────────────────────────────────────────
      sql_detalle = QueriesService.format(
        QueriesService::Q_GANANCIAS_PILOTO,
        fecha_desde: desde_param, fecha_hasta: hasta_param,
        filtros_adicionales: filtros,
      )
      filas = ch.query(sql_detalle, timeout: 600)

      # Filtro opcional "pago de más" (paridad con el export CSV del front)
      sobrepago = params[:sobrepago].to_f
      solo_sob  = params[:solo_sobrepago].to_s == "solo"
      filas = filas.select { |f| f["total_pagado_piloto"].to_f > sobrepago } if solo_sob && sobrepago > 0

      # ── Hoja 2: Estadísticas (Top 20) ──────────────────────────────────
      sql_stats = QueriesService.format(
        QueriesService::Q_GANANCIAS_STATS,
        fecha_desde: desde_param, fecha_hasta: hasta_param,
        filtros_adicionales: filtros,
      )
      tops = ch.query(sql_stats, timeout: 600).group_by { |r| r["grupo"] }

      resumen   = GananciasPilotoExport.resumen_mensual(filas)
      meses     = GananciasPilotoExport.meses(filas)
      grupos    = GananciasPilotoExport.por_mes(filas)
      historico = GananciasPilotoExport.historico(filas)

      # Un rango largo generaría un libro imposible de abrir. Se exportan los
      # meses MÁS RECIENTES y el resumen lo dice, en vez de recortar callado.
      meses_hoja  = meses.last(GananciasPilotoExport::MAX_HOJAS_MES)
      meses_fuera = meses - meses_hoja

      xlsx = ExcelExportService.build("ganancias_piloto_pibox") do |x|
        # ── Hoja: Resumen Mensual ──
        escribir_resumen_mensual(x, resumen, meses_fuera)

        # ── Hoja 1: Detalle ──
        x.add_sheet("Detalle") do |s|
          s.banner("Ganancias Piloto Pibox — Detalle",
                   "#{desde_param} → #{hasta_param}  ·  Filas: #{filas.size}", 20)
          s.headers([
            "Tipo Veh.", "Mes", "Rank", "ID Piloto", "Piloto", "Ciudad", "Serv.",
            "Total Pagado", "Ganancia Neta", "Comisión Pibox",
            "Cliente 1", "Ingresos 1", "Cliente 2", "Ingresos 2", "Cliente 3", "Ingresos 3",
            "Conteo/Serv", "Sin Comis./Serv", "Comis./Serv", "Comis. Total",
          ])
          money_cols = [8, 9, 10, 12, 14, 16, 17, 18, 19, 20]
          filas.each do |f|
            s.data_row(
              [
                f["tipo_vehiculo"], GananciasPilotoExport.etiqueta_mes(f["mes"]),
                f["ranking"].to_i, f["id_piloto"], f["piloto"], f["ciudad"], f["servicios"].to_i,
                f["total_pagado_piloto"].to_f, f["ganancia_neta"].to_f, f["comision_pibox"].to_f,
                f["cliente_1"], f["ingresos_1"].to_f, f["cliente_2"], f["ingresos_2"].to_f,
                f["cliente_3"], f["ingresos_3"].to_f,
                f["conteo_valor_servicio"].to_f, f["valor_sin_comision_servicio"].to_f,
                f["valor_comision_servicio"].to_f, f["valor_comision_total"].to_f,
              ],
              right_align: [3, 7],
              money_cols:  money_cols,
            )
          end
          s.finalize(freeze_row: 5)
        end

        # ── Una hoja por mes (mismo detalle, partido) ──
        meses_hoja.reverse_each do |mes|
          escribir_detalle_mes(x, mes, grupos[mes] || [])
        end

        # ── Hoja: Histórico por piloto ──
        escribir_historico(x, historico, meses_hoja)

        # ── Hoja 2: Estadística (Top 20) ──
        x.add_sheet("Estadistica (Top 20)") do |s|
          s.banner("Ganancias Piloto Pibox — Estadística (Top 20)",
                   "#{desde_param} → #{hasta_param}", 5)
          # cada bloque: [grupo, título, etiqueta de la col 'detalle' ('' = sin col), valor]
          bloques = [
            ["pilotos_vehiculo",   "🏍️ Top 20 pilotos por vehículo",        "Vehículo",  "Pagado"],
            ["pilotos_operacion",  "📦 Top 20 pilotos por operación",         "Operación", "Pagado"],
            ["ciudades",           "🏙️ Top 20 ciudades (ganancia pilotos)",  "",          "Pagado"],
            ["clientes_ciudad",    "🏢 Top 20 clientes por ciudad",           "Ciudad",    "Cobrado"],
            ["clientes_operacion", "🏢 Top 20 clientes por operación",        "Operación", "Cobrado"],
            ["clientes_vehiculo",  "🏢 Top 20 clientes por vehículo",         "Vehículo",  "Cobrado"],
          ]
          bloques.each do |grupo, titulo, detalle_lbl, valor_lbl|
            items    = tops[grupo] || []
            nombre_h = detalle_lbl.empty? ? "Ciudad" : "Nombre"
            cols     = detalle_lbl.empty? ? ["#", nombre_h, valor_lbl, "Serv."]
                                          : ["#", nombre_h, detalle_lbl, valor_lbl, "Serv."]
            s.section_title(titulo, cols.size)
            s.headers(cols)
            items.each_with_index do |it, i|
              row = if detalle_lbl.empty?
                      [i + 1, it["etiqueta"], it["valor"].to_f, it["servicios"].to_i]
                    else
                      [i + 1, it["etiqueta"], it["detalle"], it["valor"].to_f, it["servicios"].to_i]
                    end
              valor_col = detalle_lbl.empty? ? 3 : 4
              serv_col  = valor_col + 1
              s.data_row(row, right_align: [1, serv_col], money_cols: [valor_col])
            end
            s.blank_rows(2)
          end
          s.finalize
        end
      end

      send_data xlsx[:data], type: xlsx[:mimetype],
                filename: xlsx[:filename], disposition: "attachment"
    rescue => e
      Rails.logger.error("[GananciasPilotoController#export] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    private

    # ── Hojas nuevas del export ─────────────────────────────────────────────

    # Resumen estadístico por mes: un renglón por mes del rango con su variación
    # contra el mes anterior. El primer mes no tiene contra qué compararse, así
    # que sus columnas de variación van vacías (no en 0, que se leería como
    # "no cambió").
    def escribir_resumen_mensual(x, resumen, meses_fuera)
      x.add_sheet("Resumen Mensual") do |s|
        sub = "#{desde_param} → #{hasta_param}  ·  #{resumen.size} meses"
        sub += "  ·  ⚠ El libro solo trae hoja para los últimos #{GananciasPilotoExport::MAX_HOJAS_MES} meses; " \
               "quedaron fuera #{meses_fuera.map { |m| GananciasPilotoExport.etiqueta_mes(m) }.join(', ')}" if meses_fuera.any?
        s.banner("Ganancias Piloto Pibox — Resumen Mensual", sub, 13)
        s.headers([
          "Mes", "Pilotos", "Servicios", "Total Pagado", "Ganancia Neta", "Comisión Pibox",
          "Pagado / Piloto", "Valor / Servicio", "Δ Pagado ($)", "Δ Pagado (%)",
          "Δ Servicios (%)", "Top Piloto del Mes", "Top Ciudad del Mes",
        ])
        resumen.each do |r|
          s.data_row(
            [
              r[:etiqueta], r[:pilotos], r[:servicios], r[:total_pagado], r[:ganancia_neta],
              r[:comision_pibox], r[:pagado_x_piloto], r[:valor_x_servicio],
              r[:var_abs], r[:var_pct], r[:var_serv_pct],
              "#{r[:top_piloto]} (#{GananciasPilotoExport.moneda(r[:top_piloto_valor])})",
              r[:top_ciudad],
            ],
            right_align: [2, 3, 10, 11],
            money_cols:  [4, 5, 6, 7, 8, 9],
          )
        end
        s.finalize(freeze_row: 5)
      end
    end

    # Detalle de UN mes, con las mismas columnas que la hoja combinada menos la
    # de mes (que sería la misma en todas las filas y es el nombre de la hoja).
    def escribir_detalle_mes(x, mes, filas_mes)
      etiqueta = GananciasPilotoExport.etiqueta_mes(mes)
      x.add_sheet(nombre_hoja_mes(etiqueta)) do |s|
        s.banner("Ganancias Piloto Pibox — #{etiqueta}",
                 "Filas: #{filas_mes.size}  ·  " \
                 "Pagado: #{GananciasPilotoExport.moneda(filas_mes.sum { |f| f['total_pagado_piloto'].to_f })}", 19)
        s.headers([
          "Tipo Veh.", "Rank", "ID Piloto", "Piloto", "Ciudad", "Serv.",
          "Total Pagado", "Ganancia Neta", "Comisión Pibox",
          "Cliente 1", "Ingresos 1", "Cliente 2", "Ingresos 2", "Cliente 3", "Ingresos 3",
          "Conteo/Serv", "Sin Comis./Serv", "Comis./Serv", "Comis. Total",
        ])
        filas_mes.each do |f|
          s.data_row(
            [
              f["tipo_vehiculo"], f["ranking"].to_i, f["id_piloto"], f["piloto"], f["ciudad"],
              f["servicios"].to_i,
              f["total_pagado_piloto"].to_f, f["ganancia_neta"].to_f, f["comision_pibox"].to_f,
              f["cliente_1"], f["ingresos_1"].to_f, f["cliente_2"], f["ingresos_2"].to_f,
              f["cliente_3"], f["ingresos_3"].to_f,
              f["conteo_valor_servicio"].to_f, f["valor_sin_comision_servicio"].to_f,
              f["valor_comision_servicio"].to_f, f["valor_comision_total"].to_f,
            ],
            right_align: [2, 6],
            money_cols:  [7, 8, 9, 11, 13, 15, 16, 17, 18, 19],
          )
        end
        s.finalize(freeze_row: 5)
      end
    end

    # Histórico: un renglón por piloto, con su ganancia mes a mes y, al lado de
    # cada mes, cuánto varió contra el mes anterior EN EL QUE ESTUVO ACTIVO. Los
    # meses sin actividad quedan vacíos: poner 0 diría que trabajó y no ganó.
    def escribir_historico(x, historico, meses)
      x.add_sheet("Historico Pilotos") do |s|
        cols_mes = meses.flat_map { |m| [GananciasPilotoExport.etiqueta_mes(m), "Δ %"] }
        total_cols = 4 + cols_mes.size + 6

        s.banner("Ganancias Piloto Pibox — Histórico por Piloto",
                 "#{desde_param} → #{hasta_param}  ·  #{historico.size} pilotos  ·  " \
                 "Ganancia = Total Pagado al piloto (suma de todos sus vehículos en el mes)",
                 total_cols)
        s.headers(["ID Piloto", "Piloto", "Ciudad", "Vehículos"] + cols_mes +
                  ["Total Rango", "Meses Activos", "Promedio Mensual",
                   "Δ Primero→Último ($)", "Δ Primero→Último (%)", "Observación"])

        # Índices 1-based de las columnas de plata: los valores de cada mes
        # (pares) más Total, Promedio y la variación absoluta del cierre.
        money_cols = meses.each_index.map { |i| 5 + (i * 2) }
        base       = 4 + cols_mes.size
        money_cols += [base + 1, base + 3, base + 4]
        pct_cols    = meses.each_index.map { |i| 6 + (i * 2) } + [base + 2, base + 5]

        historico.each do |h|
          celdas_mes = meses.flat_map do |m|
            v = h[:por_mes][m]
            d = h[:deltas][m]
            [v ? v[:pagado] : nil, d ? d[:pct] : nil]
          end
          s.data_row(
            [h[:id_piloto], h[:piloto], h[:ciudad], h[:vehiculos]] + celdas_mes +
              [h[:total], h[:meses_activos], h[:promedio], h[:var_abs], h[:var_pct], h[:observacion]],
            right_align: pct_cols,
            money_cols:  money_cols,
          )
        end
        s.finalize(freeze_row: 5)
      end
    end

    # Excel no acepta []:*?/\\ en el nombre de una hoja y la corta a 31
    # caracteres. Las etiquetas de mes son cortas, pero el saneo va igual para
    # que un cambio de formato no reviente el export entero.
    def nombre_hoja_mes(etiqueta)
      etiqueta.to_s.gsub(%r{[\[\]:*?/\\]}, " ").strip[0, 31]
    end


    # Racha maxima de meses CONSECUTIVOS en que el piloto fue #1 (rank==1) en la
    # dimension dada. prs viene ordenado por mes ('YYYY-MM'); un mes inactivo o un
    # rank!=1 corta la racha.
    def racha_top(prs, rank_key)
      best = 0
      cur  = 0
      prev = nil
      prs.each do |r|
        if r[rank_key].to_i == 1
          cur = (prev && mes_consecutivo?(prev, r["mes"])) ? cur + 1 : 1
        else
          cur = 0
        end
        best = cur if cur > best
        prev = r["mes"]
      end
      best
    end

    # ¿'YYYY-MM' b es el mes inmediatamente siguiente a 'YYYY-MM' a?
    def mes_consecutivo?(a, b)
      ay, am = a.split("-").map(&:to_i)
      by, bm = b.split("-").map(&:to_i)
      (by * 12 + bm) - (ay * 12 + am) == 1
    end

    def validar_rol_ganancias
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)

      render json: {
        ok:    false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end

    # Construye los fragmentos WHERE extra (cada uno inicia con AND) desde los params.
    # Compartido por #cargar y #estadisticas.
    def build_filtros
      filtros = []

      # v3.3.171: país validado contra PAIS_A_ISO (antes `pais[0,2]` crudo).
      iso = iso_pais
      filtros << "AND b.g_country = '#{iso}'" unless iso.empty?

      cliente_id = params[:cliente_id].to_s.strip
      filtros << "AND b.company_id = '#{esc(cliente_id)}'" unless cliente_id.empty?

      cliente = params[:cliente].to_s.strip
      unless cliente.empty?
        filtros << "AND b.company_id IN (SELECT _id FROM picapmongoprod.companies " \
                   "WHERE LOWER(name) LIKE '%#{esc(cliente.downcase)}%')"
      end

      piloto_id = params[:piloto_id].to_s.strip
      filtros << "AND b.driver_id = '#{esc(piloto_id)}'" unless piloto_id.empty?

      ciudad = params[:ciudad].to_s.strip
      unless ciudad.empty?
        c = esc(ciudad)
        filtros << "AND (b.g_locality = '#{c}' OR b.g_adm_area_lv_2 = '#{c}' OR b.g_adm_area_lv_1 = '#{c}')"
      end

      # Tipo de servicio/vehiculo: filtra por NOMBRE del vehicle_type (Moto/Carry/NHR/NPR/NKR/Carro...)
      tipo_vehiculo = params[:tipo_vehiculo].to_s.strip
      unless tipo_vehiculo.empty?
        filtros << "AND b.served_vehicle_type_id IN (SELECT _id FROM picapmongoprod.vehicle_types " \
                   "WHERE JSONExtractString(name,'es') = '#{esc(tipo_vehiculo)}')"
      end

      # Opcional: filtro exacto por requested_service_type_id
      tipo_servicio = params[:tipo_servicio].to_s.strip
      filtros << "AND b.requested_service_type_id = '#{esc(tipo_servicio)}'" unless tipo_servicio.empty?

      filtros
    end

    # Escape de comillas simples para ClickHouse (no hay binding de parametros).
    def esc(value)
      QueriesService.lit(value)
    end

    # KPIs de resumen sobre las filas ya agregadas (1 fila = piloto+vehiculo+mes).
    def resumen(filas)
      {
        total_filas:     filas.size,
        total_pilotos:   filas.map { |r| r["id_piloto"] }.uniq.size,
        total_servicios: filas.sum { |r| r["servicios"].to_i },
        total_pagado:    filas.sum { |r| r["total_pagado_piloto"].to_f },
        total_ganancia:  filas.sum { |r| r["ganancia_neta"].to_f },
        total_comision:  filas.sum { |r| r["comision_pibox"].to_f },
      }
    end
  end
end
