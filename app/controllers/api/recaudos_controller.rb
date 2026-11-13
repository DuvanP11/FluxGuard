# app/controllers/api/recaudos_controller.rb
# Validación de Recaudos v2 — Split en Picash | Ida y Vuelta.
# Una fila por booking, con detalle de piloto, comercio, moneda, valor servicio,
# recaudos +/-, recaudo_neto, clasificación (DEBE/AL DIA/PAGADO DE MAS/SIN RECAUDO).
# `estado_real` corrige al booking usando el saldo Picash del piloto a la
# FECHA DE CORTE (día 5 del mes siguiente). La regla vive en
# RecaudosDeudaService — ver ahí el por qué.

module Api
  class RecaudosController < ApplicationController
    before_action :authenticate_user!

    # GET /api/recaudos?desde=&hasta=&pais=&company_id=&piloto_id=
    def index
      desde      = desde_param
      hasta      = hasta_param
      pais       = params[:pais].to_s.strip
      company_id = params[:company_id].to_s.strip
      piloto_id  = params[:piloto_id].to_s.strip

      rows = cargar_filas_enriquecidas(desde, hasta, pais)

      if company_id.length >= 4
        cid_low = company_id.downcase
        rows = rows.select { |r| r["company_id"].to_s.downcase.include?(cid_low) }
      end
      if piloto_id.length >= 4
        pid_low = piloto_id.downcase
        rows = rows.select { |r| r["driver_id"].to_s.downcase.include?(pid_low) }
      end

      picash     = rows.select { |r| r["tipo_deuda"] == "PICASH" }
      idayvuelta = rows.select { |r| r["tipo_deuda"] == "IDA Y VUELTA" }

      render json: limpiar({
        ok: true,
        desde: desde, hasta: hasta, pais: pais,
        fecha_corte:   RecaudosDeudaService.fecha_corte(hasta),
        corte_label:   RecaudosDeudaService.corte_label(hasta),
        corte_vencido: RecaudosDeudaService.corte_vencido?(hasta),
        picash:        { stats: calc_stats(picash),     filas: picash.first(5000) },
        ida_y_vuelta:  { stats: calc_stats(idayvuelta), filas: idayvuelta.first(5000) },
      })
    rescue => e
      Rails.logger.error("[RecaudosController] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/recaudos/resumen?desde=&hasta=&pais=
    # Las mismas 3 tablas del "Resumen Ejecutivo" del xlsx, para ver cómo va a
    # salir el informe ANTES de descargarlo.
    # Va en un endpoint aparte de #index (y no dentro de su JSON) porque para
    # la columna "RECUPERACIÓN <mes anterior>" hay que correr Q_RECAUDOS_DETALLE
    # una segunda vez sobre el mes anterior: eso duplica el costo en ClickHouse
    # y no vale la pena pagarlo en cada carga del módulo. El sub-tab lo pide
    # sólo cuando el usuario lo abre.
    def resumen
      desde = desde_param
      hasta = hasta_param
      pais  = params[:pais].to_s.strip

      rows  = cargar_filas_enriquecidas(desde, hasta, pais)
      recup = cargar_recuperacion_mes_anterior(desde, hasta, filtro_pais_sql(pais))

      render json: limpiar({
        ok:      true,
        resumen: RecaudosResumenHelpers.calcular_resumen(rows, desde, hasta, recup),
      })
    rescue => e
      Rails.logger.error("[RecaudosController#resumen] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # POST /api/recaudos/enviar_email
    # Body: { email, asunto?, mensaje?, desde, hasta, pais? }
    # v3 (May 2026): SIEMPRE manda ambos sub-tabs (Picash + Ida y Vuelta) +
    # Resumen Ejecutivo. El xlsx adjunto es idéntico al del export (3 hojas).
    # El HTML tiene 2 secciones de KPIs (una por sub-tab) usando la lógica
    # nueva (Sin Novedad / Con Diferencia).
    # El parámetro `tipo` legacy se ignora (compat hacia atrás).
    # v3.3.20: refactor a async + responde 202.
    # También soporta cc/bcc (antes solo tenía 'to').
    def enviar_email
      to_list  = BackgroundMailerHelper.parse_email_list(params[:email] || params[:to])
      cc_list  = BackgroundMailerHelper.parse_email_list(params[:cc])
      bcc_list = BackgroundMailerHelper.parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      desde    = desde_param
      hasta    = hasta_param
      pais     = params[:pais].to_s.strip
      usuario  = current_usuario.to_s

      if to_list.empty?
        return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request)
      end
      _vals, invalids = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      if invalids.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalids.join(', ')}" }, status: :bad_request)
      end

      BackgroundMailerHelper.run("Recaudos") do
        rows = cargar_filas_enriquecidas(desde, hasta, pais)

        picash_rows     = rows.select { |r| r["tipo_deuda"] == "PICASH" }
        idayvuelta_rows = rows.select { |r| r["tipo_deuda"] == "IDA Y VUELTA" }
        stats_picash    = calc_stats(picash_rows)
        stats_iv        = calc_stats(idayvuelta_rows)

        recuperacion_data = cargar_recuperacion_mes_anterior(desde, hasta, filtro_pais_sql(pais))
        xlsx = construir_xlsx_recaudos_full(picash_rows, idayvuelta_rows, rows, desde, hasta, recuperacion_data)
        filename = "Picap_Recaudos_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        subject_default = "Reporte Recaudos · #{desde} → #{hasta}"
        html = construir_html_email_v3(desde, hasta, stats_picash, stats_iv, mensaje, usuario)

        ResendMailerService.send_email(
          to:                  to_list,
          cc:                  cc_list,
          bcc:                 bcc_list,
          subject:             asunto.empty? ? subject_default : asunto,
          html:                html,
          attachment_bytes:    xlsx[:data],
          attachment_filename: filename,
        )
      end

      render json: {
        ok: true,
        queued: true,
        destinatarios: to_list,
        cc: cc_list,
        bcc: bcc_list,
        mensaje: "Reporte en proceso. El email con el Excel (3 hojas) llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[RecaudosController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    # Construye el xlsx COMPLETO: 3 hojas (Picash + Ida y Vuelta + Resumen
    # Ejecutivo). Mismo formato que el endpoint /api/exportar/recaudos.
    # v3.6: hojas detalle INLINE (igual que Evasión/Bloqueos/etc.) — antes
    # iban por RecaudosResumenHelpers.render_detalle_sheet pero ese wrapping
    # rompía los styles.
    def construir_xlsx_recaudos_full(picash_rows, idayvuelta_rows, all_rows, desde, hasta, recup)
      ExcelExportService.build("Picap_Recaudos") do |x|
        [["Recaudos Picash", picash_rows], ["Recaudos Ida y Vuelta", idayvuelta_rows]].each do |(sheet_name, sheet_rows)|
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
        # v3.7: Replicado exacto del diseño del archivo de muestra del usuario.
        x.add_sheet("Resumen Ejecutivo", tab_color: ExcelExportService::PIBOX_PURPLE) do |s|
          ws = s.ws
          ws.column_widths(10, 17, 22, 20, 12, 10)
          3.times { ws.add_row([]) }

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

          rs             = RecaudosResumenHelpers.calcular_resumen(all_rows, desde, hasta, recup)
          mes_actual_lbl = rs[:mes_label]
          mes_ant_lbl    = rs[:mes_anterior_label]
          total_recaudo  = rs[:total_recaudo]
          perdidas       = rs[:perdidas]
          pct_perdidas   = rs[:pct_perdidas]
          total_neto     = rs[:total_neto]
          pendientes_por_cia = rs[:por_compania]
          total_pendientes   = rs[:total_pendientes]

          # Tabla 1
          hdr1 = ws.add_row([nil, "PERÍODO", "RECAUDO", "PERDIDAS", "% PERDIDAS"], height: 24)
          [1, 2, 3, 4].each { |i| hdr1.cells[i].style = s.s_pibox_header }
          data1 = ws.add_row([nil, mes_actual_lbl, total_recaudo, -perdidas, pct_perdidas], height: 22)
          data1.cells[1].style = s.s_pibox_cell
          data1.cells[2].style = s.s_pibox_cell_cop
          data1.cells[3].style = s.s_pibox_cell_cop
          data1.cells[4].style = s.s_pibox_cell_pct
          ws.add_row([])

          # Tabla 2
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
          ws.add_row([])

          # Tabla 3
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

          tot = ws.add_row([nil, "Total general", "", total_pendientes, total_pendientes != 0 ? 1.0 : 0.0], height: 22)
          tot.cells[1].style = s.s_pibox_total
          tot.cells[2].style = s.s_pibox_total
          tot.cells[3].style = s.s_pibox_total_cop
          tot.cells[4].style = s.s_pibox_total_pct

          ws.sheet_view.show_grid_lines = false

          logo_path = Rails.root.join("public/images/pibox_logo.png").to_s
          if File.exist?(logo_path)
            ws.add_image(image_src: logo_path) do |i|
              i.width  = 140
              i.height = 56
              i.start_at(1, 0)
            end
          end
        end
      end
    end

    # Filtro de país para Q_RECAUDOS_DETALLE (la query lo interpola tal cual).
    def filtro_pais_sql(pais)
      p = pais.to_s.strip
      return "" if p.empty?
      "AND b.g_country = '#{QueriesService.lit(p[0, 2].upcase)}'"
    end

    # Corre Q_RECAUDOS_DETALLE del período y le aplica la regla de deuda
    # (saldo Picash a la fecha de corte → estado_real). Único punto de entrada:
    # lo usan #index, #resumen y #enviar_email, así que los tres ven lo mismo.
    def cargar_filas_enriquecidas(desde, hasta, pais)
      sql = QueriesService.format(
        QueriesService::Q_RECAUDOS_DETALLE,
        desde: desde, hasta: hasta,
        filtro_pais: filtro_pais_sql(pais),
        limit_filas: 20_000,
      )
      rows = ch.query(sql, timeout: 300).map { |r| normalizar(r) }
      RecaudosDeudaService.enriquecer!(ch, rows, desde, hasta)
    end

    # Recuperación del mes anterior: sus filas se juzgan con SU propia fecha de
    # corte (el 5 del mes siguiente a ESE mes) para saber cuánto se perdió, y
    # con el saldo de HOY para saber cuánto de eso ya se recuperó.
    def cargar_recuperacion_mes_anterior(desde, hasta, filtro_pais)
      mes_ant_desde, mes_ant_hasta = RecaudosResumenHelpers.rango_mes_anterior(desde, hasta)
      sql = QueriesService.format(
        QueriesService::Q_RECAUDOS_DETALLE,
        desde: mes_ant_desde, hasta: mes_ant_hasta,
        filtro_pais: filtro_pais,
        limit_filas: 20_000,
      )
      ant_rows = ch.query(sql, timeout: 300).map { |r| normalizar(r) }
      RecaudosDeudaService.enriquecer!(ch, ant_rows, mes_ant_desde, mes_ant_hasta)
      RecaudosResumenHelpers.calcular_recuperacion(ant_rows)
        .merge(periodo: "#{mes_ant_desde} → #{mes_ant_hasta}")
    rescue => e
      Rails.logger.warn("[RecaudosController#cargar_recuperacion_mes_anterior] #{e.message}")
      { recuperacion: 0.0, bookings_recuperados: 0, total_perdidas_mes_ant: 0.0, periodo: "" }
    end

    # Construye el cuerpo HTML del email v3 con 2 secciones (Picash + Ida y
    # Vuelta) usando las KPIs nuevas (Total / Con Diferencia / % / Sin Novedad
    # / % / Valor / Recaudado). Mismo styling Picap (#6B21A8).
    def construir_html_email_v3(desde, hasta, s_picash, s_iv, mensaje_usuario, usuario)
      corte_lbl = RecaudosDeudaService.corte_label(hasta)
      fmt_num = ->(n) { (n || 0).to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\1.').reverse }
      fmt_money = ->(n) {
        sign = (n || 0) < 0 ? "-" : ""
        "$ #{sign}#{(n || 0).abs.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\1.').reverse}"
      }
      msj_html = MensajeEmailService.bloque(mensaje_usuario)

      # Renderiza una sección de KPIs (5 cards arriba + 2 abajo) para un sub-tab.
      seccion = ->(titulo, emoji, s) do
        <<~HTML
          <h3 style="color:#6B21A8;margin:24px 0 12px;font-size:16px;border-bottom:2px solid #EDE9F5;padding-bottom:8px">
            #{emoji} #{titulo}
          </h3>
          <table cellpadding="0" cellspacing="6" border="0" width="100%" style="margin:0 -6px">
            <tr>
              <td style="background:#EDE9F5;border-top:3px solid #6B21A8;padding:12px;border-radius:6px;width:20%">
                <div style="font-size:22px;font-weight:700;color:#1F2937">#{fmt_num.(s[:total])}</div>
                <div style="font-size:10px;color:#6B7280;margin-top:4px">Total servicios</div>
              </td>
              <td style="background:#FEE2E2;border-top:3px solid #EF4444;padding:12px;border-radius:6px;width:20%">
                <div style="font-size:22px;font-weight:700;color:#991B1B">#{fmt_num.(s[:con_diferencia])}</div>
                <div style="font-size:10px;color:#7F1D1D;margin-top:4px">❌ Con Diferencia</div>
                <div style="font-size:11px;font-weight:600;color:#991B1B;margin-top:6px">#{fmt_money.(s[:v_con_diferencia])}</div>
              </td>
              <td style="background:#FEF2F2;border-top:3px solid #EF4444;padding:12px;border-radius:6px;width:20%">
                <div style="font-size:22px;font-weight:700;color:#991B1B">#{(s[:pct_con_diferencia] || 0).round(1)}%</div>
                <div style="font-size:10px;color:#7F1D1D;margin-top:4px">% Con Diferencia</div>
              </td>
              <td style="background:#DCFCE7;border-top:3px solid #22C55E;padding:12px;border-radius:6px;width:20%">
                <div style="font-size:22px;font-weight:700;color:#166534">#{fmt_num.(s[:sin_novedad])}</div>
                <div style="font-size:10px;color:#166534;margin-top:4px">✅ Sin Novedad</div>
              </td>
              <td style="background:#F0FDF4;border-top:3px solid #22C55E;padding:12px;border-radius:6px;width:20%">
                <div style="font-size:22px;font-weight:700;color:#166534">#{(s[:pct_sin_novedad] || 0).round(1)}%</div>
                <div style="font-size:10px;color:#166534;margin-top:4px">% Sin Novedad</div>
              </td>
            </tr>
          </table>
          <table cellpadding="12" cellspacing="6" border="0" width="100%" style="margin-top:6px">
            <tr>
              <td style="background:#FAFAFA;border:1px solid #E5E7EB;border-radius:6px;width:50%">
                <div style="font-size:11px;color:#6B7280">Valor total de servicios · #{s[:moneda]}</div>
                <div style="font-size:18px;font-weight:700;color:#6B21A8;margin-top:4px">#{fmt_money.(s[:v_servicios])}</div>
              </td>
              <td style="background:#FAFAFA;border:1px solid #E5E7EB;border-radius:6px;width:50%">
                <div style="font-size:11px;color:#6B7280">Total recaudado</div>
                <div style="font-size:18px;font-weight:700;color:#22C55E;margin-top:4px">#{fmt_money.(s[:v_recaudado])}</div>
              </td>
            </tr>
          </table>
        HTML
      end

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#F5F3FF;color:#1F2937;">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#F5F3FF;padding:20px 0">
            <tr><td align="center">
              <table cellpadding="0" cellspacing="0" border="0" width="720" style="background:#ffffff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
                <tr><td style="background:linear-gradient(90deg,#6B21A8 0%,#7C3AED 100%);padding:24px 28px;color:#ffffff">
                  <div style="font-size:22px;font-weight:700;letter-spacing:-0.5px">📊 Reporte de Recaudos</div>
                  <div style="font-size:13px;margin-top:6px;opacity:0.92">Período: #{desde} → #{hasta}</div>
                </td></tr>
                <tr><td style="padding:28px">
                  <p style="margin:0 0 12px;font-size:14px">Hola,</p>
                  <p style="margin:0 0 12px;font-size:14px;line-height:1.5">Te compartimos el reporte de recaudos del período indicado, dividido por <strong>Picash</strong> e <strong>Ida y Vuelta</strong>. El detalle completo y el resumen ejecutivo (con cálculo de recuperación del mes anterior y pivot por compañía) están en el archivo Excel adjunto.</p>
                  <p style="margin:0 0 12px;padding:10px 14px;background:#F5F3FF;border-left:4px solid #6B21A8;border-radius:4px;font-size:12px;line-height:1.5;color:#4C1D95">
                    <strong>Cómo se cuenta la deuda:</strong> un recaudo se da por perdido sólo si, entre que se le cobró al piloto y el
                    <strong>#{corte_lbl}</strong> (día 5 del mes siguiente, el plazo que tiene para saldar), su billetera Picash nunca volvió
                    a cero. Si ya nos pagó — aunque haya sido después de cerrar el mes — no cuenta como pérdida. Y lo que se pierde es lo que
                    arrastra en rojo, no el recaudo entero; si ese rojo no llega al 10% de lo que se le cobró en el mes, se asume que viene de
                    otro cargo y tampoco cuenta.
                  </p>
                  #{msj_html}
                  #{seccion.("Recaudos Picash", "💵", s_picash)}
                  #{seccion.("Recaudos Ida y Vuelta", "🔁", s_iv)}
                  <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 <strong>Adjunto:</strong> archivo Excel con 3 hojas — Recaudos Picash, Recaudos Ida y Vuelta, y Resumen Ejecutivo (pérdidas del mes, recuperación del mes anterior y pivot por compañía).</p>
                </td></tr>
                <tr><td style="background:#F9FAFB;padding:16px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                  Generado automáticamente · <strong style="color:#6B21A8">Picap Monitoreo</strong> · #{Time.now.strftime('%d/%m/%Y %H:%M')}<br>
                  Por: #{ERB::Util.h(usuario || 'sistema')}
                </td></tr>
              </table>
            </td></tr>
          </table>
        </body></html>
      HTML
    end

    def normalizar(r)
      {
        "driver_id"            => r["driver_id"].to_s,
        "booking_id"           => r["booking_id"].to_s,
        "company_id"           => r["company_id"].to_s,
        "nombre_piloto"        => r["nombre_piloto"].to_s,
        "comercio"             => r["comercio"].to_s,
        "fecha_servicio"       => r["fecha_servicio"].to_s[0, 19],
        "pais"                 => r["pais"].to_s,
        "ciudad"               => r["ciudad"].to_s,
        "moneda"               => r["moneda"].to_s,
        "valor_servicio"       => r["valor_servicio"].to_f.round(2),
        "total_positivo"       => r["total_positivo"].to_f.round(2),
        "total_negativo"       => r["total_negativo"].to_f.round(2),
        "recaudo_neto"         => r["recaudo_neto"].to_f.round(2),
        "n_recaudos"           => r["n_recaudos"].to_i,
        "n_recaudos_positivos" => r["n_recaudos_positivos"].to_i,
        "n_recaudos_negativos" => r["n_recaudos_negativos"].to_i,
        # Cuándo se le cobró el recaudo a la billetera: sin esto
        # RecaudosDeudaService no puede saber si el piloto lo saldó después.
        "cobrado_en"           => r["cobrado_en"].to_s[0, 19],
        "ida_y_vuelta"         => r["ida_y_vuelta"].to_s,
        "debe"                 => r["debe"].to_s,
        "tipo_deuda"           => r["tipo_deuda"].to_s,
      }
    end

    # Nuevas categorías (v3) basadas en estado_real:
    # - Sin Novedad   = estado_real ∈ {AL DIA, NO DEBE (saldado), PAGADO DE MAS}
    #                   → bookings sin problema, incluso si tienen diferencia positiva
    # - Con Diferencia = estado_real ∈ {DEBE, SIN RECAUDO}
    #                   → bookings con problema real (piloto debe y no saldó)
    # Mantengo los campos viejos (debe, al_dia, etc.) por compat con el email/export.
    SIN_NOVEDAD_STATES    = RecaudosDeudaService::SIN_NOVEDAD_STATES
    CON_DIFERENCIA_STATES = RecaudosDeudaService::CON_DIFERENCIA_STATES

    def calc_stats(rows)
      total          = rows.size
      n_debe         = rows.count { |r| r["debe"] == "DEBE" }
      n_demas        = rows.count { |r| r["debe"] == "PAGADO DE MAS" }
      n_al_dia       = rows.count { |r| r["debe"] == "AL DIA" }
      n_sin          = rows.count { |r| r["debe"] == "SIN RECAUDO" }
      # Estado real (considera balance picash del piloto)
      n_debe_real    = rows.count { |r| r["estado_real"] == "DEBE" }
      n_saldados     = rows.count { |r| r["estado_real"] == "NO DEBE (saldado)" }
      # v3: categorías Sin Novedad / Con Diferencia (basadas en estado_real)
      n_sin_novedad     = rows.count { |r| SIN_NOVEDAD_STATES.include?(r["estado_real"]) }
      n_con_diferencia  = rows.count { |r| CON_DIFERENCIA_STATES.include?(r["estado_real"]) }
      # Plata: la deuda IMPUTADA (la parte del rojo del piloto que le tocó a
      # este booking), no el recaudo completo. Ver RecaudosDeudaService.imputar!.
      v_con_diferencia  = rows.sum { |r| r["deuda_imputada"].to_f }

      v_deuda        = rows.select { |r| r["debe"] == "DEBE" }.sum { |r| r["recaudo_neto"].abs }
      v_deuda_real   = rows.sum { |r| r["deuda_imputada"].to_f }
      v_demas        = rows.select { |r| r["debe"] == "PAGADO DE MAS" }.sum { |r| r["recaudo_neto"] }
      v_recaudado    = rows.sum { |r| r["total_positivo"] }
      v_servicios    = rows.sum { |r| r["valor_servicio"] }
      moneda_top     = rows.group_by { |r| r["moneda"] }.max_by { |_, v| v.size }&.first || ""

      {
        total:               total,
        moneda:              moneda_top,
        # v3: campos nuevos
        sin_novedad:         n_sin_novedad,
        con_diferencia:      n_con_diferencia,
        v_con_diferencia:    v_con_diferencia.round(2),
        pct_sin_novedad:     total > 0 ? (n_sin_novedad.to_f    / total * 100).round(1) : 0,
        pct_con_diferencia:  total > 0 ? (n_con_diferencia.to_f / total * 100).round(1) : 0,
        # Campos legacy (siguen usándose en email, export, debug)
        debe:          n_debe,
        debe_real:     n_debe_real,
        saldados:      n_saldados,
        pagado_demas:  n_demas,
        al_dia:        n_al_dia,
        sin_recaudo:   n_sin,
        v_deuda:       v_deuda.round(2),
        v_deuda_real:  v_deuda_real.round(2),
        v_demas:       v_demas.round(2),
        v_recaudado:   v_recaudado.round(2),
        v_servicios:   v_servicios.round(2),
        pct_debe:      total > 0 ? (n_debe.to_f       / total * 100).round(1) : 0,
        pct_debe_real: total > 0 ? (n_debe_real.to_f  / total * 100).round(1) : 0,
        pct_al_dia:    total > 0 ? (n_al_dia.to_f     / total * 100).round(1) : 0,
        pct_demas:     total > 0 ? (n_demas.to_f      / total * 100).round(1) : 0,
        pct_sin:       total > 0 ? (n_sin.to_f        / total * 100).round(1) : 0,
      }
    end
  end
end
