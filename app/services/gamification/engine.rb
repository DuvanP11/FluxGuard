# app/services/gamification/engine.rb — motor del Score Operacional de Pilotos.
#
# Port 1:1 de `score/engine.py` del repo Gamification_SU (DuvanP11/Gamification_SU,
# ~/dev/piloto-score). La metodología completa está en docs/METODOLOGIA.md de ese repo;
# acá se conserva la MISMA estructura y los MISMOS nombres para poder comparar los dos
# motores número a número (lo que se hizo al integrarlo, 2026-09-16, sobre data/*.csv).
# Si se cambia una fórmula, se cambia en los dos.
#
# Funciones PURAS: reciben datos ya agregados + parámetros (config/gamification/*.yaml)
# y devuelven un resultado explicable.
#   1. sub_scores          : una por variable, 0–5 o nil (nil = no aplica / sin dato).
#   2. score_comportamental: cuenta de confianza (base + mejor − peor).
#   3. aplicar_reglas      : gate de riesgo (bloqueo / tope / alerta), nunca puntos.
#   4. evaluar             : score, banda, confianza, estado, cupo y desglose.
require "date"

module Gamification
  module Engine
    TIPOS = %w[B2B RENT B2C].freeze
    EVENTOS = %w[suspension_piloto suspension_pasajero invitacion_pibox invitacion_rent expulsion baneo_imei conducta_inapropiada].freeze
    BASE = %w[finalizados antiguedad].freeze
    MIXTAS = %w[sin_novedades recaudo_24h recaudo_entregado alto_valor cumplimiento_reservas calificacion_pasajero].freeze
    NEGATIVAS = (EVENTOS + %w[activacion_express cancelacion_piloto]).freeze

    # ── entradas ────────────────────────────────────────────────────────────
    Evento = Struct.new(:tipo, :fecha, :activo, :severidad, :subtipo) do
      def initialize(tipo, fecha, activo = false, severidad = nil, subtipo = "")
        super
      end
    end

    Recaudo = Struct.new(:fecha_recaudo, :fecha_abono, :monto, :fecha_saldado, :booking_id) do
      def initialize(fecha_recaudo, fecha_abono = nil, monto = nil, fecha_saldado = nil, booking_id = "")
        super
      end

      # Un abono dentro del primer minuto es "en el momento".
      def no_abonado_en_el_momento(tolerancia_min = 1.0)
        fecha_abono.nil? || (fecha_abono - fecha_recaudo) > tolerancia_min * 60
      end

      def fecha_cierre
        fecha_saldado.nil? ? fecha_abono : fecha_saldado
      end
    end

    class Documentos
      CAMPOS = %i[licencia_estado licencia_vence licencia_categorias runt_driver_state runt_mssg runt_consultado
                  policia_pendientes policia_consultado policia_recheck_nuevo policia_recheck_fecha soat_vence tecno_vence].freeze
      attr_accessor(*CAMPOS)

      def initialize(attrs = {})
        @licencia_estado = ""; @licencia_categorias = ""; @runt_mssg = ""
        attrs.each { |k, v| public_send("#{k}=", v) }
      end
    end

    class Metricas
      CAMPOS = %i[piloto_id tipo nombre caso driver_id passenger_id activado_piloto activado_pasajero
                  calif_gamification gamif_puntos gamif_final calif_app activacion_express dias_antiguedad
                  n_finalizados n_cancel_piloto n_cancel_pasajero n_cancel_plataforma n_otros_atribuibles
                  n_sin_novedad_a_tiempo n_alto_valor n_alto_valor_ok
                  n_res_cumplidas n_res_incumplidas_atrib n_res_cancel_atrib n_res_no_atrib
                  vc_n_cancel_piloto vc_n_finalizados vc_n_otros_atribuibles vc_n_no_atribuibles
                  vn_n_finalizados vn_n_sin_novedad_a_tiempo n_calificados suma_calificaciones ultimo_servicio
                  eventos recaudos documentos reglas_activas].freeze
      attr_accessor(*CAMPOS)

      def initialize(attrs = {})
        @nombre = ""; @caso = ""; @driver_id = ""; @passenger_id = ""
        @n_finalizados = 0; @n_cancel_piloto = 0; @n_cancel_pasajero = 0; @n_cancel_plataforma = 0; @n_otros_atribuibles = 0
        @eventos = []; @recaudos = []; @reglas_activas = []
        attrs.each { |k, v| public_send("#{k}=", v) }
      end

      def n_aplicables
        n_finalizados + n_cancel_piloto + n_otros_atribuibles
      end

      def n_totales
        n_aplicables + n_cancel_pasajero + n_cancel_plataforma
      end
    end

    module_function

    # ── primitivas ──────────────────────────────────────────────────────────
    def clip(x, lo, hi)
      [lo, [hi, x].min].max
    end

    def rampa(x, x_score0, x_score5, score_max = 5.0)
      raise ArgumentError, "rampa: x_score0 y x_score5 no pueden ser iguales" if x_score5 == x_score0
      score_max * clip((x - x_score0).to_f / (x_score5 - x_score0), 0.0, 1.0)
    end

    def tasa_ajustada(x, n, p0, m)
      raise ArgumentError, "tasa_ajustada: x=#{x} n=#{n} inválidos" if n < 0 || x < 0 || x > n
      (x + m * p0).to_f / (n + m)
    end

    def decaimiento(edad_dias, semivida_dias)
      edad_dias = 0.0 if edad_dias < 0
      0.5**(edad_dias.to_f / semivida_dias)
    end

    def sub_score_evento(carga, tope, score_max = 5.0)
      score_max * (1.0 - clip(carga.to_f / tope, 0.0, 1.0))
    end

    def sub_score_volumen(n, n_ref, score_max = 5.0)
      return 0.0 if n <= 0
      score_max * clip(Math.log(1 + n) / Math.log(1 + n_ref), 0.0, 1.0)
    end

    # Horas entre inicio y fin SIN sábados ni domingos. `inicio`/`fin` son Time.
    def horas_habiles(inicio, fin)
      return 0.0 if fin <= inicio
      total = 0.0
      t = inicio
      while t < fin
        siguiente_dia = Time.new(t.year, t.month, t.day) + 86_400
        tramo_fin = [fin, siguiente_dia].min
        total += (tramo_fin - t) / 3600.0 if t.wday.between?(1, 5)
        t = tramo_fin
      end
      total
    end

    # ── acceso a parámetros ─────────────────────────────────────────────────
    def p_(params, *ruta, tipo: nil)
      v = params
      ruta.each { |k| v = v[k] }
      v.is_a?(Hash) && tipo && v.key?(tipo) ? v[tipo] : v
    end

    def c_(cfg, clave, tipo)
      v = cfg[clave]
      v.is_a?(Hash) ? v[tipo] : v
    end

    def fecha_de(v)
      case v
      when Date then v
      when String then v.empty? ? nil : Date.parse(v[0, 10])
      end
    end

    # ── sub-scores ──────────────────────────────────────────────────────────
    def sub_scores(m, params, hoy)
      g = params["general"]
      smax = g["score_max"].to_f
      out = {}
      aplica = params["aplicabilidad"]
      no = ->(var, motivo) { out[var] = { "score" => nil, "motivo" => motivo } }

      # 1) Eventos negativos: carga con decaimiento
      EVENTOS.each do |var|
        unless aplica[var].include?(m.tipo)
          no.call(var, "no_aplica"); next
        end
        cfg = params["eventos"][var]
        evs = m.eventos.select { |e| e.tipo == var }
        desde = fecha_de(cfg["desde"])
        edades = []
        carga = 0.0
        evs.each do |e|
          edad = (hoy - e.fecha).to_i
          next if edad > g["ventana_eventos_dias"] || (desde && e.fecha < desde)
          sev = e.severidad
          sev = (cfg["severidad_por_subtipo"] || {}).fetch(e.subtipo, cfg["severidad"]) if sev.nil?
          edades << edad
          carga += sev * (cfg["semivida_dias"] ? decaimiento(edad, cfg["semivida_dias"]) : 1.0)
        end
        out[var] = { "score" => sub_score_evento(carga, cfg["tope"], smax),
                     "detalle" => { "n_eventos" => evs.size, "en_ventana" => edades.size, "carga" => carga.round(3),
                                    "tope" => cfg["tope"], "desde" => desde && desde.iso8601,
                                    "sin_decaimiento" => !cfg["semivida_dias"], "edades_dias" => edades } }
      end

      # 1b) Antigüedad como piloto (positiva, saturante)
      var = "antiguedad"
      dias_p = m.activado_piloto ? (hoy - m.activado_piloto).to_i : m.dias_antiguedad
      if !aplica.fetch(var, []).include?(m.tipo)
        no.call(var, "no_aplica")
      elsif dias_p.nil?
        no.call(var, "sin_dato")
      else
        dias_p = [0, dias_p].max
        ref = p_(params, "volumen", "antiguedad", "dias_ref", tipo: m.tipo)
        out[var] = { "score" => smax * clip(dias_p.to_f / ref, 0.0, 1.0),
                     "detalle" => { "dias" => dias_p, "dias_ref" => ref,
                                    "desde" => m.activado_piloto ? m.activado_piloto.iso8601 : "registro" } }
      end

      # 1c) Activación express (penalización que se apaga con semivida)
      var = "activacion_express"
      if !aplica.fetch(var, []).include?(m.tipo)
        no.call(var, "no_aplica")
      elsif m.activacion_express.nil?
        no.call(var, "sin_dato")
      elsif m.activacion_express.zero?
        out[var] = { "score" => smax, "detalle" => { "express" => 0 } }
      else
        cfg = params["eventos"][var]
        edad = [0, dias_p || 0].max
        carga = decaimiento(edad, cfg["semivida_dias"])
        out[var] = { "score" => sub_score_evento(carga, cfg["tope"], smax),
                     "detalle" => { "express" => 1, "dias_desde_activacion" => edad, "carga" => carga.round(3), "tope" => cfg["tope"] } }
      end

      # 2) Cancelación propia (tasa, menos es mejor)
      var = "cancelacion_piloto"
      c = params["tasas"][var]
      if !m.vc_n_cancel_piloto.nil?
        xc = m.vc_n_cancel_piloto
        nc = (m.vc_n_finalizados || 0) + xc + (m.vc_n_otros_atribuibles || 0)
        excl = m.vc_n_no_atribuibles || 0
        vent = c["ventana_dias"]
      else
        xc = m.n_cancel_piloto; nc = m.n_aplicables
        excl = m.n_cancel_pasajero + m.n_cancel_plataforma
        vent = g["ventana_tasas_dias"]
      end
      if !aplica[var].include?(m.tipo)
        no.call(var, "no_aplica")
      elsif nc.zero?
        no.call(var, "sin_dato")
      else
        cruda = xc.to_f / nc
        adj = tasa_ajustada(xc, nc, c_(c, "p0", m.tipo), c_(c, "m", m.tipo))
        out[var] = { "score" => rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                     "neutro" => rampa(c_(c, "p0", m.tipo), c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                     "detalle" => { "x" => xc, "n" => nc, "ventana_dias" => vent, "referencia_p0" => c_(c, "p0", m.tipo),
                                    "tasa_cruda" => cruda.round(4), "tasa_ajustada" => adj.round(4),
                                    "excluidos_no_atribuibles" => excl } }
      end

      # 3) Finalizados: volumen / experiencia (saturante)
      var = "finalizados"
      if !aplica[var].include?(m.tipo)
        no.call(var, "no_aplica")
      elsif m.n_aplicables.zero?
        no.call(var, "sin_dato")
      else
        n_ref = p_(params, "volumen", "finalizados", "n_ref", tipo: m.tipo)
        tasa_fin = m.n_finalizados.to_f / m.n_aplicables
        out[var] = { "score" => sub_score_volumen(m.n_finalizados, n_ref, smax),
                     "detalle" => { "n" => m.n_finalizados, "n_ref" => n_ref, "tasa_finalizacion" => tasa_fin.round(4) } }
      end

      # 4) Sin novedades dentro de tiempos (tasa sobre finalizados)
      var = "sin_novedades"
      c = params["tasas"][var]
      if !m.vn_n_sin_novedad_a_tiempo.nil?
        x = m.vn_n_sin_novedad_a_tiempo; n = (m.vn_n_finalizados || 0); vent = c["ventana_dias"]
      else
        x = m.n_sin_novedad_a_tiempo; n = m.n_finalizados; vent = g["ventana_tasas_dias"]
      end
      if !aplica[var].include?(m.tipo)
        no.call(var, "no_aplica")
      elsif x.nil? || n.nil? || n.zero?
        no.call(var, "sin_dato")
      else
        adj = tasa_ajustada(x, n, c_(c, "p0", m.tipo), c_(c, "m", m.tipo))
        out[var] = { "score" => rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                     "neutro" => rampa(c_(c, "p0", m.tipo), c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                     "detalle" => { "x" => x, "n" => n, "ventana_dias" => vent, "referencia_p0" => c_(c, "p0", m.tipo),
                                    "tasa_cruda" => (x.to_f / n).round(4), "tasa_ajustada" => adj.round(4) } }
      end

      # 5) Alto valor declarado (mixta: exposición × desempeño)
      var = "alto_valor"
      if !aplica[var].include?(m.tipo)
        no.call(var, "no_aplica")
      elsif m.n_alto_valor.nil? || m.n_alto_valor.zero? || m.n_alto_valor_ok.nil? || m.n_finalizados.zero?
        no.call(var, "sin_dato")
      else
        c = params["tasas"][var]
        n_av = m.n_alto_valor; ok = m.n_alto_valor_ok
        prop = n_av.to_f / m.n_finalizados
        expo = Math.sqrt(clip(n_av.to_f / c_(c, "n_ref", m.tipo), 0, 1) * clip(prop / c_(c, "prop_ref", m.tipo), 0, 1))
        adj = tasa_ajustada(ok, n_av, c_(c, "p0", m.tipo), c_(c, "m", m.tipo))
        s_neutro = rampa(c_(c, "p0", m.tipo), c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax)
        s_desemp = rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax)
        s = s_neutro + expo * (s_desemp - s_neutro)
        out[var] = { "score" => s, "neutro" => s_neutro, "peso_factor" => expo,
                     "detalle" => { "n_alto_valor" => n_av, "ok" => ok, "proporcion" => prop.round(4),
                                    "exposicion" => expo.round(4), "cumplimiento_ajustado" => adj.round(4),
                                    "score_neutro" => s_neutro.round(3), "score_desempeno" => s_desemp.round(3) } }
      end

      # 6) Recaudo pagado en ≤ 24 h hábiles (B2B) — sólo episodios no abonados en el momento
      var = "recaudo_24h"
      episodios = m.recaudos.select(&:no_abonado_en_el_momento)
      if !aplica[var].include?(m.tipo)
        no.call(var, "no_aplica")
      elsif episodios.empty?
        no.call(var, "sin_dato")
      else
        c = params["tasas"][var]
        lim = c_(c, "limite_horas", m.tipo).to_f
        fds = c.fetch("excluir_fin_de_semana", true)
        ahora = Time.new(hoy.year, hoy.month, hoy.day, 23, 59, 59)
        a_tiempo = tarde = pendientes = vencidos = 0
        horas_list = []
        episodios.each do |rc|
          fin = rc.fecha_abono || ahora
          h = fds ? horas_habiles(rc.fecha_recaudo, fin) : [0.0, (fin - rc.fecha_recaudo) / 3600.0].max
          if rc.fecha_abono.nil?
            pendientes += 1
            vencidos += 1 if h > lim
            horas_list << nil
          else
            horas_list << h.round(1)
            h <= lim ? a_tiempo += 1 : tarde += 1
          end
        end
        n = a_tiempo + tarde + vencidos
        if n.zero?
          no.call(var, "sin_dato")
        else
          adj = tasa_ajustada(a_tiempo, n, c_(c, "p0", m.tipo), c_(c, "m", m.tipo))
          out[var] = { "score" => rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                       "neutro" => rampa(c_(c, "p0", m.tipo), c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                       "detalle" => { "episodios" => episodios.size, "referencia_p0" => c_(c, "p0", m.tipo), "a_tiempo" => a_tiempo,
                                      "tarde" => tarde, "vencidos_sin_pagar" => vencidos, "pendientes_en_plazo" => pendientes - vencidos,
                                      "n" => n, "limite_horas" => lim, "tasa_cruda" => (a_tiempo.to_f / n).round(4),
                                      "tasa_ajustada" => adj.round(4), "horas_por_episodio" => horas_list } }
        end
      end

      # 6b) Recaudo entregado (B2B / B2C): TODOS los recaudos; bien suma, novedad / no pago restan
      var = "recaudo_entregado"
      if !aplica.fetch(var, []).include?(m.tipo)
        no.call(var, "no_aplica")
      elsif m.recaudos.empty?
        no.call(var, "sin_dato")
      else
        c = params["tasas"][var]
        lim = c_(c, "plazo_horas_habiles", m.tipo).to_f
        fds = c.fetch("excluir_fin_de_semana", true)
        w_np = c.fetch("peso_no_pago", 1).to_f
        ahora = Time.new(hoy.year, hoy.month, hoy.day, 23, 59, 59)
        bien = novedad = no_pago = en_plazo = 0
        monto_total = monto_no_pagado = 0.0
        m.recaudos.each do |rc|
          cierre = rc.fecha_cierre
          fin = cierre || ahora
          h = fds ? horas_habiles(rc.fecha_recaudo, fin) : [0.0, (fin - rc.fecha_recaudo) / 3600.0].max
          monto_total += rc.monto || 0.0
          if cierre.nil?
            if h > lim
              no_pago += 1; monto_no_pagado += rc.monto || 0.0
            else
              en_plazo += 1
            end
          elsif h <= lim
            bien += 1
          else
            novedad += 1
          end
        end
        n = bien + novedad + w_np * no_pago
        if n.zero?
          no.call(var, "sin_dato")
        else
          adj = tasa_ajustada(bien, n, c_(c, "p0", m.tipo), c_(c, "m", m.tipo))
          out[var] = { "score" => rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                       "neutro" => rampa(c_(c, "p0", m.tipo), c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                       "detalle" => { "recaudos" => m.recaudos.size, "bien" => bien, "novedad" => novedad, "no_pago" => no_pago,
                                      "en_plazo" => en_plazo, "n" => n, "peso_no_pago" => w_np, "plazo_horas_habiles" => lim,
                                      "ventana_dias" => c["ventana_dias"], "referencia_p0" => c_(c, "p0", m.tipo),
                                      "monto_total" => monto_total.round(2), "monto_no_pagado" => monto_no_pagado.round(2),
                                      "tasa_cruda" => (bien / n).round(4), "tasa_ajustada" => adj.round(4) } }
        end
      end

      # 6c) Calificación del pasajero al piloto (promedio 1–5 suavizado)
      var = "calificacion_pasajero"
      if !aplica.fetch(var, []).include?(m.tipo)
        no.call(var, "no_aplica")
      elsif m.n_calificados.nil? || m.suma_calificaciones.nil? || m.n_calificados <= 0
        no.call(var, "sin_dato")
      else
        c = params["tasas"][var]
        n_cal = m.n_calificados; suma = m.suma_calificaciones.to_f
        p0 = c_(c, "p0", m.tipo).to_f; mm = c_(c, "m", m.tipo).to_f
        prom = suma / n_cal
        adj = (suma + mm * p0) / (n_cal + mm)
        out[var] = { "score" => rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                     "neutro" => rampa(p0, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                     "detalle" => { "n" => n_cal, "suma" => suma, "ventana_dias" => c["ventana_dias"], "referencia_p0" => p0,
                                    "promedio_crudo" => prom.round(3), "promedio_ajustado" => adj.round(3) } }
      end

      # 7) Cumplimiento de reservas (B2B)
      var = "cumplimiento_reservas"
      if !aplica[var].include?(m.tipo)
        no.call(var, "no_aplica")
      else
        cum = m.n_res_cumplidas || 0
        inc = (m.n_res_incumplidas_atrib || 0) + (m.n_res_cancel_atrib || 0)
        n = cum + inc
        if m.n_res_cumplidas.nil? || n.zero?
          no.call(var, "sin_dato")
        else
          c = params["tasas"][var]
          adj = tasa_ajustada(cum, n, c_(c, "p0", m.tipo), c_(c, "m", m.tipo))
          out[var] = { "score" => rampa(adj, c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                       "neutro" => rampa(c_(c, "p0", m.tipo), c_(c, "x_score0", m.tipo), c_(c, "x_score5", m.tipo), smax),
                       "detalle" => { "cumplidas" => cum, "ventana_dias" => c["ventana_dias"], "referencia_p0" => c_(c, "p0", m.tipo),
                                      "incumplidas_atrib" => inc, "n" => n, "no_atribuibles_excluidas" => m.n_res_no_atrib || 0,
                                      "tasa_cruda" => (cum.to_f / n).round(4), "tasa_ajustada" => adj.round(4) } }
        end
      end
      out
    end

    # ── agregación ──────────────────────────────────────────────────────────
    def validar_pesos(pesos_tipo, max_participacion)
      avisos = []
      max_participacion = { "base" => max_participacion, "comportamiento" => max_participacion } unless max_participacion.is_a?(Hash)
      [["base", BASE], ["comportamiento", MIXTAS + NEGATIVAS]].each do |nombre, vars|
        tot = vars.sum { |v| (pesos_tipo[v] || 0).to_f }
        if tot <= 0
          avisos << "la suma de pesos de #{nombre} es 0"; next
        end
        lim = max_participacion.fetch(nombre, 1.0)
        vars.each do |v|
          w = (pesos_tipo[v] || 0).to_f
          if w < 0
            avisos << "peso negativo en #{v}"
          elsif w / tot > lim + 1e-9
            avisos << "#{v} concentra #{(w / tot * 100).round}% de #{nombre} > #{(lim * 100).round}% permitido"
          end
        end
      end
      pesos_tipo.each_key do |k|
        avisos << "peso desconocido: #{k}" unless BASE.include?(k) || MIXTAS.include?(k) || NEGATIVAS.include?(k)
      end
      avisos
    end

    def promedio_ponderado(subs, pesos_tipo, vars)
      num = den = 0.0
      vars.each do |var|
        r = subs[var]
        next if r.nil? || r["score"].nil?
        w = (pesos_tipo[var] || 0).to_f
        next if w <= 0
        num += w * r["score"]; den += w
      end
      [den.zero? ? nil : num / den, den]
    end

    def balance(sub, neutro, score_max = 5.0)
      if sub >= neutro
        score_max - neutro <= 1e-12 ? 0.0 : (sub - neutro) / (score_max - neutro)
      else
        neutro <= 1e-12 ? 0.0 : (sub - neutro) / neutro
      end
    end

    def score_comportamental(subs, pesos_tipo, base_max = 3.5, score_max = 5.0, alpha = 1.0, confianza = 1.0)
      d, den_b = promedio_ponderado(subs, pesos_tipo, BASE)
      return [nil, {}] if d.nil?
      wf = ->(var) { (pesos_tipo[var] || 0).to_f * ((subs[var] || {}).fetch("peso_factor", 1.0)).to_f }
      con_dato = ->(v) { !(subs[v] || {})["score"].nil? }
      den_mix = MIXTAS.select { |v| con_dato.call(v) }.sum { |v| wf.call(v) }
      base_max = score_max if den_mix <= 0
      a = base_max * d / score_max
      contrib = {}
      BASE.each do |var|
        r = subs[var]; w = (pesos_tipo[var] || 0).to_f
        next unless r && !r["score"].nil? && w > 0
        contrib[var] = { "bloque" => "base", "peso_efectivo" => w / den_b, "aporte" => base_max * (w / den_b) * r["score"] / score_max }
      end
      den_all = (MIXTAS + NEGATIVAS).select { |v| con_dato.call(v) }.sum { |v| wf.call(v) }
      bp = bm = 0.0
      (MIXTAS + NEGATIVAS).each do |var|
        r = subs[var]; w = wf.call(var)
        next if r.nil? || r["score"].nil? || w <= 0
        neutro = r.fetch("neutro", score_max)
        b = balance(r["score"], neutro, score_max)
        b = [0.0, b].min if NEGATIVAS.include?(var)
        mixta = MIXTAS.include?(var) && den_mix > 0
        gan = mixta ? (5 - base_max) * confianza * (w / den_mix) * [b, 0.0].max : 0.0
        per = den_all > 0 ? alpha * base_max * (w / den_all) * [-b, 0.0].max : 0.0
        bp += (w / den_mix) * [b, 0.0].max if mixta
        bm += (w / den_all) * [-b, 0.0].max if den_all > 0
        contrib[var] = { "bloque" => MIXTAS.include?(var) ? "mixta" : "negativa", "balance" => b, "neutro" => neutro,
                         "peso_efectivo" => mixta ? w / den_mix : 0.0,
                         "peso_efectivo_perdida" => den_all > 0 ? w / den_all : 0.0,
                         "aporte" => gan - per,
                         "max_ganancia" => mixta ? (5 - base_max) * confianza * w / den_mix : 0.0,
                         "max_perdida" => den_all > 0 ? alpha * base_max * w / den_all : 0.0 }
      end
      ganancia = (5 - base_max) * confianza * bp
      perdida = alpha * base_max * bm
      sc = clip(a + ganancia - perdida, 0.0, score_max)
      contrib["_bloques"] = { "A_base" => a, "base_max" => base_max, "B_mas" => bp, "B_menos" => bm, "confianza" => confianza,
                              "ganancia" => ganancia, "perdida" => perdida, "alpha" => alpha, "score_sin_clip" => a + ganancia - perdida }
      [sc, contrib]
    end

    def aplicar_reglas(score, reglas_activas, catalogo)
      estado = "OK"; tope_aplicado = nil; alertas = []
      score_final = score
      reglas_activas.each do |r|
        cfg = catalogo[r]
        unless cfg
          alertas << "#{r} (regla no catalogada)"; next
        end
        case cfg.fetch("efecto", "alerta")
        when "bloqueo"
          estado = "BLOQUEADO"; alertas << r
        when "tope"
          t = cfg["tope"].to_f
          if !score_final.nil? && score_final > t
            score_final = t
            tope_aplicado = tope_aplicado.nil? ? t : [t, tope_aplicado].min
          end
          alertas << r
        else
          alertas << r
        end
      end
      { "estado" => estado, "score_final" => score_final, "tope" => tope_aplicado, "alertas" => alertas }
    end

    def banda(score, bandas)
      return nil if score.nil?
      bandas.sort_by { |b| -b["desde"] }.each { |b| return b["nombre"] if score >= b["desde"] }
      bandas.last["nombre"]
    end

    NOMBRE_EV = { "suspension_piloto" => ["Suspensión como piloto", "suspensiones como piloto"],
                  "suspension_pasajero" => ["Suspensión como pasajero", "suspensiones como pasajero"],
                  "invitacion_pibox" => ["Invitación Pibox", "invitaciones Pibox"],
                  "invitacion_rent" => ["Invitación Rent", "invitaciones Rent"],
                  "expulsion" => ["Expulsión", "expulsiones"], "baneo_imei" => ["Baneo de IMEI", "baneos de IMEI"],
                  "conducta_inapropiada" => ["Conducta inapropiada confirmada", "casos de conducta inapropiada confirmados"] }.freeze

    def pct(x)
      "#{(x * 100).round}%"
    end

    def miles(x)
      x.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end

    def observaciones(m, subs, vigencia, n_min, restricciones, alertas, params)
      obs = []
      dias_p = ((subs["antiguedad"] || {})["detalle"] || {})["dias"]
      obs << "Piloto NUEVO: activado hace #{dias_p} días — arranca en 0.0 y sube con lo que haga" if !dias_p.nil? && dias_p < params["general"].fetch("dias_nuevo", 30).to_i
      obs << "Activado por la vía EXPRESS (menos validación al entrar)" if (((subs["activacion_express"] || {})["detalle"] || {})["express"] || 0) == 1
      obs << "Piloto con pocos servicios en la ventana: #{m.n_aplicables} de #{n_min} necesarios (score provisional)" if vigencia == "PROVISIONAL"
      restricciones.each { |r| obs << "#{NOMBRE_EV[r][0]} VIGENTE" }
      EVENTOS.each do |var|
        d = (subs[var] || {})["detalle"]
        next if d.nil? || d["en_ventana"].zero?
        ult = d["edades_dias"].min; n = d["en_ventana"]
        obs << (n > 1 ? "#{n} #{NOMBRE_EV[var][1]} (última hace #{ult} días)" : "#{NOMBRE_EV[var][0]} hace #{ult} días")
      end
      d = (subs["cancelacion_piloto"] || {})["detalle"]
      obs << "Cancelación propia alta: #{d['x']} de #{d['n']} (#{pct(d['tasa_cruda'])})" if d && subs["cancelacion_piloto"]["score"] < 3
      d = (subs["sin_novedades"] || {})["detalle"]
      obs << "Novedades frecuentes: sólo #{d['x']} de #{d['n']} sin novedad y a tiempo (#{pct(d['tasa_cruda'])})" if d && subs["sin_novedades"]["score"] < 3
      d = (subs["alto_valor"] || {})["detalle"]
      obs << "Novedades en servicios de alto valor: #{d['ok']} de #{d['n_alto_valor']} bien" if d && subs["alto_valor"]["score"] < d["score_neutro"] - 0.5
      d = (subs["cumplimiento_reservas"] || {})["detalle"]
      obs << "Incumple reservas: #{d['incumplidas_atrib']} de #{d['n']}" if d && subs["cumplimiento_reservas"]["score"] < 3
      d = (subs["recaudo_24h"] || {})["detalle"]
      if d
        obs << "Recaudo vencido sin pagar (#{d['vencidos_sin_pagar']})" if d["vencidos_sin_pagar"] > 0
        obs << "Recaudos pagados después de #{d['limite_horas'].to_i} h: #{d['tarde']} de #{d['n']}" if d["tarde"] > 0
      end
      d = (subs["recaudo_entregado"] || {})["detalle"]
      if d
        obs << "Recaudos sin entregar: #{d['no_pago']} de #{d['recaudos']} ($#{miles(d['monto_no_pagado'])})" if d["no_pago"] > 0
        obs << "Recaudos entregados con novedad (fuera de plazo): #{d['novedad']} de #{d['recaudos']}" if d["novedad"] > 0
        obs << "Entregó bien sus #{d['bien']} recaudos" if d["no_pago"].zero? && d["novedad"].zero? && d["bien"] >= 5
      end
      d = (subs["calificacion_pasajero"] || {})["detalle"]
      if d && subs["calificacion_pasajero"]["score"] < subs["calificacion_pasajero"]["neutro"] - 1.0
        obs << "Calificación baja de los pasajeros: #{format('%.2f', d['promedio_crudo'])} en #{d['n']} servicios"
      end
      alertas.each do |a|
        if a.start_with?("doc: ")
          obs << a[5..-1]
        elsif !a.start_with?("recaudo_pendiente")
          obs << "Regla activa: #{a}"
        end
      end
      obs
    end

    def evaluar_documentos(d, params, hoy)
      out = { "restringe" => [], "alertas" => [], "por_vencer" => [], "detalle" => {} }
      return out if d.nil?
      cfg = params["documentos"] || {}
      pv = cfg.fetch("por_vencer_dias", 30).to_i
      cond = lambda do |nombre, txt|
        case cfg.fetch(nombre, "alerta")
        when "restringe" then out["restringe"] << txt
        when "alerta" then out["alertas"] << txt
        end
      end
      vence = lambda do |nombre_cond, fecha, rotulo|
        next if fecha.nil?
        dias = (fecha - hoy).to_i
        if dias < 0
          cond.call(nombre_cond, "#{rotulo} vencido/a el #{fecha.iso8601} (#{-dias} días)")
        elsif dias <= pv
          out["por_vencer"] << "#{rotulo} vence el #{fecha.iso8601} (en #{dias} días)"
        end
      end
      est = (d.licencia_estado || "").upcase
      if d.runt_mssg.to_s.downcase.include?("no se encontr")
        cond.call("licencia_no_encontrada", "RUNT: no se encontró información de licencia")
      elsif !est.empty? && est != "ACTIVA"
        cond.call("licencia_no_activa", "Licencia en estado #{est} según RUNT")
      end
      vence.call("licencia_vencida", d.licencia_vence, "Licencia de conducción")
      cond.call("runt_no_conductor", "RUNT no lo reconoce como conductor (driver_state = false)") if d.runt_driver_state == 0
      cond.call("policia_pendientes", "Policía: TIENE asuntos pendientes con las autoridades") if d.policia_pendientes == 1
      if d.policia_recheck_nuevo == 1
        cond.call("policia_recheck_nuevo", "Recheck de Policía encontró antecedentes nuevos" +
                  (d.policia_recheck_fecha ? " (#{d.policia_recheck_fecha.iso8601})" : ""))
      end
      vence.call("soat_vencido", d.soat_vence, "SOAT")
      vence.call("tecno_vencida", d.tecno_vence, "Tecnomecánica")
      out["detalle"] = {
        "licencia" => (est.empty? ? "sin dato" : est) + (d.licencia_categorias.to_s.empty? ? "" : " · #{d.licencia_categorias}") +
                      (d.licencia_vence ? " · vence #{d.licencia_vence.iso8601}" : ""),
        "runt_consultado" => d.runt_consultado && d.runt_consultado.iso8601,
        "policia" => { 1 => "con asuntos pendientes", 0 => "sin asuntos pendientes" }.fetch(d.policia_pendientes, "sin dato") +
                     (d.policia_consultado ? " · consultado #{d.policia_consultado.iso8601}" : ""),
        "soat_vence" => d.soat_vence && d.soat_vence.iso8601,
        "tecno_vence" => d.tecno_vence && d.tecno_vence.iso8601,
      }
      out
    end

    def cupo_monto(score, vigencia, estado, subs, contrib, es_nuevo, m, params)
      cfg = params["cupo_monto"]
      return { "tramo" => "SIN_CUPO", "monto_max" => 0, "texto" => "sin score", "motivos" => ["sin score"] } if cfg.nil? || score.nil?
      unless cfg.fetch("aplica_a", TIPOS).include?(m.tipo)
        return { "tramo" => "NO_APLICA", "monto_min" => 0, "monto_max" => 0, "texto" => "no aplica en #{m.tipo}",
                 "motivos" => ["sin valor declarado ni recaudo en #{m.tipo}"] }
      end
      tramos = cfg["tramos"].sort_by { |t| t["score_min"] }
      orden = tramos.map { |t| t["nombre"] }
      por_nombre = tramos.map { |t| [t["nombre"], t] }.to_h
      comp = cfg["compuertas"] || {}
      motivos = []
      tramo = "SIN_CUPO"
      tramos.each { |t| tramo = t["nombre"] if t["nombre"] != "MAXIMO" && score >= t["score_min"] }
      motivos << "score #{format('%.1f', score)} → #{tramo}"
      req = cfg["maximo_requiere"] || {}
      tmax = por_nombre["MAXIMO"]
      if tmax && score >= tmax["score_min"]
        faltan = []
        faltan << "score provisional" if req["vigencia_definitiva"] && vigencia != "DEFINITIVO"
        req.fetch("sin_penalizacion_en", []).each do |v|
          c = contrib[v]
          faltan << "peor que la referencia en #{v}" if c && (c["balance"] || 0) < -1e-9
        end
        n_ok = m.n_alto_valor_ok || 0
        aplica_av = params["aplicabilidad"].fetch("alto_valor", []).include?(m.tipo)
        if aplica_av && n_ok < req.fetch("min_servicios_alto_valor_ok", 0).to_i
          faltan << "sólo #{n_ok} servicios de alto valor sin novedad (mín. #{req['min_servicios_alto_valor_ok']})"
        end
        if faltan.empty?
          tramo = "MAXIMO"; motivos << "cumple requisitos del tramo máximo"
        else
          motivos << "no llega al máximo: #{faltan.join('; ')}"
        end
      end
      bajar = lambda do |a, motivo|
        if orden.index(a) < orden.index(tramo)
          tramo = a; motivos << motivo
        end
      end
      bajar.call(comp.fetch("restringido_o_bloqueado", "SIN_CUPO"), "estado #{estado}") if estado != "OK"
      rc = (subs["recaudo_24h"] || {})["detalle"] || {}
      bajar.call(comp.fetch("recaudo_vencido_sin_pagar", "SIN_CUPO"), "recaudo vencido sin pagar (#{rc['vencidos_sin_pagar']})") if (rc["vencidos_sin_pagar"] || 0) > 0
      if es_nuevo
        bajar.call(comp.fetch("nuevo_tope", "SIN_CUPO"), "piloto nuevo")
      elsif vigencia == "PROVISIONAL"
        bajar.call(comp.fetch("provisional_tope", "MINIMO"), "score provisional (pocos servicios)")
      end
      av = contrib["alto_valor"]
      if comp["novedades_alto_valor_baja_un_tramo"] && av && (av["balance"] || 0) < -1e-9 && orden.index(tramo) > 0
        bajar.call(orden[orden.index(tramo) - 1], "novedades en servicios de alto valor: un tramo menos")
      end
      t = por_nombre[tramo]
      { "tramo" => tramo, "monto_min" => t["monto_min"], "monto_max" => t["monto_max"], "texto" => t["texto"],
        "moneda" => cfg.fetch("moneda", "COP"), "motivos" => motivos }
    end

    def evaluar(m, params, pesos, reglas, hoy = nil)
      hoy ||= Date.today
      g = params["general"]
      pesos_tipo = pesos[m.tipo]
      subs = sub_scores(m, params, hoy)
      restricciones = m.eventos.select { |e| e.activo && (params["eventos"][e.tipo] || {})["activo_restringe"] }.map(&:tipo).uniq.sort
      n_min = p_(params, "general", "n_min_definitivo", tipo: m.tipo)
      n = m.n_aplicables
      confianza = n_min ? clip(n.to_f / n_min, 0.0, 1.0) : 1.0
      dias_p = m.activado_piloto ? (hoy - m.activado_piloto).to_i : m.dias_antiguedad
      es_nuevo = !dias_p.nil? && dias_p < g.fetch("dias_nuevo", 30).to_i
      if n.zero? && !es_nuevo
        sc = nil; contrib = {}
      else
        sc, contrib = score_comportamental(subs, pesos_tipo, g.fetch("base_confianza_max", 3.5).to_f,
                                           g["score_max"].to_f, g.fetch("alpha_antecedentes", 1.0).to_f, confianza)
        if n.zero? && !sc.nil?
          sc = 0.0
          contrib["_bloques"] = (contrib["_bloques"] || {}).merge("A_base" => 0.0, "nota" => "nuevo sin servicios")
        end
      end
      reg = aplicar_reglas(sc, m.reglas_activas, reglas["reglas"] || {})
      aplica_docs = (params["documentos"] || {}).fetch("aplica_a", TIPOS).include?(m.tipo)
      docs = evaluar_documentos(aplica_docs ? m.documentos : nil, params, hoy)
      docs["alertas"].each { |a| reg["alertas"] << "doc: #{a}" }
      rc = (subs["recaudo_24h"] || {})["detalle"] || {}
      if (rc["vencidos_sin_pagar"] || 0) > 0 && params["tasas"]["recaudo_24h"].fetch("pendiente_alerta", true)
        reg["alertas"] << "recaudo_pendiente (#{rc['vencidos_sin_pagar']} vencido/s sin pagar)"
      end
      estado = reg["estado"]
      estado = "RESTRINGIDO" if (!restricciones.empty? || !docs["restringe"].empty?) && estado != "BLOQUEADO"
      if sc.nil?
        estado = "SIN_SCORE" if estado == "OK"
        vigencia = "SIN_SCORE"
      else
        vigencia = n >= n_min ? "DEFINITIVO" : "PROVISIONAL"
      end
      obs = observaciones(m, subs, vigencia, n_min, restricciones, reg["alertas"], params)
      obs = docs["restringe"] + obs + docs["por_vencer"]
      cupo = cupo_monto(reg["score_final"], vigencia, estado, subs, contrib, es_nuevo, m, params)
      d = g["decimales"]
      red = ->(v) { v.nil? ? nil : (v + 1e-12).round(d) }
      {
        "piloto_id" => m.piloto_id, "nombre" => m.nombre, "tipo" => m.tipo,
        "driver_id" => m.driver_id, "passenger_id" => m.passenger_id,
        "activado_piloto" => m.activado_piloto && m.activado_piloto.iso8601,
        "activado_pasajero" => m.activado_pasajero && m.activado_pasajero.iso8601,
        "ultimo_servicio" => m.ultimo_servicio && m.ultimo_servicio.iso8601,
        "calif_gamification" => m.calif_gamification, "gamif_puntos" => m.gamif_puntos, "gamif_final" => m.gamif_final,
        "calif_app" => m.calif_app,
        "caso" => m.caso, "observaciones" => obs,
        "score_comportamental" => red.call(sc),
        "score_final" => red.call(reg["score_final"]),
        "banda" => banda(reg["score_final"], params["bandas"]),
        "vigencia" => vigencia, "confianza" => confianza.round(2),
        "n_aplicables" => n, "n_min" => n_min,
        "estado" => estado, "restricciones_activas" => restricciones,
        "documentos" => docs,
        "cupo" => cupo,
        "tope_por_regla" => reg["tope"], "alertas" => reg["alertas"],
        "sub_scores" => subs.map { |k, v| [k, v.merge("score" => v["score"].nil? ? nil : v["score"].round(3))] }.to_h,
        "contribuciones" => contrib.map { |k, v| [k, v.map { |kk, vv| [kk, vv.is_a?(Float) ? vv.round(4) : vv] }.to_h] }.to_h,
      }
    end
  end
end
