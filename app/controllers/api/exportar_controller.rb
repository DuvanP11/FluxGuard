# app/controllers/api/exportar_controller.rb
# Exportaciones Excel para los 5 módulos principales (Bloque H).
# Cédula, Auditoría, Pibox y Audit-logs quedan como stubs (Bloque H.2).

module Api
  class ExportarController < ApplicationController
    before_action :authenticate_user!

    # GET /api/exportar/evasion?desde=&hasta=&pais=
    def evasion
      desde, hasta, pais = desde_param, hasta_param, pais_param
      send_xlsx(self.class.build_evasion_xlsx(desde, hasta, pais, iso_pais, ch))
    rescue => e
      handle_error(e, "evasion")
    end

    # v3.3.21: builder reutilizable para ResumenController#enviar_email.
    def self.build_evasion_xlsx(desde, hasta, pais, iso, ch)
      cte = QueriesService.cte_con_pais(iso)
      k = ch.query(QueriesService.format(cte + QueriesService::KPIS_SUFFIX,
                                          fecha_desde: desde, fecha_hasta: hasta)).first || {}
      sql_det = QueriesService.format(cte + DETALLE_SUFFIX_EVASION,
                                       fecha_desde: desde, fecha_hasta: hasta)
      rows = ch.query(sql_det, timeout: 300)

      ExcelExportService.build("Picap_Evasion_Comisiones") do |x|
        x.add_sheet("Resumen Ejecutivo") do |s|
          s.banner("Evasión de Comisiones — #{pais.to_s.empty? ? 'Todos los países' : pais}",
                   "Período: #{desde} → #{hasta}", 4)
          total = k["total"].to_i; conf = k["confirmadas"].to_i; prob = k["probables"].to_i
          tasa  = total > 0 ? ((conf + prob).to_f / total * 100).round(1) : 0
          s.kpi_section("Métricas generales", [
            ["Total servicios auditados",       total],
            ["Evasión confirmada (nivel 3)",    conf],
            ["Evasión probable (nivel 2)",      prob],
            ["OK — Sin evasión",                k["ok"].to_i],
            ["Sin GPS",                         k["sin_gps"].to_i],
            ["Tasa de evasión (%)",             "#{tasa}%"],
            ["Comisión evadida estimada (COP)", k["comision_evadida"].to_i],
            ["Penalización evadida (COP)",      k["penalizacion_evadida"].to_i],
          ], ncols: 2)
          s.finalize
        end

        x.add_sheet("Detalle", tab_color: ExcelExportService::COLORS[:purple]) do |s|
          s.banner("Detalle de Servicios — Evasión",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{rows.size}", 16)
          s.headers([
            "Fecha", "Booking ID", "Driver ID", "Conductor",
            "Empresa", "Tipo servicio", "Moneda", "País", "Ciudad",
            "Costo Est.", "Min entre eventos", "Distancia (m)",
            "Veredicto", "Nivel", "Comisión svc", "Comisión + Pen.",
          ])
          rows.each do |r|
            nivel = r["nivel"].to_i
            veredicto = nivel == 3 ? "EVASION CONFIRMADA" : nivel == 2 ? "EVASION PROBABLE" : "OK"
            # Las dos últimas columnas van como fórmula para que se vea el cálculo:
            #   Comisión svc    = Costo Est. (J) × tasa (10% en todos los países)
            #   Comisión + Pen. = Comisión svc (O) × (1 + 5% de penalización)
            # Misma aritmética que comision_servicio / comision_mas_penalizacion
            # de la query, que sigue alimentando los KPIs de la hoja Resumen.
            f     = s.current_row
            tasa  = QueriesService.tasa_para(r["pais"].to_s)
            pct   = format("%g%%", (tasa * 100).round(2))
            costo = r["costo_estimado"].to_f.round(2)
            com   = costo * tasa
            s.data_row([
              r["creacion_servicio"].to_s[0, 16], r["booking_id"].to_s, r["id_driver"].to_s,
              r["name_driver"].to_s, r["id_company"].to_s, r["type_service"].to_s,
              r["moneda"].to_s, r["pais"].to_s, r["ciudad"].to_s,
              costo, r["minutos_entre_eventos"].to_i,
              r["distancia_cancel_destino"].to_f.round(1),
              veredicto, nivel,
              "=J#{f}*#{pct}",
              "=O#{f}*(1+5%)",
            ], right_align: [10, 11, 12, 14, 15, 16], formula_cols: [15, 16],
               formula_values: Array.new(14) + [com.round(2), (com * 1.05).round(2)])
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # GET /api/exportar/estafa?desde=&hasta=&pais=
    def estafa
      desde, hasta, pais = desde_param, hasta_param, pais_param
      send_xlsx(self.class.build_estafa_xlsx(desde, hasta, pais, iso_pais, ch))
    rescue => e
      handle_error(e, "estafa")
    end

    # v3.3.20: builder centralizado del xlsx de Estafa, reusable desde
    # EstafaController#enviar_email.
    def self.build_estafa_xlsx(desde, hasta, pais, iso, ch)
      filtro_pais = iso.to_s.empty? ? "" : "AND b.g_country = '#{iso}'"
      sql = QueriesService.format(
        QueriesService::Q_ESTAFA_BASE,
        desde: desde, hasta: hasta,
        filtro_pais: filtro_pais,
        # v3.3.136: dos listas, no una. Si acá se pasara la lista completa como
        # `kws_estafa`, el token quedaría sin reemplazar y la query reventaría.
        kws_fuertes: EstafaController::KW_FUERTES_SQL,
        kws_debiles: EstafaController::KW_DEBILES_SQL,
        nombres_alerta: EstafaController::NOMBRES_ALERTA_SQL,
        nombres_marcas: EstafaController::NOMBRES_MARCAS_SQL,
        limit_filas: 20_000,
      )
      rows_raw = ch.query(sql, timeout: 300)
      seen = {}
      rows_raw.each { |r| seen[r["booking_id"]] ||= r }
      rows = seen.values

      # v3.3.136: mismo criterio que el panel — regla D para la señal y tres
      # veredictos. Antes acá se aplicaba "cualquier palabra = ESTAFA", así que
      # el Excel exportado y la pantalla podían contradecirse.
      n_estafa = 0
      enriched = rows.map do |r|
        ind      = r["indications"].to_s.downcase
        fuertes  = EstafaController::KW_FUERTES.select { |kw| ind.include?(kw) }
        debiles  = EstafaController::KW_DEBILES.select { |kw| ind.include?(kw) }
        senal    = fuertes.any? || debiles.size >= 2
        if r["nombre_alerta"].to_i == 1
          senal = true
          fuertes = [EstafaController.etiqueta_nombre(r["name_user"]) || "nombre sospechoso"] + fuertes
        end
        cls =
          if senal && r["es_denuncia"].to_i == 1 then "ESTAFA"
          elsif senal && r["es_b2b"].to_i != 1   then "SOSPECHA"
          else                                        "OK"
          end
        n_estafa += 1 if cls == "ESTAFA"
        r.merge("clasificacion" => cls, "palabras" => (fuertes + debiles).first(10))
      end
      total = enriched.size

      ExcelExportService.build("Picap_Estafa") do |x|
        x.add_sheet("Estadística") do |s|
          s.banner("Servicios Estafa — Estadística",
                   "Período: #{desde} → #{hasta}  ·  País: #{pais.to_s.empty? ? 'Todos' : pais}", 3)
          s.kpi_section("Resumen de clasificación", [
            ["Total servicios analizados", total],
            ["Estafa confirmada",          n_estafa],
            ["OK — Sin indicadores",       total - n_estafa],
            ["% Estafa",                   total > 0 ? "#{(n_estafa.to_f / total * 100).round(1)}%" : "0%"],
          ], ncols: 2)
          s.finalize
        end

        x.add_sheet("Detalle") do |s|
          s.banner("Detalle de Servicios — Estafa",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{total}", 11)
          s.headers([
            "Fecha", "Booking ID", "Driver ID", "User ID", "Usuario",
            "País", "Ciudad", "Razón cancelación", "Clasificación",
            "Palabras detectadas", "Indications (resumen)",
          ])
          enriched.each do |r|
            s.data_row([
              r["fecha_servicio"].to_s[0, 16],
              r["booking_id"].to_s,
              r["driver_id"].to_s,
              r["user_id"].to_s,
              r["name_user"].to_s,
              r["pais"].to_s,
              r["city"].to_s,
              r["cancelation_reason"].to_s,
              r["clasificacion"],
              r["palabras"].join(", "),
              r["indications"].to_s[0, 500],
            ])
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # GET /api/exportar/bloqueos?desde=&hasta=
    # v2: ahora genera 4 hojas (Alertas / Bloqueados Actuales / Reactivaciones /
    # Estadística General) e incluye la columna "Tipo de Cuenta" derivada de
    # suspended_service_types. Reutilizado por BloqueosController#enviar_email.
    def bloqueos
      desde, hasta = desde_param, hasta_param
      send_xlsx(self.class.build_bloqueos_xlsx(desde, hasta, ch))
    rescue => e
      handle_error(e, "bloqueos")
    end

    # Builder centralizado del xlsx de Bloqueos. Recibe `ch` como dependencia
    # explícita para que pueda ser llamado desde otro controller sin
    # instanciar ExportarController.
    #
    # Genera 4 hojas:
    #   1. Alertas (filas con veredicto != TODO OK)
    #   2. Bloqueados Actuales (esta_activo = bloqueado)
    #   3. Reactivaciones (esta_activo = activo)
    #   4. Estadística General (resumen + breakdown por tipo_cuenta)
    def self.build_bloqueos_xlsx(desde, hasta, ch)
      rows = ch.query(QueriesService.format(QueriesService::Q_BLOQUEOS,
                                             fecha_desde: desde, fecha_hasta: hasta), timeout: 300)

      # Enrich con país + motivo + veredicto (igual que bloqueos_controller)
      rows = rows.map do |r|
        r["pais_nombre"] = MotivoMapper::PAISES_MAP[r["pais_codigo"]] || r["pais_codigo"]
        # v2.1: normalizar ciudad (Bogotá variants → "Bogotá")
        r["ciudad"] = MotivoMapper.normalizar_ciudad(r["ciudad"])
        # v2.5: motivo desde `message` per-suspensión, fallback estricto a user-level
        raw_message = r["message_suspension"].to_s.strip
        r["motivo_mapeado"] = if !raw_message.empty?
          MotivoMapper.mapear(raw_message)
        else
          MotivoMapper.mapear_estricto(
            r["quien_suspende"],
            comentario_driver: r["comentario_driver"],
            comentario_user:   r["comentario_user"],
            comentario_expulsion_user: r["comentario_expulsion_user"],
          )
        end
        # v2.6: override quien_suspende y tipo_cuenta si el motivo es inequívoco
        # v3.3.127: la lógica vive en MotivoMapper para no divergir de la vista.
        MotivoMapper.aplicar_clasificacion!(r)
        dias = r["dias_bloqueado_total"].to_i
        tipo_blq = r["tipo_bloqueo"].to_s
        if tipo_blq == "EXPULSADO"
          r["veredicto"] = "EXPULSIÓN PERMANENTE"
        else
          r["veredicto"] = dias > 30 ? "ALERTA DE TIEMPO" : "TODO OK"
        end
        r
      end

      # Clasificar
      alertas     = rows.select { |r| r["veredicto"] != "TODO OK" }
      bloqueados  = rows.select { |r| r["esta_activo"] == "bloqueado" }
      reactivados = rows.select { |r| r["esta_activo"] == "activo" }

      # v2.5: incluye Permanente (per-suspension) y Mensaje (raw from suspension table)
      headers_detalle = [
        "Suspensión ID", "Fecha", "ID Usuario", "Nombre",
        "A Quien Suspende", "Tipo Usuario", "Tipo de Cuenta",
        "Service Types", "País", "Ciudad", "Tipo Bloqueo", "Permanente", "Veredicto",
        "Días bloqueado", "Motivo", "Mensaje (raw)", "Comentario driver", "Comentario user",
        "Expulsado (user)", "Activo",
      ].freeze

      build_data_row = ->(r) {
        [
          r["suspension_id"].to_s,
          r["fecha_ultima_suspension"].to_s,
          r["id_usuario"].to_s,
          r["nombre"].to_s,
          r["quien_suspende"].to_s,
          r["tipo_usuario"].to_s,
          r["tipo_cuenta"].to_s,
          r["service_types"].to_s,
          r["pais_nombre"].to_s,
          r["ciudad"].to_s,
          r["tipo_bloqueo"].to_s,
          r["permanent_flag"].to_i == 1 ? "Sí" : "No",
          r["veredicto"].to_s,
          r["dias_bloqueado_total"].to_i,
          r["motivo_mapeado"].to_s,
          r["message_suspension"].to_s[0, 300],
          r["comentario_driver"].to_s[0, 300],
          r["comentario_user"].to_s[0, 300],
          r["expulsado"].to_s,
          r["esta_activo"].to_s,
        ]
      }

      ExcelExportService.build("Picap_Bloqueos") do |x|
        # ── Hoja 1: Alertas ───────────────────────────────────────────────
        x.add_sheet("Alertas") do |s|
          s.banner("Alertas de Bloqueo",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{alertas.size}", 16)
          s.headers(headers_detalle)
          alertas.each { |r| s.data_row(build_data_row.(r), right_align: [14]) }
          s.finalize(freeze_row: 4)
        end

        # ── Hoja 2: Bloqueados Actuales ────────────────────────────────────
        x.add_sheet("Bloqueados Actuales") do |s|
          s.banner("Cuentas Actualmente Bloqueadas",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{bloqueados.size}", 16)
          s.headers(headers_detalle)
          bloqueados.each { |r| s.data_row(build_data_row.(r), right_align: [14]) }
          s.finalize(freeze_row: 4)
        end

        # ── Hoja 3: Reactivaciones ────────────────────────────────────────
        x.add_sheet("Reactivaciones") do |s|
          s.banner("Cuentas Reactivadas",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{reactivados.size}", 16)
          s.headers(headers_detalle)
          reactivados.each { |r| s.data_row(build_data_row.(r), right_align: [14]) }
          s.finalize(freeze_row: 4)
        end

        # ── Hoja 4: Estadística General ───────────────────────────────────
        x.add_sheet("Estadística General") do |s|
          s.banner("Estadística General de Bloqueos",
                   "Período: #{desde} → #{hasta}", 4)
          s.headers(["Métrica", "Total", "% del total", "Detalle"])
          total = rows.size.to_f
          pct = ->(n) { total > 0 ? "#{(n.to_f / total * 100).round(1)}%" : "0%" }

          # Cross-stats: tipo_bloqueo × tipo_cuenta
          counts = {
            "Total cuentas en período"            => rows.size,
            "Bloqueados (suspendidos + expulsados)" => bloqueados.size,
            "  - Expulsados (permanentes)"        => rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO" },
            "  - Suspendidos"                     => rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" },
            "Reactivados"                         => reactivados.size,
            "Alertas (>30 días bloqueados)"       => alertas.count { |r| r["veredicto"] == "ALERTA DE TIEMPO" },
          }
          counts.each do |label, n|
            s.data_row([label, n, label.start_with?("  ") ? "" : pct.(n), ""], right_align: [2])
          end
          # Por tipo de cuenta
          s.data_row(["", "", "", ""])  # separator
          s.data_row(["── Por Tipo de Cuenta ──", "", "", ""])
          %w[Pasajero Piloto\ Pibox Piloto\ Rent Piloto\ Pibox+Rent].each do |tc|
            n = rows.count { |r| r["tipo_cuenta"] == tc }
            next if n.zero?
            s.data_row([tc, n, pct.(n), ""], right_align: [2])
          end
          # Por tipo de bloqueo cruzado con tipo de cuenta
          s.data_row(["", "", "", ""])
          s.data_row(["── Expulsados × Tipo de Cuenta ──", "", "", ""])
          exp_pibox  = rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO" && r["tipo_cuenta"].to_s.include?("Pibox") }
          exp_rent   = rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO" && r["tipo_cuenta"].to_s.include?("Rent") }
          exp_pasaj  = rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO" && r["tipo_cuenta"] == "Pasajero" }
          s.data_row(["Pilotos Pibox expulsados",   exp_pibox,  pct.(exp_pibox),  ""], right_align: [2])
          s.data_row(["Pilotos Rent expulsados",    exp_rent,   pct.(exp_rent),   ""], right_align: [2])
          s.data_row(["Pasajeros expulsados",       exp_pasaj,  pct.(exp_pasaj),  ""], right_align: [2])
          s.data_row(["", "", "", ""])
          s.data_row(["── Suspendidos × Tipo de Cuenta ──", "", "", ""])
          sus_pibox  = rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" && r["tipo_cuenta"].to_s.include?("Pibox") }
          sus_rent   = rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" && r["tipo_cuenta"].to_s.include?("Rent") }
          sus_pasaj  = rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" && r["tipo_cuenta"] == "Pasajero" }
          s.data_row(["Pilotos Pibox suspendidos",  sus_pibox,  pct.(sus_pibox),  ""], right_align: [2])
          s.data_row(["Pilotos Rent suspendidos",   sus_rent,   pct.(sus_rent),   ""], right_align: [2])
          s.data_row(["Pasajeros suspendidos",      sus_pasaj,  pct.(sus_pasaj),  ""], right_align: [2])
          # Top 10 ciudades
          s.data_row(["", "", "", ""])
          s.data_row(["── Top 10 Ciudades con Más Bloqueos ──", "", "", ""])
          ciudades = bloqueados.group_by { |r| r["ciudad"].to_s.empty? ? "(sin ciudad)" : r["ciudad"] }
                               .map { |c, v| [c, v.size] }
                               .sort_by { |_, n| -n }
                               .first(10)
          ciudades.each { |c, n| s.data_row([c, n, "#{(bloqueados.size > 0 ? n.to_f / bloqueados.size * 100 : 0).round(1)}% (de bloqueados)", ""], right_align: [2]) }

          # v2.1: Top 10 motivos por tipo de cuenta (Piloto Pibox / Piloto Rent / Pasajero)
          ["Piloto Pibox", "Piloto Rent", "Piloto Pibox+Rent", "Pasajero"].each do |tc|
            subset = bloqueados.select { |r| r["tipo_cuenta"] == tc }
            next if subset.empty?
            s.data_row(["", "", "", ""])
            s.data_row(["── Top 10 Motivos · #{tc} (#{subset.size} bloqueados) ──", "", "", ""])
            motivos = Hash.new(0)
            subset.each do |r|
              m = r["motivo_mapeado"].to_s.strip
              motivos[m] += 1 unless m.empty?
            end
            motivos.sort_by { |_, v| -v }.first(10).each do |motivo, count|
              pct_tc = subset.size > 0 ? (count.to_f / subset.size * 100).round(1) : 0
              s.data_row([motivo, count, "#{pct_tc}% (de #{tc})", ""], right_align: [2])
            end
          end

          s.finalize(freeze_row: 4)
        end
      end
    end

    # GET /api/exportar/pagos?desde=&hasta=&pais=&tipo=tc|promo
    def pagos
      desde, hasta = desde_param, hasta_param
      send_xlsx(self.class.build_pagos_xlsx(desde, hasta, iso_pais, params[:ciudad].to_s.strip, params[:tipo].to_s, ch))
    rescue => e
      handle_error(e, "pagos")
    end

    # v3.3.21: builder reutilizable para PagosController#enviar_email.
    def self.build_pagos_xlsx(desde, hasta, pais_iso, ciudad, tipo_str, ch)
      tipo   = tipo_str == "promo" ? :promo : :tc
      filtro = QueriesService.pagos_filtro(pais_iso, ciudad)
      cte = tipo == :promo ? QueriesService::PROMO_BASE_CTE : QueriesService::TC_BASE_CTE
      kpis_sql  = QueriesService.format(cte + QueriesService::KPIS_SUFFIX_PAGOS,     desde: desde, hasta: hasta, filtro: filtro)
      trend_sql = QueriesService.format(cte + QueriesService::TREND_SUFFIX_PAGOS,    desde: desde, hasta: hasta, filtro: filtro)
      duo_sql   = QueriesService.format(cte + QueriesService::DUO_SUFFIX_PAGOS,      desde: desde, hasta: hasta, filtro: filtro)
      cd_sql    = QueriesService.format(cte + QueriesService::CIUDADES_SUFFIX_PAGOS, desde: desde, hasta: hasta, filtro: filtro)
      k     = ch.query(kpis_sql,  timeout: 300).first || {}
      trend = ch.query(trend_sql, timeout: 300)
      duo   = ch.query(duo_sql,   timeout: 300)
      cd    = ch.query(cd_sql,    timeout: 300)
      label = tipo == :promo ? "PromoCode" : "Tarjeta Crédito"
      ExcelExportService.build("Picap_Pagos_#{tipo}") do |x|
        x.add_sheet("Resumen") do |s|
          s.banner("Pagos #{label} — Resumen", "Período: #{desde} → #{hasta}", 4)
          s.kpi_section("KPIs", [
            ["Total servicios",         k["total"].to_i],
            ["OK (driver cobró)",       k["ok"].to_i],
            ["Mala práctica",           k["mala_practica"].to_i],
            ["Fraude",                  k["fraude"].to_i],
            ["Monto Mala práctica COP", k["monto_mp"].to_i],
            ["Monto Fraude COP",        k["monto_fraude"].to_i],
            ["Monto total COP",         k["monto_total"].to_i],
          ], ncols: 2)
          s.finalize
        end

        x.add_sheet("Tendencia diaria") do |s|
          s.banner("Tendencia diaria — #{label}", desde + " → " + hasta, 4)
          s.headers(["Fecha", "OK", "Mala práctica", "Fraude"])
          trend.each do |r|
            s.data_row([r["fecha"].to_s[0, 10], r["ok"].to_i, r["mala_practica"].to_i, r["fraude"].to_i],
                       right_align: [2, 3, 4])
          end
          s.finalize(freeze_row: 4)
        end

        x.add_sheet("Top Ciudades") do |s|
          s.banner("Top ciudades — #{label}", "Top 10 por servicios", 5)
          s.headers(["Ciudad", "País", "Total", "Mala práctica", "Fraude"])
          cd.each do |r|
            s.data_row([r["ciudad"].to_s, r["pais"].to_s, r["total"].to_i,
                        r["mala_practica"].to_i, r["fraude"].to_i],
                       right_align: [3, 4, 5])
          end
          s.finalize(freeze_row: 4)
        end

        x.add_sheet("Pares Driver+Pasajero") do |s|
          s.banner("Pares con ≥2 servicios sin pago — #{label}", "Top 20 sospechosos", 6)
          s.headers(["Driver ID", "Passenger ID", "Servicios", "Monto total", "N Fraude", "N MP"])
          duo.each do |r|
            s.data_row([r["driver_id"].to_s, r["passenger_id"].to_s, r["servicios"].to_i,
                        r["monto_total"].to_f.round(0), r["n_fraude"].to_i, r["n_mp"].to_i],
                       right_align: [3, 4, 5, 6])
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # GET /api/exportar/recaudos?desde=&hasta=&pais=&tipo=picash|ida_y_vuelta
    # Recaudos v2 — exporta detalle por booking. Si no se pasa `tipo`, genera 2 hojas
    # (Picash + Ida y Vuelta). Si se especifica, solo esa hoja.
    def recaudos
      desde, hasta = desde_param, hasta_param
      pais  = params[:pais].to_s.strip
      # v3.1: el param `tipo` se ignora — el export SIEMPRE devuelve el xlsx
      # completo con 3 hojas: Picash + Ida y Vuelta + Resumen Ejecutivo.
      # Antes filtrabamos por sub-tab activo, pero acordamos con DP que el
      # archivo descargado es el mismo que el enviado por email.

      esc = ->(v) { QueriesService.lit(v) }
      filtro_pais = pais.empty? ? "" : "AND b.g_country = '#{esc.(pais[0,2].upcase)}'"

      sql = QueriesService.format(
        QueriesService::Q_RECAUDOS_DETALLE,
        desde: desde, hasta: hasta,
        filtro_pais: filtro_pais,
        limit_filas: 20_000,
      )
      rows = ch.query(sql, timeout: 300)

      # Regla de deuda: saldo Picash del piloto a la FECHA DE CORTE (día 5 del
      # mes siguiente), no al cierre del período. Ver RecaudosDeudaService.
      RecaudosDeudaService.enriquecer!(ch, rows, desde, hasta)

      picash_rows     = rows.select { |r| r["tipo_deuda"].to_s == "PICASH" }
      idayvuelta_rows = rows.select { |r| r["tipo_deuda"].to_s == "IDA Y VUELTA" }
      sheets = [["Recaudos Picash", picash_rows], ["Recaudos Ida y Vuelta", idayvuelta_rows]]

      # Recuperación del mes anterior para el resumen ejecutivo: bookings que
      # quedaron en deuda al vencer SU plazo (el 5 del mes siguiente a ESE mes)
      # y que el piloto ya saldó a día de hoy. La lógica pura vive en
      # RecaudosResumenHelpers; acá hacemos el wiring con CH.
      recuperacion_data = cargar_recuperacion_mes_anterior(desde, hasta, filtro_pais)

      xlsx = ExcelExportService.build("Picap_Recaudos") do |x|
        # v3.6: hojas detalle INLINE (igual que Evasión/Bloqueos/etc.).
        # Antes pasábamos por RecaudosResumenHelpers.render_detalle_sheet pero
        # ese wrapping rompía la aplicación de estilos en caxlsx — aunque el
        # código se ejecutaba, los styles no se vinculaban a las celdas.
        # Patrón confirmado funcionando en Evasión (commit 9fe9ffa).
        sheets.each do |(sheet_name, sheet_rows)|
          x.add_sheet(sheet_name) do |s|
            s.banner(sheet_name,
                     "v3.6 · Período: #{desde} → #{hasta}  ·  Registros: #{sheet_rows.size}", 16)
            s.headers(RecaudosResumenHelpers.detalle_headers(hasta))
            sheet_rows.each do |r|
              s.data_row(RecaudosResumenHelpers.detalle_row(r),
                         money_cols: RecaudosResumenHelpers::DETALLE_MONEY_COLS)
            end
            s.finalize(freeze_row: 4)
          end
        end

        # Hoja final: Resumen Ejecutivo (estilo Pibox) INLINE.
        # v3.7: Replicado exacto del diseño del archivo de muestra del usuario
        # (Picap_Recaudos_2026-05-22.xlsx). Color morado #7030A0, formato
        # COP regional, headers blancos sobre morado, fila Total general en
        # morado pleno con texto blanco. Inline para evitar el wrapping
        # problemático que rompía los styles en v3.5 y anteriores.
        x.add_sheet("Resumen Ejecutivo", tab_color: ExcelExportService::PIBOX_PURPLE) do |s|
          ws = s.ws

          # Anchos de columnas (matchea el archivo del usuario)
          ws.column_widths(10, 17, 22, 20, 12, 10)

          # Filas 1-3: reservadas para el logo (se agrega al final)
          3.times { ws.add_row([]) }

          # Fila 4: banner morado con título centrado, mergeado A4:F4
          rs_corte = RecaudosDeudaService.corte_label(hasta)
          banner_row = ws.add_row(["INFORME DE PÉRDIDAS EN LOS RECAUDOS", nil, nil, nil, nil, nil], height: 28)
          banner_row.cells.each { |c| c.style = s.s_pibox_banner }
          ws.merge_cells "A4:F4"

          # Fila 5: criterio con el que se juzgó la deuda (para que quien lea el
          # archivo sepa a qué fecha se miró el saldo del piloto).
          nota = ws.add_row([nil,
            "Se pierde el recaudo sólo si la billetera del piloto nunca volvió a cero entre el cobro y el #{rs_corte}" \
            " · y se pierde lo que arrastra en rojo, no el recaudo entero",
            nil, nil, nil, nil], height: 18)
          nota.cells[1].style = s.s_pibox_nota if s.respond_to?(:s_pibox_nota)
          ws.merge_cells "B5:F5"

          # ── Calcular datos ──────────────────────────────────────────────
          rs             = RecaudosResumenHelpers.calcular_resumen(rows, desde, hasta, recuperacion_data)
          mes_actual_lbl = rs[:mes_label]
          mes_ant_lbl    = rs[:mes_anterior_label]
          total_recaudo  = rs[:total_recaudo]
          perdidas       = rs[:perdidas]
          pct_perdidas   = rs[:pct_perdidas]
          total_neto     = rs[:total_neto]
          pendientes_por_cia = rs[:por_compania]
          total_pendientes   = rs[:total_pendientes]

          # ── Tabla 1: PERÍODO | RECAUDO | PERDIDAS | % PERDIDAS ─────────
          hdr1 = ws.add_row([nil, "PERÍODO", "RECAUDO", "PERDIDAS", "% PERDIDAS"], height: 24)
          [1, 2, 3, 4].each { |i| hdr1.cells[i].style = s.s_pibox_header }

          data1 = ws.add_row([nil, mes_actual_lbl, total_recaudo, -perdidas, pct_perdidas], height: 22)
          data1.cells[1].style = s.s_pibox_cell
          data1.cells[2].style = s.s_pibox_cell_cop
          data1.cells[3].style = s.s_pibox_cell_cop
          data1.cells[4].style = s.s_pibox_cell_pct

          ws.add_row([])  # separador

          # ── Tabla 2: PERDIDA [MES] | RECUPERACIÓN [MES ANT] | TOTAL ──────
          hdr2 = ws.add_row([nil, "PERDIDA #{mes_actual_lbl}", "RECUPERACIÓN #{mes_ant_lbl}", "TOTAL PERDIDAS"], height: 24)
          [1, 2, 3].each { |i| hdr2.cells[i].style = s.s_pibox_header }

          data2 = ws.add_row([nil, -perdidas, rs[:recuperacion], total_neto], height: 22)
          data2.cells[1].style = s.s_pibox_cell_cop
          data2.cells[2].style = s.s_pibox_cell_cop
          data2.cells[3].style = s.s_pibox_cell_cop

          # v3.3.200: aviso de recaudos invertidos (ya incluidos en PERDIDAS).
          if rs[:perdidas_error_reporte].to_f > RecaudosDeudaService::EPSILON
            aviso = ws.add_row([nil,
              "Incluye COP #{rs[:perdidas_error_reporte].round.to_s.reverse.scan(/\d{1,3}/).join('.').reverse} por error de reporte " \
              "(#{rs[:bookings_error_reporte]} booking(s) con el recaudo invertido: se le abonó al piloto y se le descontó al comercio). " \
              "Sale del informe cuando se ajuste.",
              nil, nil, nil, nil], height: 30)
            aviso.cells[1].style = s.s_pibox_nota if s.respond_to?(:s_pibox_nota)
            ws.merge_cells "B#{aviso.row_index + 1}:F#{aviso.row_index + 1}"
          end

          ws.add_row([])  # separador

          # ── Tabla 3: pivot por compañía + Total general ─────────────────
          hdr3 = ws.add_row([nil, "COMPAÑÍA", "Ciudad", "Suma de PENDIENTE", "PORCENTAJE"], height: 24)
          [1, 2, 3, 4].each { |i| hdr3.cells[i].style = s.s_pibox_header }

          if pendientes_por_cia.any?
            pendientes_por_cia.each do |h|
              pct = total_pendientes != 0 ? (h[:pendiente] / total_pendientes) : 0.0
              dr = ws.add_row([nil, h[:comercio], h[:ciudad], h[:pendiente], pct], height: 22)
              dr.cells[1].style = s.s_pibox_cell
              dr.cells[2].style = s.s_pibox_cell
              dr.cells[3].style = s.s_pibox_cell_cop
              dr.cells[4].style = s.s_pibox_cell_pct
            end
          else
            dr = ws.add_row([nil, "— Sin pendientes —", "", 0, 0], height: 22)
            dr.cells[1].style = s.s_pibox_cell
            dr.cells[2].style = s.s_pibox_cell
            dr.cells[3].style = s.s_pibox_cell_cop
            dr.cells[4].style = s.s_pibox_cell_pct
          end

          # Fila Total general (morado pleno + texto blanco)
          tot = ws.add_row([nil, "Total general", "", total_pendientes, total_pendientes != 0 ? 1.0 : 0.0], height: 22)
          tot.cells[1].style = s.s_pibox_total
          tot.cells[2].style = s.s_pibox_total
          tot.cells[3].style = s.s_pibox_total_cop
          tot.cells[4].style = s.s_pibox_total_pct

          ws.sheet_view.show_grid_lines = false

          # Logo Pibox al final (sobre las 3 filas reservadas arriba)
          logo_path = Rails.root.join("public/images/pibox_logo.png").to_s
          if File.exist?(logo_path)
            ws.add_image(image_src: logo_path) do |i|
              i.width  = 140
              i.height = 56
              i.start_at(1, 0)  # col B (col 1, 0-indexed), row 1 (0-indexed)
            end
          end
        end
      end

      send_xlsx(xlsx)
    rescue => e
      handle_error(e, "recaudos")
    end

    # GET /api/exportar/moviired?desde=&hasta=&ref=&user=
    # Devuelve CSV (no Excel — es el formato regulatorio que pidió MoviiRed).
    # Acceso restringido a admin/monitoreo/financiero (validación inline ya que
    # este controller no tiene before_action de rol globalmente).
    def moviired
      unless Api::MoviiredController::ROLES_PERMITIDOS.include?(current_rol.to_s)
        return render(json: {
          ok: false,
          error: "Acceso restringido — solo roles: #{Api::MoviiredController::ROLES_PERMITIDOS.join(', ')}",
        }, status: :forbidden)
      end

      desde = desde_param
      hasta = hasta_param
      ref   = params[:ref].to_s.strip
      user  = params[:user].to_s.strip

      esc = ->(v) { QueriesService.lit(v) }
      filtro_ref  = ref.length  >= 3 ? "AND e.id_tx ILIKE '%#{esc.(ref)}%'"    : ""
      filtro_user = user.length >= 3 ? "AND e.id_user ILIKE '%#{esc.(user)}%'" : ""

      sql = QueriesService.format(
        QueriesService::Q_MOVIIRED,
        desde: desde, hasta: hasta,
        filtro_ref: filtro_ref,
        filtro_user: filtro_user,
        limit_filas: 50_000,
      )
      rows = ch.query(sql, timeout: 300)

      require "csv"
      # v3.10: CSV con las 8 columnas regulatorias que pidió el equipo MoviiRed.
      # v3.11: separador ';' (punto y coma) — Excel en es-CO usa ';' por
      # default, con ',' todo el CSV cae en una sola columna. VALOR TX como
      # entero (sin decimales).
      csv_str = CSV.generate(col_sep: ";", force_quotes: true) do |csv|
        csv << [
          "CODIGO_SERVICE_TYPE", "FECHA_HORA", "NUMERO MOVIIRED", "VALOR TX",
          "NUMERO REFERENCIA TRANSACCION", "NUMERO TX MAHINDRA",
          "DANE", "CODIGO PUNTO",
        ]
        rows.each do |r|
          csv << [
            r["codigo_service_type"].to_s,
            r["fecha_hora"].to_s,
            r["numero_moviired"].to_s,
            r["valor_tx"].to_f.round,  # entero, sin decimales
            r["numero_referencia_transaccion"].to_s,
            r["numero_tx_mahindra"].to_s,
            r["dane"].to_s,
            r["codigo_punto"].to_s,
          ]
        end
      end

      ts       = Time.now.strftime("%Y%m%d_%H%M%S")
      filename = "Picap_MoviiRed_#{desde}_#{hasta}_#{ts}.csv"
      send_data csv_str, filename: filename, type: "text/csv; charset=utf-8",
                disposition: "attachment"
    rescue => e
      handle_error(e, "moviired")
    end

    # GET /api/exportar/dispersiones?desde=&hasta=&company=&tipo=
    # Devuelve Excel con 2 hojas (BD Dispersiones + TD Dispersiones pivot).
    # Acceso restringido a admin/monitoreo/financiero.
    def dispersiones
      unless Api::DispersionesController::ROLES_PERMITIDOS.include?(current_rol.to_s)
        return render(json: {
          ok: false,
          error: "Acceso restringido — solo roles: #{Api::DispersionesController::ROLES_PERMITIDOS.join(', ')}",
        }, status: :forbidden)
      end
      send_xlsx(self.class.build_dispersiones_xlsx(
        desde_param, hasta_param, ch,
        company: params[:company].to_s.strip,
        tipo:    params[:tipo].to_s.strip,
      ))
    rescue => e
      handle_error(e, "dispersiones")
    end

    # Builder centralizado del xlsx de Dispersiones. Recibe `ch` como
    # dependencia para reuso desde DispersionesController#enviar_email.
    #
    # Estructura del libro (espejada al Excel de referencia del cliente):
    #   Hoja 1 "BD Dispersiones" — datos crudos, 1 fila por tx.
    #     Columnas: id_Tx, Fecha_Tx, Valor, Tipo_Tx, Company Id, Company Name, Tipo Dispersion
    #   Hoja 2 "TD Dispersiones" — pivot agrupado por (Company Name, Tipo Dispersion).
    #     Columnas: Company Name, Tipo Dispersion, Valor (sum)
    #     + fila Total general al final.
    def self.build_dispersiones_xlsx(desde, hasta, ch, company: "", tipo: "")
      rows = ch.query(QueriesService.format(QueriesService::Q_DISPERSIONES,
                                             fecha_desde: desde, fecha_hasta: hasta), timeout: 300)
      # Filtros opcionales en memoria
      unless company.empty?
        c_low = company.downcase
        rows = rows.select { |r| r["company_name"].to_s.downcase.include?(c_low) }
      end
      unless tipo.empty?
        t_low = tipo.downcase
        rows = rows.select { |r| r["tipo_dispersion"].to_s.downcase.include?(t_low) }
      end

      ExcelExportService.build("Picap_Dispersiones") do |x|
        # ── Hoja 1: BD Dispersiones (raw data) ────────────────────────────
        x.add_sheet("BD Dispersiones") do |s|
          s.banner("Base de Datos · Dispersiones",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{rows.size}", 7)
          headers = ["id_Tx", "Fecha_Tx", "Valor", "Tipo_Tx", "Company Id", "Company Name", "Tipo Dispersion"]
          s.headers(headers)
          rows.each do |r|
            s.data_row([
              r["id_tx"].to_s,
              r["fecha_tx"].to_s,
              r["valor"].to_f.round(2),
              r["tipo_tx"].to_s,
              r["company_id"].to_s,
              r["company_name"].to_s,
              r["tipo_dispersion"].to_s,
            ], right_align: [3])
          end
          s.finalize(freeze_row: 4)
        end

        # ── Hoja 2: TD Dispersiones (pivot) ───────────────────────────────
        x.add_sheet("TD Dispersiones") do |s|
          s.banner("Tabla Dinámica · Dispersiones",
                   "Período: #{desde} → #{hasta}  ·  Total agrupado por Company × Tipo", 3)
          s.headers(["Company Name", "Tipo Dispersion", "Valor"])
          # Group rows by (company_name, tipo_dispersion), sum valor
          pivot = rows.group_by { |r| [r["company_name"].to_s, r["tipo_dispersion"].to_s] }
                      .map { |(cname, ttipo), grp| [cname, ttipo, grp.sum { |g| g["valor"].to_f }.round(2)] }
                      .sort_by { |row| [row[0].downcase, row[1]] }
          pivot.each do |row|
            s.data_row(row, right_align: [3])
          end
          # Total general
          total = pivot.sum { |row| row[2].to_f }.round(2)
          s.data_row(["Total general", "", total], right_align: [3])
          s.finalize(freeze_row: 4)
        end
      end
    end

    # GET /api/exportar/bonos_ayuda?desde=&hasta=&wallet_type=&pais=&q=
    # v3.3.23: Bonos de Ayuda Voluntaria. Acceso restringido a
    # admin/monitoreo/financiero.
    def bonos_ayuda
      unless Api::BonosAyudaVoluntariaController::ROLES_PERMITIDOS.include?(current_rol.to_s)
        return render(json: {
          ok: false,
          error: "Acceso restringido — solo roles: #{Api::BonosAyudaVoluntariaController::ROLES_PERMITIDOS.join(', ')}",
        }, status: :forbidden)
      end
      send_xlsx(self.class.build_bonos_ayuda_xlsx(
        desde_param, hasta_param, ch,
        wallet_type: params[:wallet_type].to_s.strip,
        pais:        params[:pais].to_s.strip,
        q:           params[:q].to_s.strip,
      ))
    rescue => e
      handle_error(e, "bonos_ayuda")
    end

    # GET /api/exportar/reporte_ops_cv?desde=&hasta=&estado=&next_day=&ciudad=&relanzado=si|no
    # Devuelve Excel con 1 hoja "Data" (37 columnas — espejo del archivo
    # de referencia del cliente). Acceso restringido a admin/monitoreo/financiero.
    def reporte_ops_cv
      unless Api::ReporteOpsCvController::ROLES_PERMITIDOS.include?(current_rol.to_s)
        return render(json: {
          ok: false,
          error: "Acceso restringido — solo roles: #{Api::ReporteOpsCvController::ROLES_PERMITIDOS.join(', ')}",
        }, status: :forbidden)
      end
      # v3.3.122: formato=cliente → hoja "Data Cliente" (38 columnas con los
      # encabezados de Cruz Verde). Sin el parámetro sigue saliendo la interna.
      builder = params[:formato].to_s.strip == "cliente" ? :build_reporte_ops_cv_cliente_xlsx
                                                         : :build_reporte_ops_cv_xlsx
      send_xlsx(self.class.public_send(
        builder,
        desde_param, hasta_param, ch,
        estado:    params[:estado].to_s.strip,
        next_day:  params[:next_day].to_s.strip,
        ciudad:    params[:ciudad].to_s.strip,
        relanzado: params[:relanzado].to_s.strip,
      ))
    rescue => e
      handle_error(e, "reporte_ops_cv")
    end

    # v3.3.23: Bonos de Ayuda Voluntaria — xlsx con 2 hojas (Masivo + Corporativo)
    # + columna Coherencia que marca filas inconsistentes (alerta).
    def self.build_bonos_ayuda_xlsx(desde, hasta, ch, wallet_type: "", pais: "", q: "", preloaded_rows: nil)
      if preloaded_rows
        rows = preloaded_rows
      else
        sql = QueriesService.format(QueriesService::Q_BONOS_AYUDA_VOLUNTARIA,
                                     fecha_desde: desde, fecha_hasta: hasta)
        raw = ch.query(sql, timeout: 300)
        rows = raw.map { |r|
          company_id   = r["company_id"].to_s.strip
          wallet       = r["wallet_type"].to_s
          tiene_company = !company_id.empty?
          es_corp      = wallet == "corporativo pibox"
          coherente    = (tiene_company && es_corp) || (!tiene_company && !es_corp)
          {
            "id_transaccion" => r["id_transaccion"].to_s,
            "id_passenger"   => r["id_passenger"].to_s,
            "fecha"          => r["fecha"].to_s,
            "company_id"     => company_id,
            "company_name"   => r["company_name"].to_s,
            "type_cd"        => r["type_cd"].to_s,
            "tipo_tx"        => r["tipo_tx"].to_s,
            "monto_cop"      => r["monto_cop"].to_f.round(2),
            "descripcion"    => r["descripcion"].to_s,
            "wallet_type"    => wallet,
            "daviplata_response" => r["daviplata_response"].to_s,
            "pais"           => r["pais"].to_s,
            "from_trump"     => r["from_trump"].to_s,
            "reverted_to_id" => r["reverted_to_id"].to_s,
            "custom_message" => r["custom_message"].to_s,
            "coherente"      => coherente,
          }
        }
        # Filtros opcionales (sólo se usan cuando NO viene preloaded_rows)
        rows = rows.select { |r| r["wallet_type"] == wallet_type } unless wallet_type.to_s.empty?
        rows = rows.select { |r| r["pais"].to_s.upcase == pais.to_s.upcase } unless pais.to_s.empty?
        unless q.to_s.empty?
          q_low = q.downcase
          rows = rows.select { |r|
            r["id_passenger"].to_s.downcase.include?(q_low) ||
            r["company_id"].to_s.downcase.include?(q_low) ||
            r["company_name"].to_s.downcase.include?(q_low) ||
            r["id_transaccion"].to_s.downcase.include?(q_low)
          }
        end
      end

      filas_masivo      = rows.select { |r| r["company_id"].to_s.strip.empty? }
      filas_corporativo = rows.reject { |r| r["company_id"].to_s.strip.empty? }
      total_monto = rows.sum { |r| r["monto_cop"].to_f }
      n_inconsist = rows.count { |r| !r["coherente"] }

      # ── Pivote por wallet_type para la hoja Resumen ──
      # Agrupa los bonos por tipo de wallet (corporativo pibox / masivo picap /
      # masivo pibox / etc.) y suma los montos. Reemplaza el bloque de KPIs
      # ejecutivos por una tabla limpia tipo Excel pivote (matching la
      # plantilla validada por el usuario).
      pivot_wallet = rows
        .group_by { |r| r["wallet_type"].to_s.strip }
        .transform_values { |rs| rs.sum { |r| r["monto_cop"].to_f } }
        .reject { |k, _| k.empty? }
        .sort_by { |_, v| -v }
        .to_h

      # Etiqueta de período tipo "abril 2026" / "mayo 2026" (mes del 'desde')
      meses_es = %w[enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre]
      mes_label = begin
        d = Date.parse(desde.to_s)
        "#{meses_es[d.month - 1]} #{d.year}"
      rescue
        "#{desde} → #{hasta}"
      end

      ExcelExportService.build("Picap_Bonos_Ayuda_Voluntaria") do |x|
        # Hoja Resumen — diseño tabla pivote por wallet_type.
        # Reemplaza la versión vieja (KPI grid) por la tabla compacta validada
        # por el usuario en su plantilla manual.
        x.add_sheet("Resumen") do |s|
          s.banner("Bonos de ayuda voluntaria", mes_label, 2)
          s.blank_rows(1)
          s.report_table_with_total(
            ["wallet_type", "Amount"],
            pivot_wallet.map { |w, amt| [w, amt.to_i] },
            total_row: ["Total general", total_monto.to_i],
            value_styles: [:text, :money],
            total_styles: [:total, :total_money],
          )
          s.finalize
        end

        # Hoja Masivo
        x.add_sheet("Masivo") do |s|
          s.banner("Bonos Masivos (sin company)",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{filas_masivo.size}", 11)
          s.headers([
            "ID Transacción", "ID Pasajero", "Fecha", "Type CD", "Tipo Tx",
            "Monto COP", "Descripción", "Wallet Type", "País",
            "Daviplata Resp.", "Coherencia",
          ])
          filas_masivo.each do |r|
            s.data_row([
              r["id_transaccion"], r["id_passenger"], r["fecha"],
              r["type_cd"], r["tipo_tx"], r["monto_cop"], r["descripcion"],
              r["wallet_type"], r["pais"], r["daviplata_response"],
              r["coherente"] ? "✓ OK" : "⚠️ ALERTA",
            ], right_align: [6])
          end
          s.finalize(freeze_row: 4)
        end

        # Hoja Corporativo
        x.add_sheet("Corporativo") do |s|
          s.banner("Bonos Corporativos (con company)",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{filas_corporativo.size}", 11)
          s.headers([
            "ID Transacción", "ID Pasajero", "Fecha", "Company ID", "Company Name",
            "Type CD", "Tipo Tx", "Monto COP", "Descripción",
            "Wallet Type", "Coherencia",
          ])
          filas_corporativo.each do |r|
            s.data_row([
              r["id_transaccion"], r["id_passenger"], r["fecha"],
              r["company_id"], r["company_name"], r["type_cd"], r["tipo_tx"],
              r["monto_cop"], r["descripcion"], r["wallet_type"],
              r["coherente"] ? "✓ OK" : "⚠️ ALERTA",
            ], right_align: [8])
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # Builder centralizado del xlsx de Reporte OPS CV. 1 hoja "Data" con
    # las 37 columnas exactas que pidió el cliente (espejo del Excel original).
    # Reusado desde ReporteOpsCvController#enviar_email.
    def self.build_reporte_ops_cv_xlsx(desde, hasta, ch, estado: "", next_day: "", ciudad: "", relanzado: "", preloaded_rows: nil)
      # v3.3.12: si el caller ya cargó las filas (p.ej. enviar_email), las
      # reusamos para evitar doble ejecución de la query (que tarda ~2m).
      if preloaded_rows
        rows = preloaded_rows
      else
        # v3.3.120: carga en 2 fases (mismo helper que el load del controller).
        # v3.3.157: filtros en ReporteOpsCvFiltros, los mismos de la tabla.
        rows = ReporteOpsCvFiltros.aplicar(
          QueriesService.cargar_reporte_ops_cv(ch, desde, hasta),
          estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado,
        )
      end

      headers = %w[
        Id_Servicio iniciado asignado llego_al_origen salio_de_origen
        llego_donde_el_cliente id_paquete fecha_entrega_paquete descripcion
        fecha_devolucion_paquete fecha_cancelacion_paquete fecha_paquete_no_recibido
        estado programado tipo_servicio finalizado_fallido finalizo_servicio
        num_orden nombre_usuario nombre_empresa id_piloto nombre_piloto
        ciudad localidad_origen localidad_destino direccion_origen direccion_de_destino
        parada_de_regreso nombre_cliente Razon_de_la_no_Entrega duracion_espera
        duracion_servicio_copy min_tiempo_de_relanzamiento_min min_tiempo_de_servicio
        latitud longitud sede costo_servicio distancia_km
        llegada_a_origen_min orden_parada valor_declarado
      ].freeze

      ExcelExportService.build("Picap_Reporte_OPS_CV") do |x|
        x.add_sheet("Data") do |s|
          s.banner("Reporte Operaciones CV — Cruz Verde Pibox",
                   "Período: #{desde} → #{hasta}  ·  Registros: #{rows.size}", 37)
          s.headers(headers)
          rows.each do |r|
            s.data_row([
              r["uuid_booking"].to_s,
              r["iniciado"].to_s,
              r["asignado"].to_s,
              r["llego_al_origen"].to_s,
              r["salio_de_origen"].to_s,
              r["llego_donde_el_cliente"].to_s,
              r["id_paquete"].to_s,
              r["fecha_entrega_paquete"].to_s,
              r["descripcion"].to_s,
              r["fecha_devolucion_paquete"].to_s,
              r["fecha_cancelacion_paquete"].to_s,
              r["fecha_paquete_no_recibido"].to_s,
              r["estado"].to_s,
              r["programado"].to_s,
              r["next_day"].to_s,
              r["finalizado_fallido"].to_s,
              r["finalizo_servicio"].to_s,
              r["num_orden"].to_s,
              r["nombre_usuario"].to_s,
              r["nombre_empresa"].to_s,
              r["id_piloto"].to_s,
              r["nombre_piloto"].to_s,
              r["ciudad"].to_s,
              r["localidad_origen"].to_s,
              r["localidad_destino"].to_s,
              r["direccion_origen"].to_s,
              r["direccion_de_destino"].to_s,
              r["parada_de_regreso"].to_s,
              r["nombre_cliente"].to_s,
              r["razon_no_entrega"].to_s,   # v3.3.123: reemplaza a telefono_cliente
              r["duracion_espera"].to_i,
              r["duracion_servicio_copy"].to_i,
              r["min_tiempo_de_relanzamiento_min"].to_f.round(2),
              r["min_tiempo_de_servicio"].to_f.round(2),
              r["latitud"].to_f.round(3),
              r["longitud"].to_f.round(3),
              r["sede"].to_s,
              r["costo_servicio"].to_f.round(2),
              r["distancia_km"].to_f.round(2),
              r["llegada_a_origen_min"].to_f.round(2),
              r["orden_parada"].to_i,
              r["valor_declarado"].to_f.round(2),
            ], right_align: [31, 32, 33, 34, 38, 39, 40, 41])
          end
          s.finalize(freeze_row: 4)
        end
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # v3.3.122: Builder del xlsx "Data Cliente" — el archivo que se le entrega
    # a Cruz Verde. Es la MISMA data que "Data Interna" (misma query, mismas
    # filas); solo cambia la selección y el nombre de las columnas:
    #
    #   · 38 columnas con los encabezados exactos del archivo de CV
    #     (PiboxSemanal.xlsx), en su mismo orden.
    #   · v3.3.156: + 8 columnas de relanzamiento (39-46) al final: cadena
    #     padre -> hijo, hueco entre el cierre del padre y la aceptación del
    #     hijo (min / texto / seg), cierre y estado del anterior, fuente e
    #     intentos previos. Ver cv_aristas en Q_REPORTE_OPS_CV.
    #   · Se agregan  : ID Parada, Recuento definido de UUID (siempre 1, es el
    #                   COUNTD por fila de su Tableau).
    #   · Se ocultan  : Nombre Empresa, ID/Nombre Piloto, Localidad Origen/
    #                   Destino y Sede (data interna que CV no recibe).
    #   · Estado y Descripcion usan la nomenclatura de CV (estado_cliente /
    #     descripcion_cliente): "Enrutado" para los status 200-202 y el motivo
    #     en inglés, vacío cuando no hubo problema.
    #
    # Validado contra PiboxSemanal.xlsx (abril 2026): 30.618 filas en ambos,
    # mismos paquetes y 0 diferencias en todas las columnas de texto y en
    # lat/lon, valor declarado, distancia y llegada a origen.
    # ──────────────────────────────────────────────────────────────────────
    CLIENTE_HEADERS = [
      "UUID", "ID Parada", "Iniciado", "Asignado", "Llegó al Origen",
      "Salió de Origen", "Llegó donde el Cliente", "ID Paquete",
      "Fecha entrega paquete", "Descripcion", "Fecha devolución paquete",
      "Fecha cancelación paquete", "Fecha paquete no recibido", "Estado",
      "Programado", "Next Day", "Finalizado Fallido", "Finalizó Servicio",
      "Num. Orden", "Nombre Usuario", "Ciudad", "Direccion Origen",
      "Direccion de Destino", "Parada de Regreso", "Nombre Cliente",
      "PCK_TELEFONO_CLIENTE", "Duración Espera", "Duración servicio (copy)",
      "Mín. Tiempo de relanzamiento (min)", "Mín. Tiempo de servicio",
      "Latitud", "Longitud", "Recuento definido de UUID", "Costo Servicio",
      "Distancia (Km)", "Llegada a origen (min)", "Orden Parada",
      "Valor Declarado",
      # v3.3.156: 8 columnas de relanzamiento AL FINAL, después de las 38 de
      # CV, para no mover ninguna posición del archivo que ellos ya cargan.
      "Relanzamiento", "Hueco relanzamiento (min)", "Hueco relanzamiento",
      "Hueco relanzamiento (seg)", "Cierre servicio anterior",
      "Estado servicio anterior", "Fuente cierre", "Intentos previos",
    ].freeze

    require "time"  # Time.parse para las celdas de fecha

    def self.build_reporte_ops_cv_cliente_xlsx(desde, hasta, ch, estado: "", next_day: "", ciudad: "", relanzado: "", preloaded_rows: nil)
      # v3.3.157: filtros en ReporteOpsCvFiltros, los mismos de la tabla.
      rows = preloaded_rows || ReporteOpsCvFiltros.aplicar(
        QueriesService.cargar_reporte_ops_cv(ch, desde, hasta),
        estado: estado, next_day: next_day, ciudad: ciudad, relanzado: relanzado,
      )

      # El archivo de CV trae 1/0, no true/false.
      flag = ->(v) { %w[true 1 SI si].include?(v.to_s) ? 1 : 0 }

      # v3.3.122: los timestamps van como FECHA real de Excel (no texto), igual
      # que en el archivo que CV maneja hoy — así pueden ordenar, filtrar por
      # rango y armar tablas dinámicas. Vacío / centinela epoch → celda vacía.
      fecha = lambda do |v|
        s = v.to_s.strip
        return "" if s.empty? || s.start_with?("1970-01-01", "1969-12-31")
        Time.parse(s)
      rescue ArgumentError
        s
      end

      # Precisión completa (sin redondear a 2 decimales) para que los valores
      # coincidan exactamente con los del archivo del cliente.
      num = ->(v) { v.to_f }

      # Teléfono en el formato del archivo del cliente: sin el '+' inicial.
      # Además, cuando `telefono_cliente` no viene de vw_dim_customers_pibox se
      # cae al fallback de `indications` y a veces arrastra texto de la
      # dirección ("36, Barrio ospina perez… TEL 315…"); esas celdas van vacías,
      # igual que en el archivo de CV.
      telefono = lambda do |v|
        s = v.to_s.strip.sub(/\A\+/, "")
        # 6-15 dígitos = rango E.164. Más largo que eso es basura del fallback
        # (p. ej. dos números pegados), no un teléfono.
        s.match?(/\A[\d\s\-()]{6,15}\z/) ? s : ""
      end

      # OJO: acá NO va el banner de 3 filas que sí lleva la hoja interna. El
      # archivo de CV arranca con los encabezados en la fila 1 y cualquier
      # carga automática del lado de ellos los espera ahí.
      ExcelExportService.build("Picap_Reporte_OPS_CV_Cliente") do |x|
        x.add_sheet("Data") do |s|
          s.headers(CLIENTE_HEADERS)
          rows.each do |r|
            s.data_row([
              r["uuid_booking"].to_s,
              r["id_parada"].to_s,
              fecha.(r["iniciado"]),
              fecha.(r["asignado"]),
              fecha.(r["llego_al_origen"]),
              fecha.(r["salio_de_origen"]),
              fecha.(r["llego_donde_el_cliente"]),
              r["id_paquete"].to_s,
              fecha.(r["fecha_entrega_paquete"]),
              # Descripcion / Estado en la nomenclatura del cliente, con
              # fallback a las internas por si la fila viene de un caché viejo.
              (r["descripcion_cliente"] || r["descripcion"]).to_s,
              fecha.(r["fecha_devolucion_paquete"]),
              fecha.(r["fecha_cancelacion_paquete"]),
              fecha.(r["fecha_paquete_no_recibido"]),
              (r["estado_cliente"].presence || r["estado"]).to_s,
              r["programado"].to_s,
              r["next_day"].to_s,
              r["finalizado_fallido"].to_s,
              fecha.(r["finalizo_servicio"]),
              r["num_orden"].to_s,
              r["nombre_usuario"].to_s,
              r["ciudad"].to_s,
              r["direccion_origen"].to_s,
              r["direccion_de_destino"].to_s,
              flag.(r["parada_de_regreso"]),
              r["nombre_cliente"].to_s,
              telefono.(r["telefono_cliente"]),
              r["duracion_espera"].to_i,
              r["duracion_servicio_copy"].to_i,
              num.(r["min_tiempo_de_relanzamiento_min"]),
              num.(r["min_tiempo_de_servicio"]),
              num.(r["latitud"]),
              num.(r["longitud"]),
              1,  # "Recuento definido de UUID": COUNTD por fila = siempre 1
              num.(r["costo_servicio"]),
              num.(r["distancia_km"]),
              num.(r["llegada_a_origen_min"]),
              r["orden_parada"].to_i,
              num.(r["valor_declarado"]),
              # v3.3.156: relanzamiento. Sin relanzamiento → celdas vacías
              # (no ceros): un hueco de 0 sería un dato, y acá no lo hay.
              r["relanzamiento"].to_s,
              r["hueco_relanzamiento_min"].nil? ? "" : r["hueco_relanzamiento_min"].to_i,
              r["hueco_relanzamiento_txt"].to_s,
              r["hueco_relanzamiento_seg"].nil? ? "" : r["hueco_relanzamiento_seg"].to_i,
              fecha.(r["cierre_servicio_anterior"]),
              r["estado_servicio_anterior"].to_s,
              r["fuente_cierre"].to_s,
              r["relanzamiento"].to_s.empty? ? "" : r["intentos_previos"].to_i,
            ],
            right_align: (27..38).to_a + [24, 40, 42, 46],
            # Fechas reales: Iniciado, Asignado, los 3 hitos del piloto, las 4
            # fechas de paquete, Finalizó Servicio y Cierre servicio anterior.
            date_cols: [3, 4, 5, 6, 7, 9, 11, 12, 13, 18, 43],
            # Texto forzado: IDs de Mongo, Num. Orden, teléfono y la cadena de
            # relanzamiento (si no, caxlsx los convierte en número y se pierde
            # el formato original).
            text_cols: [1, 2, 8, 19, 26, 39])
          end
          s.finalize(freeze_row: 2)
        end
      end
    end

    private

    # Recuperación del mes anterior: sus filas se juzgan con SU propia fecha de
    # corte (el 5 del mes siguiente a ESE mes) para saber cuánto se perdió, y
    # con el saldo de HOY para saber cuánto de eso ya se recuperó.
    # El cálculo puro vive en RecaudosResumenHelpers; acá sólo el wiring con CH.
    def cargar_recuperacion_mes_anterior(desde, hasta, filtro_pais)
      mes_ant_desde, mes_ant_hasta = RecaudosResumenHelpers.rango_mes_anterior(desde, hasta)
      sql = QueriesService.format(
        QueriesService::Q_RECAUDOS_DETALLE,
        desde: mes_ant_desde, hasta: mes_ant_hasta,
        filtro_pais: filtro_pais,
        limit_filas: 20_000,
      )
      ant_rows = ch.query(sql, timeout: 300)
      RecaudosDeudaService.enriquecer!(ch, ant_rows, mes_ant_desde, mes_ant_hasta)
      RecaudosResumenHelpers.calcular_recuperacion(ant_rows)
        .merge(periodo: "#{mes_ant_desde} → #{mes_ant_hasta}")
    rescue => e
      Rails.logger.warn("[ExportarController#cargar_recuperacion_mes_anterior] #{e.message}")
      { recuperacion: 0.0, bookings_recuperados: 0, total_perdidas_mes_ant: 0.0, periodo: "" }
    end

    # Sufijo para el detalle de evasión (similar a Q_KPIS pero columnas raw)
    DETALLE_SUFFIX_EVASION = <<~'SQL'
      SELECT
          creacion_servicio, booking_id, id_driver, name_driver,
          id_company, type_service, moneda, pais, ciudad,
          costo_estimado, minutos_entre_eventos,
          cancel_lon, cancel_lat, end_lon, end_lat,
          distancia_cancel_destino, nivel, comision_servicio,
          comision_mas_penalizacion
      FROM clasificado
      ORDER BY nivel DESC, creacion_servicio DESC
      LIMIT 5000
    SQL


    def handle_error(e, modulo)
      Rails.logger.error("[ExportarController##{modulo}] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end
  end
end
