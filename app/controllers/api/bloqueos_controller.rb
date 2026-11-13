# app/controllers/api/bloqueos_controller.rb
# Replica /api/bloqueos del api.py Python.
# Ejecuta Q_BLOQUEOS (passenger_suspensions + driver_suspensions + passengers),
# enriquece cada fila (país, motivo_mapeado, veredicto), clasifica en
# alertas/bloqueados/reactivados y calcula top10 stats por PILOTO/USUARIO/TODOS.

module Api
  class BloqueosController < ApplicationController
    before_action :authenticate_user!

    SAMPLE_SIZE = 3000

    # GET /api/bloqueos?desde=&hasta=&tipo_cuenta=
    # v2 (May 2026): nuevo filtro `tipo_cuenta` (Piloto Pibox | Piloto Rent |
    # Pasajero). El campo viene en cada fila desde Q_BLOQUEOS basado en
    # `suspended_service_types` de driver_suspensions.
    def index
      sql = QueriesService.format(
        QueriesService::Q_BLOQUEOS,
        fecha_desde: desde_param, fecha_hasta: hasta_param
      )
      rows = ch.query(sql)

      # Filtro opcional por tipo_cuenta (case insensitive, partial match)
      tipo_cuenta_filter = params[:tipo_cuenta].to_s.strip
      unless tipo_cuenta_filter.empty?
        tc_low = tipo_cuenta_filter.downcase
        rows = rows.select { |r| r["tipo_cuenta"].to_s.downcase.include?(tc_low) }
      end

      # 1. Enriquecer cada fila: país, motivo, veredicto
      rows.each do |r|
        # Mapear país
        r["pais_nombre"] = MotivoMapper::PAISES_MAP[r["pais_codigo"]] || r["pais_codigo"]

        # v2.1: normalizar ciudad (Bogotá D.C / Bogotá / Bogotá, D.C. → "Bogotá")
        r["ciudad"] = MotivoMapper.normalizar_ciudad(r["ciudad"])

        # v2.5: motivo desde el campo `message` de la SUSPENSIÓN específica
        # (no del passengers table user-level). Si message está vacío, fallback
        # ESTRICTO a los comentarios user-level del lado correcto.
        r["motivo_mapeado"] = motivo_de(r)

        # v2.6: override quien_suspende y tipo_cuenta si el motivo es inequívoco.
        # Ej: motivo='No entregar paquete' es 100% Pibox piloto. Si el SQL lo
        # clasificó por enrollment como CONSUMIDOR (porque user.driver_enrollment
        # != 3), forzamos a PRESTADOR + Piloto Pibox basado en el motivo.
        # v3.3.127: la lógica vive en MotivoMapper para no divergir del Excel.
        MotivoMapper.aplicar_clasificacion!(r)

        # Veredicto: EXPULSADO es permanente, SUSPENDIDO se evalúa con regla 30 días
        dias       = r["dias_bloqueado_total"].to_i
        tipo_blq   = r["tipo_bloqueo"].to_s
        if tipo_blq == "EXPULSADO"
          r["veredicto"]     = "EXPULSIÓN PERMANENTE"
          r["alerta_30dias"] = false
        else
          r["veredicto"]     = dias > 30 ? "ALERTA DE TIEMPO" : "TODO OK"
          r["alerta_30dias"] = dias > 30
        end
      end

      # 2. Clasificar en alertas / bloqueados / reactivados
      alertas      = rows.dup
      bloqueados   = rows.select { |r| r["esta_activo"] == "bloqueado" }
      reactivados  = rows.select { |r| r["esta_activo"] == "activo" }

      n_alerta      = alertas.count    { |x| x["veredicto"] == "ALERTA DE TIEMPO" }
      n_ok          = alertas.count    { |x| x["veredicto"] == "TODO OK" }
      n_expulsados  = bloqueados.count { |x| x["tipo_bloqueo"] == "EXPULSADO" }
      n_suspendidos = bloqueados.count { |x| x["tipo_bloqueo"] == "SUSPENDIDO" }
      n_susp_30     = bloqueados.count { |x|
        x["tipo_bloqueo"] == "SUSPENDIDO" && x["dias_bloqueado_total"].to_i > 30
      }
      total = alertas.size

      # 3. Ordenar por días DESC (la métrica que el frontend muestra)
      sort_key = ->(x) {
        -((x["dias_bloqueo_real"] || x["dias_bloqueado_total"]).to_i)
      }
      bloqueados.sort_by!(&sort_key)
      reactivados.sort_by!(&sort_key)

      muestra_truncada = [alertas, bloqueados, reactivados].any? { |a| a.size > SAMPLE_SIZE }

      # v2: breakdowns por tipo_cuenta para alertas / bloqueados / reactivados
      breakdowns = {
        alertas:     breakdown_por_tipo_cuenta(alertas),
        bloqueados:  breakdown_por_tipo_cuenta(bloqueados),
        reactivados: breakdown_por_tipo_cuenta(reactivados),
      }

      # v2.1: top 10 motivos segmentados por tipo_cuenta.
      # v2.7: usamos `alertas` (todo el período) en vez de `bloqueados` (solo
      # currently bloqueados) para que matchee con las cards y con el Excel.
      motivos_por_tc = motivos_por_tipo_cuenta(alertas)

      # v2.2: breakdown por quien_suspende (alinea con columna "A QUIEN SE SUSPENDERÁ"
      # del Excel del cliente). Cuenta SUSPENSIONES (no usuarios) — un usuario
      # con N suspensiones aparece N veces.
      por_quien_susp = quien_suspende_breakdown(alertas)
      # USUARIOS únicos (por id_usuario) para reportes operativos
      usuarios_unicos = {
        total_suspensiones:   alertas.size,
        usuarios_unicos:      alertas.map { |r| r["id_usuario"] }.uniq.size,
        bloq_suspensiones:    bloqueados.size,
        bloq_usuarios_unicos: bloqueados.map { |r| r["id_usuario"] }.uniq.size,
      }

      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        alertas:     alertas.first(SAMPLE_SIZE),
        bloqueados:  bloqueados.first(SAMPLE_SIZE),
        reactivados: reactivados.first(SAMPLE_SIZE),
        resumen: {
          total:            total,
          alerta:           n_alerta,
          ok:               n_ok,
          bloqueados:       bloqueados.size,
          reactivados:      reactivados.size,
          expulsados:       n_expulsados,
          suspendidos:      n_suspendidos,
          susp_mas30:       n_susp_30,
          # Sobre las temporales: una expulsión nunca puede tener alerta de tiempo.
          pct_alerta:       (n_alerta + n_ok) > 0 ? (n_alerta.to_f / (n_alerta + n_ok) * 100).round : 0,
          pct_ok:           total > 0 ? (n_ok.to_f / total * 100).round : 0,
          muestra_size:     SAMPLE_SIZE,
          muestra_truncada: muestra_truncada,
          # v2: nuevos campos
          por_tipo_cuenta:        breakdowns,
          # v2.1: top motivos por tipo de cuenta
          motivos_por_tipo_cuenta: motivos_por_tc,
          # v2.2: nuevos campos (1-fila-por-suspension)
          por_quien_suspende:     por_quien_susp,
          conteos_unicos:         usuarios_unicos,
        },
        # v3.3.126: stats del PERÍODO completo (toda suspensión del rango), que es
        # lo que ahora lista la pestaña "Bloqueos del Período". stats_bloqueados
        # (solo los que siguen bloqueados hoy) se conserva por compatibilidad.
        stats_periodo:     top10_stats(alertas),
        stats_bloqueados:  top10_stats(bloqueados),
        stats_reactivados: top10_stats(reactivados),
      })
    rescue => e
      Rails.logger.error("[BloqueosController] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/estadisticas_bloqueos?desde=&hasta=&pais=&driver_id=
    # Devuelve el resumen agregado + breakdown por país para la pestaña
    # "Estadística General" del frontend. Shape específica:
    #   resumen: { total_bloqueados, pilotos_bloqueados, usuarios_bloqueados,
    #              total_suspendidos, total_expulsados, reactivados,
    #              siguen_bloqueados, pct_reactivados, pct_pilotos, pct_usuarios }
    #   por_pais: [{ pais, total, pilotos, usuarios, suspendidos, expulsados,
    #                reactivados, pct_reactivados }, ...]
    def estadisticas
      desde     = desde_param
      hasta     = hasta_param
      pais_fil  = pais_param
      driver_id = params[:driver_id].to_s.strip

      # 1) Resumen global
      res = ch.query(QueriesService.format(
        QueriesService::Q_STATS_BLOQUEOS_RESUMEN, desde: desde, hasta: hasta
      )).first || {}

      total       = res["total_bloqueados"].to_i
      suspendidos = res["total_suspendidos"].to_i
      reactiv     = res["reactivados"].to_i
      pilotos     = res["pilotos_bloqueados"].to_i
      usuarios    = res["usuarios_bloqueados"].to_i
      div         = total > 0 ? total : 1   # evita / 0

      # v3.3.126: desglose de reactivaciones por tipo de usuario. La tarjeta lo
      # muestra como "de N bloqueos de piloto, se reactivaron M (P%)", así que el
      # denominador de cada porcentaje es el total bloqueado DE ESE TIPO.
      pilotos_react  = res["pilotos_reactivados"].to_i
      usuarios_react = res["usuarios_reactivados"].to_i

      resumen = {
        total_bloqueados:     total,
        pilotos_bloqueados:   pilotos,
        usuarios_bloqueados:  usuarios,
        total_suspendidos:    suspendidos,
        total_expulsados:     res["total_expulsados"].to_i,
        reactivados:          reactiv,
        siguen_bloqueados:    res["siguen_bloqueados"].to_i,
        # ⚠️ v3.3.126: antes el denominador era `suspendidos`, que NO es "los que
        # siguen suspendidos" sino "los no expulsados" — un conjunto que ya
        # incluye a los reactivados. Daba una tasa que no correspondía a ninguna
        # pregunta real. Ahora es sobre el total de bloqueos del período, que es
        # lo que dice la etiqueta y lo que se compara con las tarjetas por tipo.
        pct_reactivados:      (reactiv.to_f / div * 100).round(1),
        pct_pilotos:          (pilotos.to_f  / div * 100).round(1),
        pct_usuarios:         (usuarios.to_f / div * 100).round(1),
        pilotos_reactivados:      pilotos_react,
        usuarios_reactivados:     usuarios_react,
        pct_pilotos_reactivados:  pilotos  > 0 ? (pilotos_react.to_f  / pilotos  * 100).round(1) : 0,
        pct_usuarios_reactivados: usuarios > 0 ? (usuarios_react.to_f / usuarios * 100).round(1) : 0,
      }

      # 2) Por país (con filtro opcional driver_id)
      filtro_driver = driver_id.empty? ? "" : "AND p._id = '#{QueriesService.lit(driver_id)}'"
      paises = ch.query(QueriesService.format(
        QueriesService::Q_STATS_BLOQUEOS_PAIS,
        desde: desde, hasta: hasta, filtro_driver: filtro_driver
      ))

      # Normalizar tipos numéricos (CH puede devolver como string)
      paises = paises.map do |p|
        {
          pais:            p["pais"].to_s,
          total:           p["total"].to_i,
          pilotos:         p["pilotos"].to_i,
          usuarios:        p["usuarios"].to_i,
          suspendidos:     p["suspendidos"].to_i,
          expulsados:      p["expulsados"].to_i,
          reactivados:     p["reactivados"].to_i,
          pct_reactivados: p["pct_reactivados"].to_f,
        }
      end

      # Filtro client-side por país (si llegó ?pais=Colombia)
      paises = paises.select { |p| p[:pais] == pais_fil } if pais_fil.present?

      render json: limpiar({
        desde: desde, hasta: hasta,
        resumen:  resumen,
        por_pais: paises,
      })
    rescue => e
      Rails.logger.error("[BloqueosController#estadisticas] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/bloqueos/tabla?desde=&hasta=
    # v3.3.137 — submódulo "Tabla de Bloqueos".
    #
    # Devuelve el catálogo oficial de faltas y sanciones (TablaBloqueos) con el
    # conteo y el porcentaje REAL de cada falta en el período. Es la respuesta a
    # "¿qué tipos de bloqueo existen hoy y cuáles se están usando?".
    #
    # ⚠️ Este endpoint es el ÚNICO de Bloqueos abierto a todos los roles, y lo es
    # porque NO devuelve una sola fila de usuario: solo el catálogo (que es el
    # reglamento, público de puertas adentro) y agregados por motivo. Ni ids, ni
    # nombres, ni fechas por cuenta. Si algún día se le agrega un campo por
    # usuario, hay que gatearlo por rol como el resto del módulo.
    def tabla
      sql = QueriesService.format(
        QueriesService::Q_BLOQUEOS,
        fecha_desde: desde_param, fecha_hasta: hasta_param
      )
      rows = ch.query(sql)

      # Mismo motivo que muestran "Bloqueos del Período" y el Excel — sale del
      # mismo helper, así que la tabla no puede contradecirlos.
      conteos = Hash.new(0)
      rows.each do |r|
        m = motivo_de(r).to_s.strip
        conteos[m] += 1 unless m.empty?
      end

      # Base del porcentaje: TODAS las suspensiones del rango, incluidas las que
      # llegaron sin motivo. Es el mismo total que encabeza Estadística General
      # ("TOTAL GENERAL DE BLOQUEOS"); si acá se usara solo lo que tiene motivo,
      # dos pantallas del mismo módulo mostrarían totales distintos.
      data = TablaBloqueos.con_conteos(conteos, rows.size)

      # Un typo en el catálogo dejaría una falta en 0 para siempre sin que nadie
      # se entere. Se loguea (no rompe la respuesta: la tabla igual sirve).
      problemas = TablaBloqueos.verificar!
      Rails.logger.warn("[BloqueosController#tabla] catálogo con problemas: #{problemas.inspect}") if problemas.any?

      render json: limpiar(data.merge(ok: true, desde: desde_param, hasta: hasta_param))
    rescue => e
      Rails.logger.error("[BloqueosController#tabla] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # POST /api/bloqueos/enviar_email
    # Body: { email | to (str|array), cc?, bcc?, asunto?, mensaje?,
    #         desde, hasta, tipo_cuenta? }
    # Genera el xlsx de Bloqueos (mismas hojas que el export directo) y lo
    # envía por email vía Resend. Mismo patrón que MoviiRed.
    # v3.3.20: refactor a async (Thread.new + BackgroundMailerHelper).
    # Antes era sync — la query CH + build xlsx + Resend tomaban 30-60s
    # y a veces el proxy daba 502. Ahora responde 202 al toque.
    def enviar_email
      to_list  = parse_email_list(params[:email] || params[:to])
      cc_list  = parse_email_list(params[:cc])
      bcc_list = parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      desde    = desde_param
      hasta    = hasta_param
      usuario  = current_usuario.to_s

      if to_list.empty?
        return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request)
      end
      invalid = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      if invalid.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalid.join(', ')}" }, status: :bad_request)
      end

      BackgroundMailerHelper.run("Bloqueos") do
        xlsx = Api::ExportarController.build_bloqueos_xlsx(desde, hasta, ch)
        filename = "Picap_Bloqueos_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        subject_default = "Reporte de Bloqueos · #{desde} → #{hasta}"
        html = construir_html_email_bloqueos(desde, hasta, mensaje, usuario)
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
        mensaje: "Reporte en proceso. El email con el adjunto Excel llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[BloqueosController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    # Motivo de UNA fila de Q_BLOQUEOS. Extraído de #index en v3.3.137 para que
    # #tabla cuente exactamente lo mismo que lista el detallado: si cada acción
    # resolviera el motivo por su cuenta, la tabla y la pestaña del período
    # terminarían discrepando en cuanto alguien toque una sola de las dos.
    #
    # Prioridad: `message` de ESTA suspensión; si viene vacío, fallback ESTRICTO
    # a los comentarios user-level del mismo lado (nunca del lado contrario).
    def motivo_de(r)
      raw_message = r["message_suspension"].to_s.strip
      return MotivoMapper.mapear(raw_message) unless raw_message.empty?

      MotivoMapper.mapear_estricto(
        r["quien_suspende"],
        comentario_driver: r["comentario_driver"],
        comentario_user:   r["comentario_user"],
        comentario_expulsion_user: r["comentario_expulsion_user"],
      )
    end

    def parse_email_list(val)
      return [] if val.nil?
      raw = val.is_a?(Array) ? val.join(",") : val.to_s
      raw.split(/[,;\s\n]+/).map(&:strip).reject(&:empty?).uniq
    end

    def construir_html_email_bloqueos(desde, hasta, mensaje, usuario)
      msj_html = MensajeEmailService.bloque(mensaje)
      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#F5F3FF;color:#1F2937;">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#F5F3FF;padding:20px 0">
            <tr><td align="center">
              <table cellpadding="0" cellspacing="0" border="0" width="640" style="background:#ffffff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
                <tr><td style="background:linear-gradient(90deg,#6B21A8 0%,#7C3AED 100%);padding:24px 28px;color:#ffffff">
                  <div style="font-size:22px;font-weight:700;letter-spacing:-0.5px">🛡️ Reporte de Bloqueos</div>
                  <div style="font-size:13px;margin-top:6px;opacity:0.92">Período: #{desde} → #{hasta}</div>
                </td></tr>
                <tr><td style="padding:28px">
                  <p style="margin:0 0 12px;font-size:14px">Hola,</p>
                  <p style="margin:0 0 12px;font-size:14px;line-height:1.5">Te compartimos el reporte de bloqueos del período indicado. El archivo Excel adjunto incluye <strong>4 hojas</strong>: Alertas, Bloqueos Actuales, Reactivaciones y Estadística General, todas con la columna <strong>Tipo de Cuenta</strong> (Piloto Pibox / Piloto Rent / Pasajero).</p>
                  #{msj_html}
                  <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 <strong>Adjunto:</strong> archivo Excel (.xlsx) con el detalle completo del módulo Bloqueos.</p>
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

    # v2 (May 2026): breakdown por tipo_cuenta (Pasajero / Piloto Pibox /
    # Piloto Rent / Piloto Pibox+Rent / Piloto). Devuelve counts y % cruzados
    # con tipo_bloqueo (expulsado vs suspendido) para que el frontend muestre
    # las cards "X% de los expulsados son pilotos" / "X% son pasajeros".
    def breakdown_por_tipo_cuenta(rows)
      total = rows.size
      result = {
        total: total,
        # counts por tipo_cuenta
        pasajero:           rows.count { |r| r["tipo_cuenta"] == "Pasajero" },
        piloto_pibox:       rows.count { |r| r["tipo_cuenta"] == "Piloto Pibox" },
        piloto_rent:        rows.count { |r| r["tipo_cuenta"] == "Piloto Rent" },
        piloto_pibox_rent:  rows.count { |r| r["tipo_cuenta"] == "Piloto Pibox+Rent" },
        piloto_otro:        rows.count { |r| r["tipo_cuenta"] == "Piloto" },
        # cross-stats: expulsados vs suspendidos × pibox/rent/pasajero
        expulsados_pibox:   rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO"   && r["tipo_cuenta"].to_s.include?("Pibox") },
        expulsados_rent:    rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO"   && r["tipo_cuenta"].to_s.include?("Rent") },
        expulsados_pasajero:rows.count { |r| r["tipo_bloqueo"] == "EXPULSADO"   && r["tipo_cuenta"] == "Pasajero" },
        suspendidos_pibox:  rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" && r["tipo_cuenta"].to_s.include?("Pibox") },
        suspendidos_rent:   rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" && r["tipo_cuenta"].to_s.include?("Rent") },
        suspendidos_pasajero: rows.count { |r| r["tipo_bloqueo"] == "SUSPENDIDO" && r["tipo_cuenta"] == "Pasajero" },
      }
      # Porcentajes (sobre total, evita /0)
      div = total > 0 ? total.to_f : 1.0
      result[:pct_pasajero]            = (result[:pasajero] / div * 100).round(1)
      result[:pct_piloto_pibox]        = (result[:piloto_pibox] / div * 100).round(1)
      result[:pct_piloto_rent]         = (result[:piloto_rent]  / div * 100).round(1)
      result[:pct_piloto_pibox_rent]   = (result[:piloto_pibox_rent] / div * 100).round(1)

      # v3.3.126: reactivaciones por tipo de cuenta — "de N bloqueos de este tipo,
      # M se reactivaron". Se cuenta sobre SUSPENSIONES (una fila = una suspensión),
      # igual que el resto de esta tarjeta y que el pivot del Excel, para que los
      # dos números de la misma tarjeta sean comparables entre sí.
      # esta_activo == 'activo' ⇒ el usuario hoy no está bloqueado ⇒ reactivado.
      react = ->(tc) { rows.count { |r| r["tipo_cuenta"] == tc && r["esta_activo"] == "activo" } }
      result[:reactivados]                   = rows.count { |r| r["esta_activo"] == "activo" }
      result[:reactivados_pasajero]          = react.("Pasajero")
      result[:reactivados_piloto_pibox]      = react.("Piloto Pibox")
      result[:reactivados_piloto_rent]       = react.("Piloto Rent")
      result[:reactivados_piloto_pibox_rent] = react.("Piloto Pibox+Rent")
      # Cada porcentaje va sobre el total DE SU TIPO, no sobre el global: la
      # tarjeta se lee "de los pilotos Pibox bloqueados, se reactivó el X%".
      pct_de = ->(n, base) { base > 0 ? (n.to_f / base * 100).round(1) : 0.0 }
      result[:pct_reactivados]                   = pct_de.(result[:reactivados], total)
      result[:pct_reactivados_pasajero]          = pct_de.(result[:reactivados_pasajero], result[:pasajero])
      result[:pct_reactivados_piloto_pibox]      = pct_de.(result[:reactivados_piloto_pibox], result[:piloto_pibox])
      result[:pct_reactivados_piloto_rent]       = pct_de.(result[:reactivados_piloto_rent], result[:piloto_rent])
      result[:pct_reactivados_piloto_pibox_rent] = pct_de.(result[:reactivados_piloto_pibox_rent], result[:piloto_pibox_rent])
      # Top ciudades segmentado por tipo_cuenta
      result[:top_ciudades_piloto] = top_ciudades(rows.select { |r| r["tipo_cuenta"].to_s.start_with?("Piloto") }, 8)
      result[:top_ciudades_pasajero] = top_ciudades(rows.select { |r| r["tipo_cuenta"] == "Pasajero" }, 8)
      # Top tipos de servicio (Pibox / Rent / Pibox+Rent / Pasajero)
      tipos = rows.group_by { |r| r["tipo_cuenta"].to_s.empty? ? "(sin tipo)" : r["tipo_cuenta"] }
                  .map { |k, v| { tipo: k, count: v.size, pct: total > 0 ? (v.size.to_f / total * 100).round(1) : 0 } }
                  .sort_by { |h| -h[:count] }
      result[:top_servicios] = tipos
      result
    end

    def top_ciudades(rows, n = 8)
      rows.group_by { |r| r["ciudad"].to_s.empty? ? "(sin ciudad)" : r["ciudad"] }
          .map { |c, v| { ciudad: c, count: v.size } }
          .sort_by { |h| -h[:count] }
          .first(n)
    end

    # v2.2: breakdown por quien_suspende (PRESTADOR vs CONSUMIDOR) — alinea con
    # la columna "A QUIEN SE SUSPENDERÁ" del Excel del cliente. Devuelve también
    # el cruce con tipo_bloqueo (Expulsión/Suspensión) y service_types para
    # replicar exactamente el pivot del Excel.
    def quien_suspende_breakdown(rows)
      total = rows.size
      prestador = rows.count { |r| r["quien_suspende"] == "USUARIO PRESTADOR" }
      consumidor = rows.count { |r| r["quien_suspende"] == "USUARIO CONSUMIDOR" }
      # Cross: quien_suspende × tipo_bloqueo
      pres_exp = rows.count { |r| r["quien_suspende"] == "USUARIO PRESTADOR" && r["tipo_bloqueo"] == "EXPULSADO" }
      pres_sus = rows.count { |r| r["quien_suspende"] == "USUARIO PRESTADOR" && r["tipo_bloqueo"] == "SUSPENDIDO" }
      cons_exp = rows.count { |r| r["quien_suspende"] == "USUARIO CONSUMIDOR" && r["tipo_bloqueo"] == "EXPULSADO" }
      cons_sus = rows.count { |r| r["quien_suspende"] == "USUARIO CONSUMIDOR" && r["tipo_bloqueo"] == "SUSPENDIDO" }
      # v3.3.126: reactivaciones por lado. Es el dato que pidió Monitoreo —
      # "de 328 bloqueos de piloto, se reactivaron 86". Se cuenta sobre
      # suspensiones para que cuadre con los totales de esta misma tarjeta.
      pres_react = rows.count { |r| r["quien_suspende"] == "USUARIO PRESTADOR"  && r["esta_activo"] == "activo" }
      cons_react = rows.count { |r| r["quien_suspende"] == "USUARIO CONSUMIDOR" && r["esta_activo"] == "activo" }
      div = total > 0 ? total.to_f : 1.0
      {
        total:               total,
        prestador:           prestador,
        consumidor:          consumidor,
        pct_prestador:       (prestador / div * 100).round(1),
        pct_consumidor:      (consumidor / div * 100).round(1),
        prestador_expulsion: pres_exp,
        prestador_suspension: pres_sus,
        consumidor_expulsion: cons_exp,
        consumidor_suspension: cons_sus,
        prestador_reactivados:      pres_react,
        consumidor_reactivados:     cons_react,
        # Porcentaje sobre el total de SU lado: "de los pilotos bloqueados,
        # se reactivó el X%".
        pct_prestador_reactivados:  prestador  > 0 ? (pres_react.to_f / prestador  * 100).round(1) : 0.0,
        pct_consumidor_reactivados: consumidor > 0 ? (cons_react.to_f / consumidor * 100).round(1) : 0.0,
        total_reactivados:          pres_react + cons_react,
      }
    end

    # v2.1: Top 10 motivos de bloqueo SEGMENTADOS por tipo_cuenta.
    # Devuelve hash con claves "Piloto Pibox" / "Piloto Rent" / "Piloto Pibox+Rent"
    # / "Pasajero", cada una con array de {motivo, count, pct} (pct calculado
    # sobre el total de bloqueados de ESE tipo, no del total global, para que
    # las cifras tengan sentido al leer "X% de los pasajeros bloqueados").
    def motivos_por_tipo_cuenta(rows, n = 10)
      result = {}
      tipos = ["Piloto Pibox", "Piloto Rent", "Piloto Pibox+Rent", "Pasajero"]
      tipos.each do |tc|
        subset = rows.select { |r| r["tipo_cuenta"] == tc }
        total = subset.size
        motivos = Hash.new(0)
        subset.each do |r|
          m = r["motivo_mapeado"].to_s.strip
          motivos[m] += 1 unless m.empty?
        end
        top = motivos.sort_by { |_, v| -v }.first(n).map { |motivo, count|
          { motivo: motivo, count: count, pct: total > 0 ? (count.to_f / total * 100).round(1) : 0 }
        }
        result[tc] = { total: total, top: top }
      end
      result
    end

    # Replica top10_stats() del Python. Segmenta por PILOTO/USUARIO/TODOS.
    def top10_stats(rows)
      result = {}
      %w[PILOTO USUARIO TODOS].each do |tipo|
        subset = tipo == "TODOS" ? rows : rows.select { |r| r["tipo_usuario"] == tipo }
        total  = subset.size

        motivos     = Hash.new(0)
        paises      = Hash.new(0)
        ciudades    = Hash.new(0)
        por_tipo    = Hash.new(0)

        subset.each do |r|
          # Motivo: usar el ya calculado, si no, intentar mapear comentarios
          m = r["motivo_mapeado"].to_s.strip
          if m.empty?
            [r["comentario_driver"], r["comentario_user"], r["comentario_expulsion_user"]].each do |c|
              next if c.nil? || c.to_s.strip.empty?
              candidato = MotivoMapper.mapear(c.strip)
              if candidato && !candidato.to_s.strip.empty?
                m = candidato
                break
              end
            end
          end
          motivos[m] += 1 unless m.empty?

          p = r["pais_nombre"].to_s
          paises[p] += 1 unless p.empty?

          c = r["ciudad"].to_s
          ciudades[c] += 1 unless c.empty?

          tb = r["tipo_bloqueo"].to_s
          por_tipo[tb] += 1 unless tb.empty?
        end

        pct = ->(v) { total > 0 ? (v.to_f / total * 100).round(1) : 0 }
        result[tipo] = {
          total: total,
          top_motivos:      motivos.sort_by   { |_, v| -v }.first(10).map { |k, v| { motivo: k, count: v, pct: pct.call(v) } },
          top_paises:       paises.sort_by    { |_, v| -v }.first(5).map  { |k, v| { pais:   k, count: v, pct: pct.call(v) } },
          top_ciudades:     ciudades.sort_by  { |_, v| -v }.first(10).map { |k, v| { ciudad: k, count: v, pct: pct.call(v) } },
          por_tipo_bloqueo: por_tipo.sort_by  { |_, v| -v }.map           { |k, v| { tipo:   k, count: v, pct: pct.call(v) } },
        }
      end
      result
    end
  end
end
