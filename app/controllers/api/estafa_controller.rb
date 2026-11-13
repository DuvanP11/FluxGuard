# app/controllers/api/estafa_controller.rb
# Detección de estafa con keywords financieras (api.py 3406-3863).
# Categorías: ESTAFA (denuncia 21/13 + evento 26 confirmado, O mensajería con
#             keywords del patrón financiero KW_ESTAFA en pd.indications)
#             OK (todo lo demás)
#
# Endpoint /api/estafa:
#   - resumen: total/estafa/ok + cuentas únicas
#   - trend: por día
#   - top_kw: estafas del período por palabra principal (suma = estafas)
#   - pasajeros: pasajeros con estafa en el período (servicios y palabras)
#   - alertas: hasta 5000 filas enriquecidas

module Api
  class EstafaController < ApplicationController
    before_action :authenticate_user!

    LIMIT_DETALLE = 5000
    # Tope de la lista de pasajeros con estafa (un mes trae ~100).
    LIMIT_PASAJEROS = 1000

    # Palabras clave del patrón financiero, en DOS niveles (v3.3.136).
    #
    # FUERTES: una sola alcanza para clasificar como estafa.
    # DEBILES: aparecen también en pedidos legítimos, así que solas NO confirman;
    #          hacen falta DOS para marcar. Pedido de Duvan ("son palabras no
    #          confirmadas, puede que lo sean a veces") y medido contra su
    #          revisión manual de julio 2026 (11.549 servicios):
    #
    #            regla                                  falsos+  falsos-  prec.   cob.
    #            cualquier palabra confirma (vieja)         132       66  96,8%  98,4%
    #            débiles borradas de la lista                33       77  99,2%  98,1%
    #            fuerte, o DOS débiles juntas (esta)         33       66  99,2%  98,4%
    #
    #          Borrarlas costaba 11 estafas reales; exigir dos recupera esas 11 y
    #          aun así elimina 99 de los 132 falsos positivos. «compra» sola marcó
    #          99 servicios en julio y NINGUNO era estafa.
    #          «whatsapp» y «celular» nunca estuvieron en esta lista (se fueron con
    #          la categoría «posible estafa»); quedan acá como débiles por si
    #          alguien las reintroduce.
    KW_FUERTES = [
      "abono", "administracion", "administración", "bancaria", "bancario",
      "bono", "cajero multifuncional", "con base", "con una base",
      "conbase", "convenio", "copago", "cuota moderadora", "datafono",
      "despacho", "disponibilidad", "disponible", "económica", "farmaceutica",
      "farmacéutica", "farmacéutico", "farmacia", "gratifica", "gratificación",
      "insulina", "mande", "multifuncional", "multifuncional de bogotá",
      "multivitaminicos", "orden medica", "picap", "plante", "reembolsado",
      "sancion", "sanción", "serio", "servicio al cliente", "soporte picap",
      "soporte tecnico de picap", "soporte técnico de picap",
      "soporte tecnico pibox", "sporte tecnico de pibox", "transaccion",
      "transacción", "transfiera el dinero", "transfiere", "vase", "wasab",
    ].freeze

    KW_DEBILES = ["compra", "fotocopia", "fotocopias", "tirilla", "whatsapp", "celular"].freeze

    # Unión, solo para listar en pantalla qué palabras aparecieron en un texto.
    KW_ESTAFA = (KW_FUERTES + KW_DEBILES).freeze

    # Arrays SQL literales para multiSearch*CaseInsensitive
    def self.kw_sql(lista) = "[" + lista.map { |k| "'#{QueriesService.lit(k)}'" }.join(",") + "]"
    KW_FUERTES_SQL = kw_sql(KW_FUERTES)
    KW_DEBILES_SQL = kw_sql(KW_DEBILES)
    # Compatibilidad: el exportador seguía pidiendo la lista completa.
    KW_ESTAFA_SQL  = kw_sql(KW_ESTAFA)

    # Nombres de cuenta que suplantan al soporte de Picap (nov 2026). Son cuentas
    # nuevas, casi todas de Santander, que piden mensajerías para estafar al
    # repartidor. Valen como una palabra FUERTE: cualquier servicio de una cuenta
    # cuyo nombre CONTENGA uno de estos textos tiene señal, aunque las
    # indicaciones no traigan ninguna palabra clave. Se compara sin tildes, sin
    # mayúsculas y con espacios simples ("Julian Gonzalez" = "Julián González").
    # Para sumar un nombre basta con agregarlo acá.
    NOMBRES_ALERTA = [
      "Soport Tecn Picap Pibox",
      "Soport Picap Julián González",
    ].freeze

    def self.normalizar_nombre(s)
      s.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "").downcase.gsub(/\s+/, " ").strip
    end

    NOMBRES_ALERTA_NORM = NOMBRES_ALERTA.map { |n| normalizar_nombre(n) }.freeze
    NOMBRES_ALERTA_SQL  = kw_sql(NOMBRES_ALERTA_NORM)

    # Variantes del mismo patrón: el nombre dice "soport…" (soporte, soport) y
    # además picap/pibox ("Soport Picap Tecn Pibox", "Soport Tecn Picab Pibox",
    # "Soporte Técnico Picap"…). Desde 2025 hay 57 cuentas así, casi todas de
    # Santander.
    NOMBRE_RAIZ    = "soport"
    NOMBRES_MARCAS = ["picap", "picab", "pibox"].freeze
    NOMBRES_MARCAS_SQL = kw_sql(NOMBRES_MARCAS)

    # Cómo aparece en «palabras detectadas» / «Top palabras clave» el nombre que
    # disparó la alerta. Todos los nombres y sus variantes van en un solo
    # renglón, para no repetir el mismo fraude varias veces.
    ETIQUETA_NOMBRE = "Soport Tecn Picap/Pibox"

    def self.etiqueta_nombre(name)
      n = normalizar_nombre(name)
      return ETIQUETA_NOMBRE if NOMBRES_ALERTA_NORM.any? { |x| n.include?(x) }
      return ETIQUETA_NOMBRE if n.include?(NOMBRE_RAIZ) && NOMBRES_MARCAS.any? { |m| n.include?(m) }
      nil
    end

    # GET /api/estafa?desde=&hasta=&pais=&q=&tipo=
    def index
      desde   = desde_param
      hasta   = hasta_param
      pais_iso = iso_pais
      q_id    = params[:q].to_s.strip
      q_tipo  = params[:tipo].to_s.strip
      q_tipo  = "booking" unless %w[booking driver user].include?(q_tipo)
      filtro_pais = pais_iso.to_s.empty? ? "" : "AND b.g_country = '#{pais_iso}'"

      # 1) Agregado diario (total real sin LIMIT)
      sql_agg = QueriesService.format(
        QueriesService::Q_ESTAFA_AGREGADO,
        desde: desde, hasta: hasta,
        filtro_pais: filtro_pais,
        kws_fuertes: KW_FUERTES_SQL,
        kws_debiles: KW_DEBILES_SQL,
        nombres_alerta: NOMBRES_ALERTA_SQL,
        nombres_marcas: NOMBRES_MARCAS_SQL,
      )
      agg_rows = ch.query(sql_agg)
      total_real    = agg_rows.sum { |r| r["total_dia"].to_i }
      estafa_real   = agg_rows.sum { |r| r["estafa_dia"].to_i }
      ok_real       = total_real - estafa_real
      # v3.3.136: mensajerías sin denuncia con señal. Van en su propio bloque y
      # NO entran en total_real, para que la tasa de estafa sea comparable con la
      # revisión manual (que solo mira denuncias).
      sospecha_real = agg_rows.sum { |r| r["sospecha_dia"].to_i }

      trend = agg_rows.map do |r|
        td = r["total_dia"].to_i
        ed = r["estafa_dia"].to_i
        { fecha: r["dia"].to_s, estafa: ed, ok: td - ed }
      end

      # 1.5) Conteo de cuentas únicas
      total_cuentas = cuentas_estafa = cuentas_ok = 0
      begin
        sql_cuentas = QueriesService.format(
          QueriesService::Q_ESTAFA_CUENTAS,
          desde: desde, hasta: hasta,
          filtro_pais: filtro_pais,
          kws_fuertes: KW_FUERTES_SQL,
          kws_debiles: KW_DEBILES_SQL,
          nombres_alerta: NOMBRES_ALERTA_SQL,
          nombres_marcas: NOMBRES_MARCAS_SQL,
        )
        cu = ch.query(sql_cuentas).first || {}
        total_cuentas  = cu["total_cuentas"].to_i
        cuentas_estafa = cu["cuentas_estafa"].to_i
        cuentas_ok     = cu["cuentas_ok"].to_i
      rescue => e
        Rails.logger.warn("[EstafaController#cuentas] #{e.message[0,200]}")
      end

      # 2) Sample detallado (LIMIT_DETALLE filas)
      sql_det = QueriesService.format(
        QueriesService::Q_ESTAFA_BASE,
        desde: desde, hasta: hasta,
        filtro_pais: filtro_pais,
        kws_fuertes: KW_FUERTES_SQL,
        kws_debiles: KW_DEBILES_SQL,
        nombres_alerta: NOMBRES_ALERTA_SQL,
        nombres_marcas: NOMBRES_MARCAS_SQL,
        limit_filas: LIMIT_DETALLE,
      )
      rows_raw = ch.query(sql_det)

      # Dedup defensivo por booking_id (LEFT JOIN packages puede repetir)
      seen = {}
      rows_raw.each do |r|
        bid = r["booking_id"].to_s
        next if bid.empty? || seen.key?(bid)
        seen[bid] = r
      end

      rows = seen.values.map { |row| procesar_fila(row) }

      # Filtro por ID (client-side sobre sample)
      if q_id.length >= 4
        q_low = q_id.downcase
        campo = { "booking" => "booking_id", "driver" => "driver_id", "user" => "user_id" }[q_tipo]
        rows = rows.select { |r| r[campo].to_s.downcase.include?(q_low) }
      end

      # 3) Palabras y pasajeros de las ESTAFAS del período (sin límite de
      # filas, mismo universo que el KPI «Servicios — Estafa»). Antes el top
      # se contaba sobre la muestra de la tabla y mezclaba OK y sospechas.
      vars_est = {
        desde: desde, hasta: hasta,
        filtro_pais: filtro_pais,
        kws_fuertes: KW_FUERTES_SQL,
        kws_debiles: KW_DEBILES_SQL,
        nombres_alerta: NOMBRES_ALERTA_SQL,
        nombres_marcas: NOMBRES_MARCAS_SQL,
        etiqueta_nombre: ETIQUETA_NOMBRE,
        limit_filas: LIMIT_PASAJEROS,
      }
      # Todas las palabras (no un top): cada servicio cuenta en su palabra
      # principal, así la suma da exactamente «Servicios — Estafa».
      kw_rows = ch.query(QueriesService.format(QueriesService::Q_ESTAFA_PALABRAS, **vars_est))
      top_kw = kw_rows.map do |r|
        { kw: r["palabra"].to_s, count: r["servicios"].to_i, pasajeros: r["pasajeros"].to_i }
      end

      pasajeros = ch.query(QueriesService.format(QueriesService::Q_ESTAFA_PASAJEROS, **vars_est)).map do |r|
        {
          user_id:   r["user_id"].to_s,
          nombre:    r["name_user"].to_s,
          pais:      r["pais"].to_s,
          city:      r["city"].to_s,
          servicios: r["servicios"].to_i,
          primera:   r["primera"].to_s[0, 16],
          ultima:    r["ultima"].to_s[0, 16],
          palabras:  Array(r["palabras"]),
        }
      end

      muestra_truncada = total_real > rows.size

      render json: limpiar({
        ok: true,
        desde: desde, hasta: hasta,
        resumen: {
          total:        total_real,
          estafa:       estafa_real,
          ok:           ok_real,
          pct_estafa:   total_real > 0 ? (estafa_real.to_f / total_real * 100).round(1) : 0,
          pct_ok:       total_real > 0 ? (ok_real.to_f     / total_real * 100).round(1) : 0,
          total_cuentas:        total_cuentas,
          cuentas_estafa:       cuentas_estafa,
          cuentas_ok:           cuentas_ok,
          pct_cuentas_estafa:   total_cuentas > 0 ? (cuentas_estafa.to_f / total_cuentas * 100).round(1) : 0,
          muestra_size:         rows.size,
          muestra_truncada:     muestra_truncada,
          # Bloque aparte: mensajerías particulares con señal fuerte que NADIE
          # denunció. No suman a `total` ni a la tasa.
          sospecha_sin_denuncia: sospecha_real,
        },
        trend:   trend,
        top_kw:  top_kw,
        pasajeros: pasajeros,
        alertas: rows,
      })
    rescue => e
      Rails.logger.error("[EstafaController] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/estafa/carceles?desde=&hasta=&margen=&q=&tipo=
    # Submódulo "Alertas Cárceles": detecta creación de cuentas/servicios cuyo
    # origen (bookings.origin_geojson) cae DENTRO DEL PREDIO de una cárcel de
    # Colombia (pointInPolygon) o en su perímetro inmediato.
    # El margen (tolerancia GPS alrededor del predio) sale de
    # config/carceles_co.json y se puede sobrescribir con ?margen= (metros).
    # ?radio= se sigue aceptando por compatibilidad con el front anterior.
    def carceles
      desde  = desde_param
      hasta  = hasta_param
      # override opcional del margen (0 = usar el del JSON)
      margen = (params[:margen].presence || params[:radio]).to_f

      unless CarcelesCo.cargado?
        return render(json: { ok: false, error: "No hay cárceles configuradas (config/carceles_co.json)." },
                      status: :unprocessable_entity)
      end

      sql = QueriesService.format(
        QueriesService::Q_CARCELES,
        desde: desde, hasta: hasta,
        carceles_values: CarcelesCo.values_sql(margen),
        filtro_estado: "", # incluye todas las creaciones (finalizadas/canceladas/en curso)
        limit_filas: LIMIT_DETALLE,
      )
      # Los polígonos de los ~150 predios pesan ~100 KB de SQL inline.
      rows = ch.query(sql, timeout: 300, settings: { max_query_size: 10_000_000 })

      d1 = Date.parse(desde)
      d2 = Date.parse(hasta)
      alertas = rows.map { |r| procesar_fila_carcel(r, d1, d2) }

      # Filtro por ID (client-side sobre la muestra), igual que /api/estafa.
      q_id   = params[:q].to_s.strip
      q_tipo = params[:tipo].to_s.strip
      q_tipo = "booking" unless %w[booking driver user].include?(q_tipo)
      if q_id.length >= 4
        campo = { "booking" => "booking_id", "driver" => "driver_id", "user" => "user_id" }[q_tipo]
        low = q_id.downcase
        alertas = alertas.select { |a| a[campo].to_s.downcase.include?(low) }
      end

      # Revisión manual del analista: marca de cada alerta, racha del usuario y
      # silencio a las 3 "Sin Novedad" seguidas.
      historial = Carceles::Revisiones.historial
      resumen_u = Carceles::Revisiones.resumen_por_usuario(historial)
      alertas.each { |a| anotar_revision_carcel!(a, resumen_u) }

      silenciadas = 0
      unless ver_silenciados?
        antes    = alertas.size
        alertas  = alertas.reject { |a| a["silenciado"] }
        silenciadas = antes - alertas.size
      end

      cuentas   = alertas.count { |a| a["tipo_cd"] == "cuenta" }
      servicios = alertas.size - cuentas
      en_predio = alertas.count { |a| a["en_predio"] }
      carceles_det = alertas.map { |a| a["carcel"] }.reject(&:empty?).uniq

      render json: limpiar({
        ok: true,
        desde: desde, hasta: hasta,
        margen_m:              CarcelesCo.margen(margen),
        radio_default_m:       CarcelesCo.margen(margen), # compat front anterior
        carceles_monitoreadas: CarcelesCo.total(margen),
        # v3.3.144: los establecimientos que ya no operan quedan fuera de la
        # deteccion. Se listan acá para que el conteo de arriba se pueda explicar
        # sin abrir el JSON, y para que nadie los busque pensando que se perdieron.
        carceles_cerradas:     CarcelesCo.cerradas,
        revisiones_disponibles: !historial.nil?,
        umbral_silencio:        Carceles::Revisiones::UMBRAL_SILENCIO,
        resumen: {
          total_alertas:       alertas.size,
          alertas_cuenta:      cuentas,
          alertas_servicio:    servicios,
          alertas_en_predio:   en_predio,
          carceles_detectadas: carceles_det.size,
          silenciadas:         silenciadas,
          sin_revisar:         alertas.count { |a| a["revision"].to_s.empty? },
          revisadas_sin_nov:   alertas.count { |a| a["revision"] == "sin_novedad" },
          revisadas_con_nov:   alertas.count { |a| a["revision"] == "con_novedad" },
          top_carceles:        top_carceles(alertas),
        },
        alertas: alertas,
      })
    rescue => e
      Rails.logger.error("[EstafaController#carceles] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # POST /api/estafa/carceles/marcar
    # { user_id, booking_id, resultado: sin_novedad|con_novedad, fecha_servicio?,
    #   name_user?, carcel?, carcel_ciudad?, tipo_alerta?, nota? }
    #
    # Re-marcar la MISMA alerta sobrescribe: no se llega a 3 "Sin Novedad"
    # marcando tres veces el mismo caso.
    def carceles_marcar
      user_id    = params[:user_id].to_s.strip
      booking_id = params[:booking_id].to_s.strip
      resultado  = params[:resultado].to_s.strip

      return render_param_error("ID de usuario inválido")  if user_id.empty?    || user_id.length > 64
      return render_param_error("ID de servicio inválido") if booking_id.empty? || booking_id.length > 64
      unless Carceles::Revisiones::RESULTADOS.include?(resultado)
        return render_param_error("Resultado inválido")
      end

      Carceles::Revisiones.registrar(
        user_id:        user_id,
        booking_id:     booking_id,
        resultado:      resultado,
        usuario:        current_usuario.to_s,
        fecha_servicio: fecha_servicio_param,
        name_user:      params[:name_user].to_s[0, 200],
        carcel:         params[:carcel].to_s[0, 200],
        carcel_ciudad:  params[:carcel_ciudad].to_s[0, 100],
        tipo_alerta:    params[:tipo_alerta].to_s[0, 40],
        nota:           params[:nota].to_s[0, 1000],
      )

      audit!(
        tipo: "button", modulo: "carceles",
        accion: "marcó #{resultado} · usuario #{user_id} · booking #{booking_id}",
        detalles: { user_id: user_id, booking_id: booking_id, resultado: resultado },
      )

      r = Carceles::Revisiones.resumen_por_usuario[user_id] || {}
      render json: limpiar({
        ok:                true,
        resultado:         resultado,
        sin_novedad:       r[:sin_novedad].to_i,
        con_novedad:       r[:con_novedad].to_i,
        racha_sin_novedad: r[:racha_sin_novedad].to_i,
        silenciado:        !!r[:silenciado],
        umbral_silencio:   Carceles::Revisiones::UMBRAL_SILENCIO,
      })
    rescue => e
      Rails.logger.error("[EstafaController#carceles_marcar] #{e.class}: #{e.message}")
      render json: { ok: false, error: error_revisiones(e) }, status: :internal_server_error
    end

    # GET /api/estafa/carceles/listas — lista blanca / lista negra de usuarios.
    def carceles_listas
      rows   = Carceles::Revisiones.historial
      listas = Carceles::Revisiones.listas(Carceles::Revisiones.resumen_por_usuario(rows))

      render json: limpiar({
        ok:              true,
        disponible:      !rows.nil?,
        blanca:          listas[:blanca],
        negra:           listas[:negra],
        umbral_silencio: Carceles::Revisiones::UMBRAL_SILENCIO,
      })
    rescue => e
      Rails.logger.error("[EstafaController#carceles_listas] #{e.class}: #{e.message}")
      render json: { ok: false, error: error_revisiones(e) }, status: :internal_server_error
    end

    # POST /api/estafa/enviar_email
    # v3.3.20: envía el xlsx Estafa vía Resend en background (responde 202).
    def enviar_email
      to_list  = BackgroundMailerHelper.parse_email_list(params[:email] || params[:to])
      cc_list  = BackgroundMailerHelper.parse_email_list(params[:cc])
      bcc_list = BackgroundMailerHelper.parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      desde    = desde_param
      hasta    = hasta_param
      pais     = pais_param
      iso      = iso_pais
      usuario  = current_usuario.to_s

      if to_list.empty?
        return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request)
      end
      _vals, invalids = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      if invalids.any?
        return render(json: { ok: false, error: "Email(s) inválido(s): #{invalids.join(', ')}" }, status: :bad_request)
      end

      BackgroundMailerHelper.run("Estafa") do
        xlsx = Api::ExportarController.build_estafa_xlsx(desde, hasta, pais, iso, ch)
        filename = "Picap_Estafa_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        subject_default = "Reporte Servicios Estafa · #{desde} → #{hasta}"
        html = construir_html_email_estafa(desde, hasta, pais, mensaje, usuario)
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
        mensaje: "Reporte en proceso. El email con el Excel adjunto llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      Rails.logger.error("[EstafaController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    private

    def construir_html_email_estafa(desde, hasta, pais, mensaje_usuario, usuario)
      msj_html = MensajeEmailService.bloque(mensaje_usuario)
      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#FEF2F2;color:#1F2937">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#FEF2F2;padding:20px 0">
            <tr><td align="center">
              <table cellpadding="0" cellspacing="0" border="0" width="620" style="background:#fff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
                <tr><td style="background:linear-gradient(90deg,#dc2626 0%,#991b1b 100%);padding:24px 28px;color:#fff">
                  <div style="font-size:20px;font-weight:700">🚨 Reporte Servicios Estafa</div>
                  <div style="font-size:12px;opacity:0.92;margin-top:4px">Período: #{desde} → #{hasta} · País: #{pais.to_s.empty? ? 'Todos' : pais}</div>
                </td></tr>
                <tr><td style="padding:28px">
                  <p style="margin:0 0 16px;font-size:14px">Hola,</p>
                  <p style="margin:0 0 16px;font-size:14px;line-height:1.5">Te compartimos el detalle de servicios clasificados como estafa según el patrón de keywords financieras. El Excel adjunto contiene 2 hojas: <strong>Estadística</strong> + <strong>Detalle</strong>.</p>
                  #{msj_html}
                  <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 Excel adjunto con la clasificación booking-por-booking y las palabras detectadas. Acceso al módulo en <a href="https://monitoring.picap.io" style="color:#dc2626">monitoring.picap.io</a> → Servicios Estafa.</p>
                </td></tr>
                <tr><td style="background:#F9FAFB;padding:12px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                  Generado por <strong style="color:#dc2626">Picap Monitoreo</strong> · #{Time.now.strftime('%d/%m/%Y %H:%M')} · Por: #{ERB::Util.h(usuario)}
                </td></tr>
              </table>
            </td></tr>
          </table>
        </body></html>
      HTML
    end

    # Convierte una fila de Q_CARCELES en un registro de alerta para el frontend.
    # "Creación de Cuenta en Cárcel" = cuenta NUEVA (passengers.created_at dentro
    # de la ventana analizada) cuyo primer servicio en zona de cárcel es este;
    # de lo contrario es "Creación de Servicio en Cárcel".
    def procesar_fila_carcel(row, d1, d2)
      fs  = row["fecha_servicio"].to_s
      t   = parse_bogota(fs)
      cta = parse_bogota(row["cuenta_creada"].to_s)
      es_cuenta = cta && row["rn_pax"].to_i == 1 &&
                  cta.to_date >= d1 && cta.to_date <= d2
      {
        "tipo_cd"             => es_cuenta ? "cuenta" : "servicio",
        "tipo_alerta"         => es_cuenta ? "🚨 Creación de Cuenta en Cárcel" : "🚨 Creación de Servicio en Cárcel",
        "estado"              => "Alerta",
        "carcel"              => row["carcel"].to_s,
        "carcel_ciudad"       => row["carcel_ciudad"].to_s,
        "carcel_departamento" => row["carcel_departamento"].to_s,
        # true = el origen cae DENTRO del polígono del predio (alerta dura).
        # false = cayó en el perímetro (predio + margen de tolerancia GPS).
        "en_predio"           => row["en_predio"].to_i == 1,
        # true = de esa cárcel solo se conoce el punto (sin polígono en OSM):
        # la ubicación es aproximada y la alerta hay que verificarla a mano.
        "ubicacion_aprox"     => row["carcel_aprox"].to_i == 1,
        "distancia_m"         => row["distancia_m"].to_f.round(1),
        "fecha"               => t ? t.strftime("%Y-%m-%d") : fs[0, 10],
        "hora"                => t ? t.strftime("%H:%M") : "",
        "fecha_servicio"      => fs.empty? ? "—" : fs[0, 16],
        # Solo si el servicio se programó DE VERDAD para otro día: donde no hay
        # programación, scheduled_at viene en cero (1970) y no se muestra nada.
        "programado_para"     => fecha_programada(row, t),
        "name_user"           => row["name_user"].to_s,
        "user_id"             => row["passenger_id"].to_s,
        "driver_id"           => row["driver_id"].to_s,
        "booking_id"          => row["booking_id"].to_s,
        "coordenadas"         => row["coordenadas"].to_s,
        "cuenta_creada"       => cta ? cta.strftime("%Y-%m-%d %H:%M") : "",
      }
    end

    def ver_silenciados? = %w[1 true].include?(params[:ver_silenciados].to_s)

    def render_param_error(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    # Formato que espera toDateTime() de ClickHouse; vacío si no vino o no parsea.
    def fecha_servicio_param
      t = parse_bogota(params[:fecha_servicio].to_s)
      t ? t.strftime("%Y-%m-%d %H:%M:%S") : ""
    end

    def error_revisiones(e)
      msg = e.message.to_s
      if msg.include?("dashboard_carceles_revisiones") || msg.downcase.include?("doesn't exist") ||
         msg.downcase.include?("unknown table")
        return "Falta la tabla 'dashboard_carceles_revisiones' en ClickHouse. " \
               "Corré db/clickhouse/dashboard_carceles_revisiones.sql."
      end
      ApplicationController.error_publico(e)
    end

    # Marca de esta alerta + acumulado del usuario (racha y silencio). Los
    # contadores son POR USUARIO: la misma persona con varias alertas muestra la
    # misma racha en todas.
    def anotar_revision_carcel!(a, resumen_u)
      r   = resumen_u[a["user_id"].to_s]
      rev = r && r[:por_caso][a["booking_id"].to_s]

      a["revision"]          = rev ? rev[:resultado] : ""
      a["revision_usuario"]  = rev ? rev[:usuario]   : ""
      a["revision_nota"]     = rev ? rev[:nota]      : ""
      a["sin_novedad"]       = r ? r[:sin_novedad].to_i       : 0
      a["con_novedad"]       = r ? r[:con_novedad].to_i       : 0
      a["racha_sin_novedad"] = r ? r[:racha_sin_novedad].to_i : 0
      a["silenciado"]        = r ? !!r[:silenciado] : false
    end

    # scheduled_at solo cuenta si trae una fecha real (no el cero de 1970) y si
    # cae en un día distinto al de la creación: si no, repetir la misma fecha en
    # la fila solo agrega ruido.
    def fecha_programada(row, creado)
      prog = parse_bogota(row["fecha_programada"].to_s)
      return "" if prog.nil? || prog.year <= 1970
      return "" if creado && prog.to_date == creado.to_date

      prog.strftime("%Y-%m-%d %H:%M")
    end

    def top_carceles(alertas, n = 10)
      alertas.each_with_object(Hash.new(0)) { |a, h| h[a["carcel"]] += 1 unless a["carcel"].to_s.empty? }
             .sort_by { |_k, v| -v }.first(n).map { |k, v| { nombre: k, total: v } }
    end

    def parse_bogota(v)
      return nil if v.nil? || v.to_s.strip.empty?
      Time.parse(v.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    # Clasifica una fila como ESTAFA u OK según keywords en indications
    def procesar_fila(row)
      indications = row["indications"].to_s
      hay_senal, kws = detectar_palabras(indications)
      # Nombre de la cuenta en NOMBRES_ALERTA: señal fuerte por sí solo. La
      # bandera la calcula el SQL, igual que para KPIs y agregados.
      nombre_alerta = row["nombre_alerta"].to_i == 1
      if nombre_alerta
        hay_senal = true
        kws = [self.class.etiqueta_nombre(row["name_user"]) || "nombre sospechoso"] + kws
      end
      es_denuncia = row["es_denuncia"].to_i == 1
      es_b2b      = row["es_b2b"].to_i == 1
      # v3.3.136: tres veredictos, no dos.
      #   ESTAFA   → alguien denunció Y hay señal en las indicaciones.
      #   SOSPECHA → hay señal pero NADIE denunció. Vale mirarla, no cuenta como
      #              estafa confirmada ni suma a la tasa.
      #   OK       → todo lo demás. Un corporativo sin denuncia cae siempre acá.
      clasificacion =
        if hay_senal && es_denuncia          then "ESTAFA"
        elsif hay_senal && !es_b2b           then "SOSPECHA"
        else                                      "OK"
        end
      fs = row["fecha_servicio"].to_s
      {
        "booking_id"             => row["booking_id"].to_s,
        "driver_id"              => row["driver_id"].to_s,
        "user_id"                => row["user_id"].to_s,
        "name_user"              => row["name_user"].to_s,
        "pais"                   => row["pais"].to_s,
        "departamento"           => row["departamento"].to_s,
        "city"                   => row["city"].to_s,
        "fecha_servicio"         => fs.empty? ? "—" : fs[0, 16],
        "cancelation_reason"     => row["cancelation_reason"].to_s,
        "status_driver_suspend"  => row["status_driver_suspend"].to_s,
        "status_user_suspend"    => row["status_user_suspend"].to_s,
        "status_expelled"        => row["status_expelled"].to_s,
        "imei_sesion"            => row["imei_sesion"].to_s,
        "coordenadas"            => row["coordenadas"].to_s,
        "indications"            => indications[0, 500],
        "clasificacion"          => clasificacion,
        "nombre_alerta"          => nombre_alerta,
        "palabras_detectadas"    => kws.first(10),
      }
    end

    # Devuelve [hay_senal, palabras_encontradas].
    # Regla D (v3.3.136): una palabra FUERTE alcanza; las DÉBILES necesitan al
    # menos dos. Tiene que dar exactamente lo mismo que el SQL de las queries —
    # si acá y allá clasifican distinto, la tabla de Alertas contradice a los KPIs.
    def detectar_palabras(texto)
      return [false, []] if texto.nil? || %w[ None null].include?(texto.to_s.strip)
      t = texto.to_s.downcase
      fuertes = KW_FUERTES.select { |kw| t.include?(kw) }
      debiles = KW_DEBILES.select { |kw| t.include?(kw) }
      hay_senal = fuertes.any? || debiles.size >= 2
      [hay_senal, fuertes + debiles]
    end
  end
end
