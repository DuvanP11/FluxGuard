# app/controllers/api/regalos_pipro_controller.rb
# ════════════════════════════════════════════════════════════════════════
# CONTROL DE REGALOS PIPRO (sidebar) — query y reglas en RegalosPipro.
#
#   GET  /api/regalos_pipro/cargar        → filas + estadísticas
#   GET  /api/regalos_pipro/export        → informe gerencial (.xlsx)
#   POST /api/regalos_pipro/enviar_email  → el mismo informe adjunto (Resend)
#
# Params comunes: desde, hasta, base (regalo|compra|activacion; regalo por defecto), umbral (días del
# regalo, 7), moneda, ids (IDs de piloto/pasajero separados por coma; si
# vienen reemplazan al rango). export/enviar_email aceptan además ciudad,
# categoria (bien|mal) y estado para recortar el informe a lo filtrado.
#
# Roles: espeja 'sbg-regalos-pipro' en dashboard.js.
# ════════════════════════════════════════════════════════════════════════
module Api
  class RegalosPiproController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze

    def cargar
      cp    = consulta_params
      filas = RegalosPipro.consultar(**cp)
      render json: limpiar({
        ok: true, desde: desde_param, hasta: hasta_param,
        condiciones: cp[:cond], condiciones_def: RegalosPipro::CONDICIONES_DEF,
        resumen_condiciones: RegalosPipro.resumen_condiciones(cp[:cond]),
        filas: filas, total: filas.size,
        estadisticas: RegalosPipro.estadisticas(filas, cp[:cond]),
      })
    rescue QueriesService::ParametroInvalido => e
      error_param(e.message)
    rescue => e
      error_interno("cargar", e)
    end

    def export
      cp    = consulta_params
      loc   = filtros_locales
      filas = RegalosPipro.filtrar(RegalosPipro.consultar(**cp), **loc)
      send_xlsx(construir_excel(filas, cp, loc))
    rescue QueriesService::ParametroInvalido => e
      error_param(e.message)
    rescue => e
      error_interno("export", e)
    end

    def enviar_email
      to_list  = parse_email_list(params[:email] || params[:to])
      cc_list  = parse_email_list(params[:cc])
      bcc_list = parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      usuario  = current_usuario.to_s

      return error_param("Tenés que ingresar al menos un destinatario en 'Para'.") if to_list.empty?
      invalidos = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Email(s) inválido(s): #{invalidos.join(', ')}") if invalidos.any?

      # Se valida todo ANTES de encolar: el hilo no tiene a quién avisarle.
      cp  = consulta_params
      loc = filtros_locales

      BackgroundMailerHelper.run("RegalosPipro", usuario: usuario, destinatarios: to_list) do
        filas = RegalosPipro.filtrar(RegalosPipro.consultar(**cp), **loc)
        x = construir_excel(filas, cp, loc)
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Control de regalos PiPro #{periodo(cp)}" : asunto,
          html: construir_html_email(filas, cp, loc, mensaje, usuario),
          attachment_bytes: x[:data], attachment_filename: x[:filename],
        )
      end

      render json: {
        ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
        mensaje: "Informe en proceso. El email con el Excel llegará en unos minutos.",
      }, status: :accepted
    rescue QueriesService::ParametroInvalido => e
      error_param(e.message)
    rescue => e
      error_interno("enviar_email", e)
    end

    private

    def consulta_params
      base = QueriesService.opcion!(params[:base], RegalosPipro::BASES, campo: "base")
      ids  = params[:ids].to_s.downcase.split(/[\s,;]+/).reject(&:empty?).uniq
      malos = ids.reject { |i| i.match?(RegalosPipro::ID_RE) }
      raise QueriesService::ParametroInvalido, "ID(s) inválido(s): #{malos.first(5).join(', ')}" if malos.any?
      raise QueriesService::ParametroInvalido, "Máximo #{RegalosPipro::MAX_IDS} IDs por búsqueda" if ids.size > RegalosPipro::MAX_IDS

      cond = RegalosPipro.condiciones(params.permit(*RegalosPipro::CONDICIONES_DEF.keys).to_h)

      {
        desde: desde_param, hasta: hasta_param,
        base: base.empty? ? RegalosPipro::BASE_DEF : base,
        cond: cond, ids: ids, moneda: moneda_param,
      }
    end

    def filtros_locales
      {
        ciudad:    params[:ciudad].to_s.strip,
        categoria: QueriesService.opcion!(params[:categoria], %w[bien mal], campo: "categoria"),
        estado:    QueriesService.opcion!(params[:estado], RegalosPipro::ESTADOS.keys, campo: "estado"),
      }
    end

    def periodo(cp)
      cp[:ids].any? ? "(búsqueda por ID)" : "#{cp[:desde]} a #{cp[:hasta]}"
    end

    def descripcion_filtros(cp, loc)
      partes = [cp[:ids].any? ? "#{cp[:ids].size} ID(s) buscados" : "#{cp[:desde]} → #{cp[:hasta]}"]
      partes << RegalosPipro::BASES_TXT[cp[:base]] if cp[:ids].empty?
      partes << "condiciones: #{RegalosPipro.resumen_condiciones(cp[:cond])}"
      partes << "moneda #{cp[:moneda]}" unless cp[:moneda].empty?
      partes << "ciudad #{loc[:ciudad]}" unless loc[:ciudad].empty?
      partes << (loc[:categoria] == "bien" ? "solo bien pagados" : "solo mal pagados") unless loc[:categoria].empty?
      partes << loc[:estado] unless loc[:estado].empty?
      partes.join("  ·  ")
    end

    # ── Informe gerencial ───────────────────────────────────────────────
    DETALLE_COLS = [
      ["ID Piloto", "id_driver"], ["Nombre", "nombre"], ["País", "pais"], ["Ciudad", "ciudad"],
      ["Moneda", "moneda"], ["Estado pago", "estado_pago"], ["Categoría", "categoria"],
      ["Bien regalado", "gana_pipro"], ["Clasificación", "clasificacion"],
      ["Fecha regalo (PiPro gratis)", "fecha_primer_pipro"], ["Días regalo", "dias_primer_pipro"],
      ["Inicio PiPro (perfil)", "pipro_inicio_perfil"], ["Fin PiPro (perfil)", "pipro_fin_perfil"],
      ["Valor regalo", "valor_regalo"],
      ["Fecha registro cuenta", "fecha_registro"], ["Días registrado", "dias_registrado"],
      ["Activación piloto", "activacion_piloto"], ["Días activación → regalo", "dias_desde_activacion"],
      ["1ª activación", "primera_activacion_piloto"], ["2ª activación", "segunda_activacion_piloto"],
      ["Servicios previos como piloto", "servicios_previos"], ["Primer servicio como piloto", "primer_servicio_piloto"],
      ["Free trial previos", "trials_previos"], ["Expulsiones", "expulsiones_vigentes"],
      ["Suspensiones", "suspensiones_vigentes"],
      ["Fecha cobro PiPro", "fecha_compra"], ["Valor cobrado", "valor_compra"], ["Plan cobrado", "plan_compra"],
      ["# Cobros", "n_compras_pipro"],
      ["Motivo bien", "motivo_gana"], ["Motivo falla", "motivo_no_gana"], ["Observación", "observacion"],
    ].freeze
    DETALLE_MONEY = %w[valor_regalo valor_compra].map { |k| DETALLE_COLS.index { |_, c| c == k } + 1 }.freeze

    def construir_excel(filas, cp, loc)
      st  = RegalosPipro.estadisticas(filas, cp[:cond])
      k   = st[:kpis]
      sub = descripcion_filtros(cp, loc)

      ExcelExportService.build("control_regalos_pipro") do |x|
        x.add_sheet("Resumen Gerencial") do |s|
          s.banner("Control de regalos PiPro — Informe gerencial", sub, 8)
          s.kpi_section("Indicadores", [
            ["Pilotos con PiPro gratis", k[:pilotos]], ["Regalos entregados", k[:regalos]],
            ["Bien regalados", k[:bien_pagados]], ["Mal regalados (falla)", k[:mal_pagados]],
            ["Valor regalos", k[:valor_regalos].round], ["Valor mal regalado", k[:valor_perdida].round],
          ])

          s.section_title("Regalos por mes", 6)
          s.headers(["Mes", "Regalos", "Valor", "Válidos", "Mal pagados", "Valor mal pagado"])
          st[:regalos_mes].each do |r|
            s.data_row([r[:mes], r[:regalos], r[:valor].round, r[:validos], r[:perdida], r[:valor_perdida].round],
                       right_align: [2, 4, 5], money_cols: [3, 6])
          end
          s.blank_rows(1)

          s.section_title("¿Por qué quedaron mal regalados?", 2)
          s.headers(["Motivo", "Pilotos"])
          st[:motivos_no_gana].each { |m| s.data_row([m[:motivo], m[:pilotos]], right_align: [2]) }
          st[:motivos_gana].each { |m| s.data_row(["GANÓ: #{m[:motivo]}", m[:pilotos]], right_align: [2]) }
          s.blank_rows(1)

          s.section_title("Por ciudad", 8)
          s.headers(["Ciudad", "Pilotos", "Ganaron", "No ganaron", "Regalos", "Bien", "Mal", "Valor regalos"])
          st[:ciudades].each do |c|
            s.data_row([c[:ciudad], c[:pilotos], c[:ganaron], c[:no_ganaron], c[:regalos], c[:bien], c[:mal], c[:valor_regalos].round],
                       right_align: [2, 3, 4, 5, 6, 7], money_cols: [8])
          end
          s.finalize
        end

        hoja_filas(x, "Mal Pagados", "Pilotos mal regalados (falla)",
                   filas.select { |f| f["categoria"] == "mal" }, sub)
        hoja_filas(x, "Detalle", "Detalle por piloto", filas, sub)
      end
    end

    def hoja_filas(x, nombre, titulo, filas, sub)
      x.add_sheet(nombre) do |s|
        s.banner("Control de regalos PiPro — #{titulo}", "#{sub}  ·  #{filas.size} pilotos", DETALLE_COLS.size)
        s.headers(DETALLE_COLS.map(&:first))
        filas.each do |f|
          s.data_row(DETALLE_COLS.map { |_, key| f[key] }, text_cols: [1], money_cols: DETALLE_MONEY)
        end
        s.finalize(freeze_row: 5)
      end
    end

    def construir_html_email(filas, cp, loc, mensaje_usuario, autor)
      st    = RegalosPipro.estadisticas(filas, cp[:cond])
      k     = st[:kpis]
      h     = ->(s) { ERB::Util.h(s.to_s) }
      money = ->(n) { "$ #{n.to_f.round.to_s.gsub(/\B(?=(\d{3})+(?!\d))/, '.')}" }
      td    = "padding:6px 8px;border:1px solid #ddd;"
      th    = "#{td}background:#6b21a8;color:#fff;font-weight:bold;"
      kpi   = ->(lbl, val, color) {
        %(<td style="padding:10px;border:1px solid #eee;text-align:center;"><div style="font-size:20px;font-weight:bold;color:#{color}">#{h.(val)}</div><div style="font-size:11px;color:#666">#{h.(lbl)}</div></td>)
      }
      meses = st[:regalos_mes].map { |r|
        %(<tr><td style="#{td}">#{h.(r[:mes])}</td><td style="#{td}text-align:right">#{r[:regalos]}</td><td style="#{td}text-align:right">#{money.(r[:valor])}</td><td style="#{td}text-align:right">#{r[:validos]}</td><td style="#{td}text-align:right">#{r[:perdida]}</td></tr>)
      }.join
      motivos = st[:motivos_no_gana].first(8).map { |m|
        %(<tr><td style="#{td}">#{h.(m[:motivo])}</td><td style="#{td}text-align:right">#{m[:pilotos]}</td></tr>)
      }.join

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;background:#F8F7FB;margin:0;padding:24px;">
          <div style="max-width:820px;margin:0 auto;background:#fff;border-radius:12px;overflow:hidden;">
            <div style="background:linear-gradient(135deg,#7c3aed 0%,#4c1d95 100%);padding:24px 28px;">
              <h1 style="margin:0;color:#fff;font-size:19px;">Control de regalos PiPro — Informe gerencial</h1>
              <p style="margin:6px 0 0;color:#ede9fe;font-size:13px;">#{h.(descripcion_filtros(cp, loc))}</p>
            </div>
            <div style="padding:24px 28px;">
              #{MensajeEmailService.bloque(mensaje_usuario)}
              <table width="100%" cellspacing="0" style="border-collapse:collapse;margin-bottom:18px"><tr>
                #{kpi.('Pilotos', k[:pilotos], '#4c1d95')}#{kpi.('Ganaron', k[:ganaron], '#16a34a')}
                #{kpi.('No ganaron', k[:no_ganaron], '#64748b')}#{kpi.('Regalos', k[:regalos], '#7c3aed')}
              </tr><tr>
                #{kpi.('Bien pagados', k[:bien_pagados], '#16a34a')}#{kpi.('Mal pagados', k[:mal_pagados], '#dc2626')}
                #{kpi.('No pagados', k[:no_pagados], '#ea580c')}#{kpi.('Valor mal pagado', money.(k[:valor_perdida]), '#dc2626')}
              </tr></table>
              <h3 style="font-size:14px;color:#4c1d95">Regalos por mes</h3>
              <table width="100%" cellspacing="0" style="border-collapse:collapse;font-size:12px;margin-bottom:18px">
                <tr><td style="#{th}">Mes</td><td style="#{th}">Regalos</td><td style="#{th}">Valor</td><td style="#{th}">Válidos</td><td style="#{th}">Mal pagados</td></tr>
                #{meses.empty? ? %(<tr><td colspan="5" style="#{td}">Sin regalos en el período</td></tr>) : meses}
              </table>
              <h3 style="font-size:14px;color:#4c1d95">Principales motivos por los que no ganaron</h3>
              <table width="100%" cellspacing="0" style="border-collapse:collapse;font-size:12px;">
                <tr><td style="#{th}">Motivo</td><td style="#{th}">Pilotos</td></tr>
                #{motivos.empty? ? %(<tr><td colspan="2" style="#{td}">—</td></tr>) : motivos}
              </table>
              <p style="color:#666;font-size:12px;margin-top:18px;">El Excel adjunto trae el resumen gerencial, la hoja de mal pagados con su observación y el detalle por piloto.</p>
              <p style="color:#999;font-size:11px;margin-top:8px;">Generado por #{h.(autor)} · Portal Picap Monitoreo</p>
            </div>
          </div>
        </body></html>
      HTML
    end

    def parse_email_list(value)
      return [] if value.blank?
      list = value.is_a?(Array) ? value : value.to_s.split(/[,;\n]+/)
      list.map { |s| s.to_s.strip }.reject(&:empty?).uniq
    end

    def validar_rol
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: { ok: false, error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}" }, status: :forbidden
    end

    def error_param(msg) = render(json: { ok: false, error: msg }, status: :bad_request)

    def error_interno(accion, e)
      Rails.logger.error("[RegalosPiproController##{accion}] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n")) if e.backtrace
      render_error_publico(e)
    end
  end
end
