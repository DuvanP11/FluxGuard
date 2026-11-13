# app/controllers/api/pagos_controller.rb
# Replica /api/pagos/{tc,promo} con clasificación GPS-based (api.py 3066-3302):
#   OK             → driver recibió pago wallet (pd.pagado > 0)
#   Mala práctica  → pagado=0 AND geoDistance(cancel → dest) ≤ radio país
#   Fraude         → pagado=0 AND (sin GPS OR geoDistance > radio)
# Radio: CO 450m | MX/NI 280m | resto 450m
#
# Shape EXACTO que el frontend espera:
#   kpis:     { total, ok, mala_practica, fraude, monto_mp, monto_fraude, monto_total }
#   trend:    [{ fecha, ok, mala_practica, fraude }]
#   ciudades: [{ ciudad, pais, total, mala_practica, fraude }]
#   duo:      [{ driver_id, passenger_id, servicios, monto_total, n_fraude, n_mp }]

module Api
  class PagosController < ApplicationController
    before_action :authenticate_user!

    # GET /api/pagos/tc?desde=&hasta=&pais=&ciudad=
    def tc
      render_pagos(:tc)
    end

    # GET /api/pagos/promo?desde=&hasta=&pais=&ciudad=
    def promo
      render_pagos(:promo)
    end

    # GET /api/pagos/bandeja?desde=&hasta=&pais=&ciudad=
    # v3.3.127 — Bandeja de revisión por tipo de pago (TC / PICASH / PROMOCODE /
    # HÍBRIDO) + consolidado.
    #
    # Detección: un servicio está en bandeja si el motor le escribió una novedad
    # en `reasons_to_verify`. Ver el comentario largo de Q_PAGOS_BANDEJA para por
    # qué NO se usa `verification_required` ni un umbral de monto.
    #
    # Fraude vs mala práctica — v3.3.129. La novedad "Conductor lejos del lugar
    # de destino" es la señal cruda: dice que el cierre ocurrió lejos, pero NO
    # distingue "nunca llegó" de "llegó y cerró antes". Se parte por la DISTANCIA
    # REAL entre el cierre y el destino:
    #   · fraude        → cerró a más de 1 km
    #   · mala_practica → cerró DENTRO del radio (450 m CO / 280 m MX-NI): sí llegó
    #   · zona_gris     → entre el radio y 1 km, se reporta aparte sin forzarla
    # Medido sobre julio 2026, de 6.465 servicios con esa novedad, 2.128 (33%)
    # cerraron dentro del radio con mediana de 43 m. Contarlos como fraude era un
    # error de etiquetado que ocultaba la mala práctica del piloto.
    #
    # Columna de CONTRASTE, que no es fuente de verdad:
    #   · fraude_marcado → fraud_status_cd = 1. Se pidió leerlo como "el veredicto
    #     del equipo", pero medido va EN CONTRA de la bandeja (6,9% de la
    #     población general vs 2,1% de los servicios en revisión). No es eso.
    # El evento "Marcado como fraude" no está en ClickHouse; vive en Trump.
    #
    # Fuera del módulo: EFECTIVO puro (el piloto cobra en mano, no hay pago por
    # billetera que medir) y EMPRESA/B2B (lo factura la compañía). Los pagos
    # mixtos con efectivo sí entran, como HÍBRIDO. Ver el WHERE de la query.
    # v3.3.133: PROMOCODE ya no es un tipo propio — el promocode puro se cuenta
    # dentro de PICASH (ver el multiIf de tipificado en PAGOS_BANDEJA_CTE). El
    # promocode combinado sigue visible en la composición del HÍBRIDO.
    ORDEN_TIPOS_PAGO = %w[TC PICASH HÍBRIDO OTRO].freeze

    def bandeja
      desde = desde_param
      hasta = hasta_param
      sql = QueriesService.format(
        QueriesService::Q_PAGOS_BANDEJA,
        desde: desde, hasta: hasta,
        filtro: QueriesService.pagos_filtro(iso_pais, params[:ciudad].to_s.strip),
      )
      filas = ch.query(sql, timeout: 300)

      # v3.3.133: la query devuelve una fila por (tipo_pago, composicion). Se
      # suman las métricas por tipo para armar la tarjeta —el total de cada una
      # es el mismo de antes— y la composición se conserva aparte para poder
      # abrir el HÍBRIDO en "TC + Pica$h", "TC + Efectivo", etc.
      por_tipo = filas.group_by { |r| r["tipo_pago"].to_s }.transform_values do |rs|
        armar_bloque_pago(sumar_metricas(rs)).merge(composicion: desglose_composicion(rs))
      end
      # Orden estable y con los tipos pedidos siempre presentes, aunque el rango
      # no tenga ninguno: una tarjeta en cero informa, una tarjeta ausente no.
      tipos = ORDEN_TIPOS_PAGO.map { |t|
        por_tipo[t] || armar_bloque_pago({ "tipo_pago" => t }).merge(composicion: [])
      }
      consolidado = consolidar_pagos(tipos).merge(desglose_medios(filas))

      render json: limpiar({
        ok: true, desde: desde, hasta: hasta,
        pais_filtro: pais_param,
        por_tipo:    tipos,
        # Lo caído en bandeja visto por MEDIO de pago (TC / PICASH), sumando
        # el medio puro y su parte dentro de los pagos mixtos.
        por_medio:   {
          "TC"     => bloque_medio(filas, "tc",     "TC"),
          "PICASH" => bloque_medio(filas, "picash", "PICASH"),
        },
        consolidado: consolidado,
      })
    rescue => e
      Rails.logger.error("[PagosController#bandeja] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/pagos/bandeja_mensual?desde=&hasta=&pais=&ciudad=
    # v3.3.132 — Las mismas tarjetas, cortadas por MES y dentro de cada mes por
    # PAÍS. Comparte el CTE y la lista de métricas con #bandeja
    # (METRICAS_BANDEJA), así que las dos vistas no pueden divergir.
    #
    # Se devuelve anidado (mes → país → tipos) en vez de plano: el front lo
    # dibuja tal cual, y el total de cada nivel se calcula acá una sola vez en
    # lugar de repetir la lógica de agregación en JavaScript.
    def bandeja_mensual
      sql = QueriesService.format(
        QueriesService::Q_PAGOS_BANDEJA_MENSUAL,
        desde: desde_param, hasta: hasta_param,
        filtro: QueriesService.pagos_filtro(iso_pais, params[:ciudad].to_s.strip),
      )
      filas = ch.query(sql, timeout: 300)

      # mes → país → [tipos]
      por_mes = filas.group_by { |r| r["mes"].to_s }.map do |mes, del_mes|
        paises = del_mes.group_by { |r| r["pais_nombre"].to_s }.map do |pais, del_pais|
          tipos = del_pais.map { |r| armar_bloque_pago(r) }
                          .sort_by { |t| ORDEN_TIPOS_PAGO.index(t[:tipo]) || 99 }
          { pais: pais, total_pais: consolidar_pagos(tipos).merge(tipo: pais), tipos: tipos }
        end.sort_by { |p| -p[:total_pais][:total] }

        { mes: mes,
          etiqueta: etiqueta_mes(mes),
          total_mes: consolidar_pagos(paises.flat_map { |p| p[:tipos] }).merge(tipo: mes),
          paises: paises }
      end.sort_by { |m| m[:mes] }.reverse

      render json: limpiar({
        ok: true, desde: desde_param, hasta: hasta_param,
        pais_filtro: pais_param,
        meses: por_mes,
      })
    rescue => e
      Rails.logger.error("[PagosController#bandeja_mensual] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/pagos/bandeja_detalle?desde=&hasta=&tipo=TC&ver=bandeja&pais=&ciudad=
    # v3.3.130 — El detalle servicio por servicio detrás de cada tarjeta.
    #
    # `ver` acota qué se lista. Por defecto SOLO los de bandeja: son los
    # accionables y los que explican las cifras de la tarjeta. "todos" existe
    # pero va tapado a LIMITE_DETALLE, porque un tipo como TC tiene miles de
    # servicios y volcarlos al navegador lo cuelga.
    #
    # ⚠️ `tipo` y `ver` se validan contra lista blanca: entran en el SQL por
    # interpolación (los placeholders de QueriesService no son bind params).
    LIMITE_DETALLE = 2_000
    VISTAS_DETALLE = {
      "bandeja"       => "AND flag_bandeja = 1",
      "fraude"        => "AND flag_fraude = 1",
      "mala_practica" => "AND flag_bandeja = 1 AND flag_lejos = 1 AND flag_mala_practica = 1 AND flag_fraude = 0",
      "zona_gris"     => "AND flag_bandeja = 1 AND flag_lejos = 1 AND flag_zona_gris = 1 AND flag_fraude = 0",
      "lejos_sin_marcar" => "AND flag_bandeja = 1 AND flag_lejos = 1 AND flag_lejos_real = 1 AND flag_fraude = 0",
      "todos"         => "",
    }.freeze

    def bandeja_detalle
      tipo = params[:tipo].to_s.strip.upcase
      unless ORDEN_TIPOS_PAGO.include?(tipo)
        return render(json: { ok: false, error: "Tipo de pago inválido: #{tipo}" }, status: :bad_request)
      end
      ver = params[:ver].to_s.strip.downcase
      ver = "bandeja" unless VISTAS_DETALLE.key?(ver)

      sql = QueriesService.format(
        QueriesService::Q_PAGOS_BANDEJA_DETALLE,
        desde: desde_param, hasta: hasta_param,
        filtro: QueriesService.pagos_filtro(iso_pais, params[:ciudad].to_s.strip),
        tipo: tipo,
        filtro_clasificacion: VISTAS_DETALLE[ver],
        limite: LIMITE_DETALLE,
      )
      filas = ch.query(sql, timeout: 300)

      render json: limpiar({
        ok: true, tipo: tipo, ver: ver,
        desde: desde_param, hasta: hasta_param,
        total: filas.size,
        truncado: filas.size >= LIMITE_DETALLE,
        limite: LIMITE_DETALLE,
        filas: filas.map { |r|
          {
            booking_id:    r["booking_id"].to_s,
            fecha:         r["fecha"].to_s,
            ciudad:        r["ciudad"].to_s,
            pais:          r["pais"].to_s,
            monto:         r["monto"].to_f,
            en_bandeja:    r["en_bandeja"].to_i == 1,
            novedades:     r["novedades"].to_s,
            clasificacion: r["clasificacion"].to_s,
            razon_fraude:  r["razon_fraude"].to_s,
            status_cd:     r["status_cd"].to_i,
            monto_original: r["monto_original"].to_f,
            distancia_m:   r["distancia_m"].nil? ? nil : r["distancia_m"].to_i,
            pagado:        r["pagado"].to_i == 1,
            minutos_pago:  r["minutos_pago"].nil? ? nil : r["minutos_pago"].to_i,
          }
        },
      })
    rescue => e
      Rails.logger.error("[PagosController#bandeja_detalle] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/pagos/tiempos?desde=&hasta=&pais=&ciudad=
    # v3.3.128 — Entrega 2: tiempos de pago e Indicador de Gestión de Monitoreo,
    # SOLO sobre servicios de bandeja. Comparte el CTE con #bandeja
    # (PAGOS_BANDEJA_CTE), así que ambos clasifican idéntico por construcción.
    #
    # tiempo de pago = primer pago al piloto − finalización del servicio (rend_at)
    #
    # Indicador: "gestionado" = pagado en ≤ 24 h. Del denominador se sacan los
    # servicios que entraron a bandeja sábado o domingo (no deben castigar al
    # equipo) y los que aún no vencen — un servicio sin pago que terminó hace
    # 3 horas todavía está en plazo.
    def tiempos
      desde = desde_param
      hasta = hasta_param
      sql = QueriesService.format(
        QueriesService::Q_PAGOS_TIEMPOS,
        desde: desde, hasta: hasta,
        filtro: QueriesService.pagos_filtro(iso_pais, params[:ciudad].to_s.strip),
      )
      filas = ch.query(sql, timeout: 300)

      por_tipo = filas.each_with_object({}) { |r, h| h[r["tipo_pago"].to_s] = armar_bloque_tiempo(r) }
      tipos = ORDEN_TIPOS_PAGO.map { |t| por_tipo[t] || armar_bloque_tiempo({ "tipo_pago" => t }) }

      render json: limpiar({
        ok: true, desde: desde, hasta: hasta,
        pais_filtro: pais_param,
        por_tipo:    tipos,
        consolidado: consolidar_tiempos(tipos, filas),
      })
    rescue => e
      Rails.logger.error("[PagosController#tiempos] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end

    # GET /api/pagos_stats?desde=&hasta=
    def stats
      sql = QueriesService.format(
        QueriesService::Q_PAGOS_STATS,
        desde: desde_param, hasta: hasta_param
      )
      rows = ch.query(sql)
      total  = rows.sum { |r| r["total_servicios"].to_i }
      monto  = rows.sum { |r| r["monto_total_cop"].to_f }
      render json: limpiar({
        ok: true,
        desde: desde_param, hasta: hasta_param,
        resumen: { total: total, monto: monto },
        por_pais_medio: rows,
      })
    rescue => e
      Rails.logger.error("[PagosController#stats] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ⚠️ enviar_email DEBE quedar ANTES de `private`: en Rails un método
    # privado no es una acción enrutable. Estuvo debajo y la ruta
    # POST /api/pagos/enviar_email devolvía 404 — el botón "Enviar por
    # email" del módulo no funcionaba. Verificado contra producción:
    # /api/pagos/tc da 401 (existe) y este daba 404 (no existía).
    # POST /api/pagos/enviar_email — v3.3.21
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
      ciudad   = params[:ciudad].to_s.strip
      tipo     = params[:tipo].to_s == "promo" ? "promo" : "tc"
      usuario  = current_usuario.to_s

      return render(json: { ok: false, error: "Tenés que ingresar al menos un destinatario en 'Para'." }, status: :bad_request) if to_list.empty?
      _v, invalids = BackgroundMailerHelper.split_validos(to_list + cc_list + bcc_list)
      return render(json: { ok: false, error: "Email(s) inválido(s): #{invalids.join(', ')}" }, status: :bad_request) if invalids.any?

      BackgroundMailerHelper.run("Pagos") do
        xlsx = Api::ExportarController.build_pagos_xlsx(desde, hasta, iso, ciudad, tipo, ch)
        label = tipo == "promo" ? "PromoCode" : "Tarjeta Crédito"
        filename = "Picap_Pagos_#{tipo}_#{desde}_#{hasta}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.xlsx"
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? "Reporte Pagos #{label} · #{desde} → #{hasta}" : asunto,
          html: html_email_pagos(label, desde, hasta, pais, mensaje, usuario),
          attachment_bytes: xlsx[:data], attachment_filename: filename,
        )
      end

      render json: { ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
                     mensaje: "Reporte en proceso. El email llegará en unos minutos." }, status: :accepted
    rescue => e
      Rails.logger.error("[PagosController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    MESES_ES = %w[Enero Febrero Marzo Abril Mayo Junio Julio Agosto
                  Septiembre Octubre Noviembre Diciembre].freeze

    private

    # "2026-07" → "Julio 2026". El front no arma nombres de mes: hacerlo en
    # JavaScript obligaría a duplicar el arreglo de meses en español.
    def etiqueta_mes(mes)
      anio, num = mes.to_s.split("-")
      idx = num.to_i - 1
      return mes.to_s unless idx.between?(0, 11)
      "#{MESES_ES[idx]} #{anio}"
    end

    # Normaliza una fila de Q_PAGOS_BANDEJA y le agrega los porcentajes que pide
    # el tablero. Los denominadores NO son intercambiables:
    #   pct_bandeja → sobre el total del tipo ("cuánto de lo mío cayó a revisión")
    #   pct_fraude  → sobre la BANDEJA, no sobre el total. Es la fórmula que pidió
    #                 Monitoreo: (servicios fraudulentos / servicios en bandeja).
    #                 Sobre el total daría siempre un número cercano a cero y no
    #                 diría nada del trabajo de revisión.
    # v3.3.133: suma las métricas de las filas de un mismo tipo de pago. Con el
    # GROUP BY por composicion, un tipo puede venir en varias filas (el HÍBRIDO
    # trae una por combinación de fuentes). Se suman todas las columnas menos
    # las dos de agrupación, así que agregar una métrica a METRICAS_BANDEJA no
    # obliga a tocar esto.
    NO_SUMABLES = %w[tipo_pago composicion].freeze

    def sumar_metricas(filas)
      filas.each_with_object({ "tipo_pago" => filas.first["tipo_pago"] }) do |r, acc|
        r.each do |k, v|
          next if NO_SUMABLES.include?(k)
          acc[k] = acc[k].to_f + v.to_f
        end
      end
    end

    # Desglose por composición del pago, de mayor a menor. En TC y PICASH es una
    # sola entrada (la fuente única) y el front no la dibuja; en el HÍBRIDO es el
    # detalle de qué se combinó con qué.
    def desglose_composicion(filas)
      filas.map { |r|
        {
          combinacion: r["composicion"].to_s,
          total:       r["total"].to_i,
          monto:       r["monto_total"].to_f,
          bandeja:     r["bandeja"].to_i,
          monto_bandeja: r["monto_bandeja"].to_f,
          fraude:      r["fraude"].to_i,
          valor_evitado: r["valor_evitado"].to_f,
          # Cómo se repartió el valor en bandeja de esta combinación.
          valor_medios: valores_medios(r, "vb"),
        }
      }.reject { |c| c[:combinacion].empty? || c[:total].zero? }
       .sort_by { |c| -c[:total] }
    end

    # Valor por medio de pago (prefijo vb_ = bandeja, vf_ = fraude). El
    # promocode es saldo de billetera: en vf_/ve_ ya viene dentro de picash.
    def valores_medios(r, prefijo)
      {
        "TC"        => r["#{prefijo}_tc"].to_f,
        "Pica$h"    => r["#{prefijo}_picash"].to_f,
        "Promocode" => r["#{prefijo}_promo"].to_f,
        "Efectivo"  => r["#{prefijo}_efectivo"].to_f,
        "Sin identificar" => r["#{prefijo}_sin_id"].to_f,
      }.reject { |_, v| v.zero? }
    end

    # Consolidado: el valor caído en bandeja y el de los fraudes, repartidos por
    # medio. Suman monto_bandeja / la tarifa de los fraudes (no se superponen).
    def desglose_medios(filas)
      t = sumar_metricas(filas.empty? ? [{ "tipo_pago" => "" }] : filas)
      {
        valor_bandeja_medios: valores_medios(t, "vb"),
        valor_fraude_medios:  valores_medios(t, "vf").tap { |h| h.delete("Promocode") },
        fraude_medios: {
          "TC" => t["nf_tc"].to_i, "Pica$h" => t["nf_picash"].to_i, "Efectivo" => t["nf_efectivo"].to_i,
        }.reject { |_, v| v.zero? },
      }
    end

    # Tarjeta de un MEDIO (TC o PICASH) sobre lo caído en bandeja: servicios
    # donde participa y cuánto del valor aportó, partido en "solo ese medio"
    # (tipo_pago = medio) y "dentro de un pago mixto" (tipo_pago = HÍBRIDO).
    # Los porcentajes de fraude y mala práctica son sobre SUS servicios en bandeja.
    def bloque_medio(filas, clave, tipo_puro)
      sum = ->(rs, k) { rs.sum { |r| r[k].to_f } }
      solo   = filas.select { |r| r["tipo_pago"].to_s == tipo_puro }
      mixto  = filas.select { |r| r["tipo_pago"].to_s == "HÍBRIDO" }
      vb     = ->(rs) { clave == "picash" ? sum.(rs, "vb_picash") + sum.(rs, "vb_promo") : sum.(rs, "vb_#{clave}") }
      n_band = sum.(filas, "nb_#{clave}").to_i
      v_band = vb.(filas)
      total_bandeja = sum.(filas, "monto_bandeja")
      pct = ->(n, base) { base.positive? ? (n.to_f / base * 100).round(1) : 0.0 }
      nf  = sum.(filas, "nf_#{clave}").to_i
      nmp = sum.(filas, "nmp_#{clave}").to_i
      {
        bandeja:          n_band,
        valor_bandeja:    v_band,
        pct_valor_bandeja: pct.(v_band, total_bandeja),
        solo:             sum.(solo, "nb_#{clave}").to_i,
        valor_solo:       vb.(solo),
        mixto:            sum.(mixto, "nb_#{clave}").to_i,
        valor_mixto:      vb.(mixto),
        fraude:           nf,
        pct_fraude:       pct.(nf, n_band),
        valor_fraude:     sum.(filas, "vf_#{clave}"),
        valor_evitado:    sum.(filas, "ve_#{clave}"),
        mala_practica:    nmp,
        pct_mala_practica: pct.(nmp, n_band),
        valor_mala_practica: sum.(filas, "vmp_#{clave}"),
      }
    end

    def armar_bloque_pago(r)
      total   = r["total"].to_i
      bandeja = r["bandeja"].to_i
      pct = ->(n, base) { base.positive? ? (n.to_f / base * 100).round(1) : 0.0 }

      {
        tipo:                 r["tipo_pago"].to_s,
        total:                total,
        monto_total:          r["monto_total"].to_f,
        bandeja:              bandeja,
        monto_bandeja:        r["monto_bandeja"].to_f,
        pct_bandeja:          pct.(bandeja, total),
        # ⭐ Fraude = marcación real del equipo (fraud_booking / status 302).
        fraude:                r["fraude"].to_i,
        fraude_dropoff:        r["fraude_dropoff"].to_i,
        valor_evitado:         r["valor_evitado"].to_f,
        n_valor_evitado:       r["n_valor_evitado"].to_i,
        valor_evitado_dropoff: r["valor_evitado_dropoff"].to_f,
        pct_fraude:            pct.(r["fraude"].to_i, bandeja),
        # Contexto de la bandeja — NO son veredictos.
        novedad_lejos_destino: r["novedad_lejos_destino"].to_i,
        lejos_sin_marcar:      r["lejos_sin_marcar"].to_i,
        monto_lejos_sin_marcar: r["monto_lejos_sin_marcar"].to_f,
        zona_gris:             r["zona_gris"].to_i,
        monto_zona_gris:       r["monto_zona_gris"].to_f,
        sin_gps:               r["sin_gps"].to_i,
        mala_practica:        r["mala_practica"].to_i,
        monto_mala_practica:  r["monto_mala_practica"].to_f,
        pct_mala_practica:    pct.(r["mala_practica"].to_i, bandeja),
        pagados:              r["pagados"].to_i,
        mayores_40k:          r["mayores_40k"].to_i,
        monto_mayores_40k:    r["monto_mayores_40k"].to_f,
      }
    end

    # Normaliza una fila de Q_PAGOS_TIEMPOS. Los minutos se entregan también en
    # horas porque es la unidad en la que Monitoreo lee esto ("50 horas", no
    # "3.002 minutos").
    def armar_bloque_tiempo(r)
      base = r["base_gestion"].to_i
      gest = r["gestionados"].to_i
      h = ->(m) { r[m].nil? ? nil : (r[m].to_f / 60).round(1) }

      {
        tipo:            r["tipo_pago"].to_s,
        bandeja:         r["bandeja"].to_i,
        con_pago:        r["con_pago"].to_i,
        sin_pago:        r["sin_pago"].to_i,
        prom_min:        r["prom_min"].to_i,
        prom_h:          h.("prom_min"),
        mediana_min:     r["mediana_min"].to_i,
        mediana_h:       h.("mediana_min"),
        min_min:         r["min_min"].to_i,
        min_h:           h.("min_min"),
        max_min:         r["max_min"].to_i,
        max_h:           h.("max_min"),
        rangos: {
          "0-2 h"    => r["r_0_2h"].to_i,
          "2-6 h"    => r["r_2_6h"].to_i,
          "6-12 h"   => r["r_6_12h"].to_i,
          "12-24 h"  => r["r_12_24h"].to_i,
          "+24 h"    => r["r_mas_24h"].to_i,
        },
        # Indicador de Gestión de Monitoreo.
        base_gestion:    base,
        gestionados:     gest,
        excluidos_finde: r["excluidos_finde"].to_i,
        pct_gestion:     base.positive? ? (gest.to_f / base * 100).round(1) : 0.0,
      }
    end

    # Consolidado de tiempos. ⚠️ Los promedios y las medianas NO se pueden sumar
    # ni promediar entre tipos: hay que recalcularlos sobre el total. Como la
    # query ya agregó por tipo, acá se hace un promedio PONDERADO por la cantidad
    # de servicios con pago, que es lo correcto para el promedio. La mediana
    # consolidada no es derivable de las medianas por tipo, así que se omite en
    # vez de publicar un número inventado; el mínimo y el máximo sí son exactos.
    def consolidar_tiempos(tipos, filas)
      con_pago = tipos.sum { |t| t[:con_pago] }
      base     = tipos.sum { |t| t[:base_gestion] }
      gest     = tipos.sum { |t| t[:gestionados] }
      pond     = tipos.sum { |t| t[:prom_min].to_i * t[:con_pago].to_i }
      mins     = filas.map { |r| r["min_min"].to_i }.reject(&:zero?)
      rangos   = tipos.map { |t| t[:rangos] }.reduce({}) { |acc, r| acc.merge(r) { |_, a, b| a + b } }

      {
        tipo:            "CONSOLIDADO",
        bandeja:         tipos.sum { |t| t[:bandeja] },
        con_pago:        con_pago,
        sin_pago:        tipos.sum { |t| t[:sin_pago] },
        prom_min:        con_pago.positive? ? (pond.to_f / con_pago).round : 0,
        prom_h:          con_pago.positive? ? (pond.to_f / con_pago / 60).round(1) : 0.0,
        mediana_min:     nil,   # no derivable de las medianas por tipo
        mediana_h:       nil,
        min_min:         mins.min.to_i,
        min_h:           mins.min.to_i.fdiv(60).round(1),
        max_min:         filas.map { |r| r["max_min"].to_i }.max.to_i,
        max_h:           filas.map { |r| r["max_min"].to_i }.max.to_i.fdiv(60).round(1),
        rangos:          rangos,
        base_gestion:    base,
        gestionados:     gest,
        excluidos_finde: tipos.sum { |t| t[:excluidos_finde] },
        pct_gestion:     base.positive? ? (gest.to_f / base * 100).round(1) : 0.0,
      }
    end

    # Vista consolidada: suma los tipos y RECALCULA los porcentajes sobre los
    # totales sumados. Promediar los porcentajes de cada tipo daría mal — un tipo
    # con 3 servicios pesaría igual que uno con 200.000.
    def consolidar_pagos(tipos)
      suma = ->(k) { tipos.sum { |t| t[k] } }
      total   = suma.(:total)
      bandeja = suma.(:bandeja)
      pct = ->(n, base) { base.positive? ? (n.to_f / base * 100).round(1) : 0.0 }

      {
        tipo:                 "CONSOLIDADO",
        total:                total,
        monto_total:          suma.(:monto_total),
        bandeja:              bandeja,
        monto_bandeja:        suma.(:monto_bandeja),
        pct_bandeja:          pct.(bandeja, total),
        fraude:                suma.(:fraude),
        fraude_dropoff:        suma.(:fraude_dropoff),
        valor_evitado:         suma.(:valor_evitado),
        n_valor_evitado:       suma.(:n_valor_evitado),
        valor_evitado_dropoff: suma.(:valor_evitado_dropoff),
        pct_fraude:            pct.(suma.(:fraude), bandeja),
        novedad_lejos_destino: suma.(:novedad_lejos_destino),
        lejos_sin_marcar:      suma.(:lejos_sin_marcar),
        monto_lejos_sin_marcar: suma.(:monto_lejos_sin_marcar),
        zona_gris:             suma.(:zona_gris),
        monto_zona_gris:       suma.(:monto_zona_gris),
        sin_gps:               suma.(:sin_gps),
        mala_practica:        suma.(:mala_practica),
        monto_mala_practica:  suma.(:monto_mala_practica),
        pct_mala_practica:    pct.(suma.(:mala_practica), bandeja),
        pagados:              suma.(:pagados),
        mayores_40k:          suma.(:mayores_40k),
        monto_mayores_40k:    suma.(:monto_mayores_40k),
      }
    end

    def render_pagos(tipo)
      desde    = desde_param
      hasta    = hasta_param
      pais_iso = iso_pais
      ciudad   = params[:ciudad].to_s.strip
      filtro   = QueriesService.pagos_filtro(pais_iso, ciudad)

      queries = if tipo == :tc
        {
          kpis:     QueriesService::Q_TC_KPIS,
          trend:    QueriesService::Q_TC_TREND,
          ciudades: QueriesService::Q_TC_CIUDADES,
          duo:      QueriesService::Q_TC_DUO,
        }
      else
        {
          kpis:     QueriesService::Q_PROMO_KPIS,
          trend:    QueriesService::Q_PROMO_TREND,
          ciudades: QueriesService::Q_PROMO_CIUDADES,
          duo:      QueriesService::Q_PROMO_DUO,
        }
      end

      # Ejecuta cada query con rescue aislado — si una rompe, el panel sigue
      data = {}
      queries.each do |key, sql_tpl|
        begin
          sql = QueriesService.format(sql_tpl, desde: desde, hasta: hasta, filtro: filtro)
          data[key] = ch.query(sql)
        rescue => e
          Rails.logger.warn("[PagosController##{tipo}/#{key}] #{e.message[0,200]}")
          data[key] = []
        end
      end

      kpi_row = data[:kpis].first || {}

      render json: limpiar({
        ok: true,
        desde: desde, hasta: hasta,
        pais_filtro: pais_param,
        kpis: {
          total:         kpi_row["total"].to_i,
          ok:            kpi_row["ok"].to_i,
          mala_practica: kpi_row["mala_practica"].to_i,
          fraude:        kpi_row["fraude"].to_i,
          monto_mp:      kpi_row["monto_mp"].to_f,
          monto_fraude:  kpi_row["monto_fraude"].to_f,
          monto_total:   kpi_row["monto_total"].to_f,
        },
        trend: data[:trend].map { |r|
          { fecha:         r["fecha"].to_s[0, 10],
            ok:            r["ok"].to_i,
            mala_practica: r["mala_practica"].to_i,
            fraude:        r["fraude"].to_i }
        },
        ciudades: data[:ciudades].map { |r|
          { ciudad:        r["ciudad"].to_s,
            pais:          r["pais"].to_s,
            total:         r["total"].to_i,
            mala_practica: r["mala_practica"].to_i,
            fraude:        r["fraude"].to_i }
        },
        duo: data[:duo].map { |r|
          { driver_id:    r["driver_id"].to_s,
            passenger_id: r["passenger_id"].to_s,
            servicios:    r["servicios"].to_i,
            monto_total:  r["monto_total"].to_f,
            n_fraude:     r["n_fraude"].to_i,
            n_mp:         r["n_mp"].to_i }
        },
      })
    rescue => e
      Rails.logger.error("[PagosController##{tipo}] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n"))
      render_error_publico(e)
    end


    private

    def html_email_pagos(label, desde, hasta, pais, mensaje_usuario, usuario)
      msj_html = MensajeEmailService.bloque(mensaje_usuario)
      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;margin:0;padding:0;background:#EFF6FF;color:#1F2937">
          <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background:#EFF6FF;padding:20px 0"><tr><td align="center">
            <table cellpadding="0" cellspacing="0" border="0" width="620" style="background:#fff;border-radius:8px;overflow:hidden;box-shadow:0 2px 8px rgba(0,0,0,0.08)">
              <tr><td style="background:linear-gradient(90deg,#1d4ed8,#1e3a8a);padding:24px 28px;color:#fff">
                <div style="font-size:20px;font-weight:700">💳 Reporte Pagos #{label}</div>
                <div style="font-size:12px;opacity:0.92;margin-top:4px">Período: #{desde} → #{hasta} · País: #{pais.to_s.empty? ? 'Todos' : pais}</div>
              </td></tr>
              <tr><td style="padding:28px">
                <p style="margin:0 0 16px;font-size:14px">Hola,</p>
                <p style="margin:0 0 16px;font-size:14px;line-height:1.5">Te compartimos el reporte de pagos #{label}. El Excel adjunto contiene 4 hojas: <strong>Resumen</strong>, <strong>Tendencia diaria</strong>, <strong>Top Ciudades</strong> y <strong>Pares Driver+Pasajero</strong> sospechosos.</p>
                #{msj_html}
                <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">📎 Excel adjunto. Análisis en vivo en <a href="https://monitoring.picap.io" style="color:#1d4ed8">monitoring.picap.io</a> → Pagos.</p>
              </td></tr>
              <tr><td style="background:#F9FAFB;padding:12px 28px;text-align:center;color:#6B7280;font-size:11px;border-top:1px solid #E5E7EB">
                <strong style="color:#1d4ed8">Picap Monitoreo</strong> · #{Time.now.strftime('%d/%m/%Y %H:%M')} · Por: #{ERB::Util.h(usuario)}
              </td></tr>
            </table>
          </td></tr></table>
        </body></html>
      HTML
    end
  end
end
