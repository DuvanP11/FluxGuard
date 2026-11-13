# app/controllers/api/pagos_provisiones_claims_controller.rb
# ════════════════════════════════════════════════════════════════════════
# PAGOS Y PROVISIONES CLAIMS — provisiones, reclamaciones y PQR por booking.
#
# Es el reemplazo del Excel manual "Query_Reclamaciones_pagos" del área de
# Claims/Call Center. Un booking entra al reporte si tiene CUALQUIERA de estas
# tres puertas dentro de su ventana: provisión (bookings.provisioned),
# reclamación o PQR (booking_claims / pqrs) o pago de ayuda voluntaria
# (dataset_ayuda_voluntaria). Todo el detalle (estado de la reclamación, valor
# declarado, observaciones, NIT de empresa, datos del pasajero) sale de la
# query — ver QueriesService::Q_PAGOS_PROVISIONES_CLAIMS.
#
# Las tres ventanas de fecha son SEPARADAS e independientes: la de
# claims/PQR suele ser más vieja que la de provisiones. Así que acá hay tres
# pares de fechas:
#   desde/hasta        → provisiones (bookings.provisioned_at)
#   desde_claims/…     → booking_claims y pqrs (creada_at)  [default: desde-60]
#   desde_ayuda/…      → dataset_ayuda_voluntaria (fecha)   [default: = prov]
#
# En pantalla SOLO se elige la de provisiones: las otras dos se derivan de ella
# con esos defaults. Los params siguen aceptándose para llamadas directas
# (curl / tests) y para no romper enlaces viejos.
#
# EXCEPCIÓN: si llega `mes_pago`, la ventana de ayuda voluntaria se AMPLÍA para
# cubrir esos meses. Sin eso el filtro sería decorativo: los bookings pagados en
# enero no entran al universo si la ventana de ayuda es agosto, así que elegir
# enero devolvería siempre vacío. La ventana solo se estira, nunca se encoge.
#
# Los filtros (búsqueda, asunto, tipo de cliente, mes de pago, provisión,
# agente, moneda, estado) se aplican sobre el RESULTADO (insight), igual que en
# el Excel manual. `mes_pago` recorta por el mes de `Fecha de pago` y acepta
# VARIOS meses separados por coma ('2026-08,2026-09'), como el filtro de meses
# de Excel; `tipo_cliente` separa bookings de empresa de los de usuario
# particular. El valor especial `sin_pago` es la casilla de los bookings SIN
# fecha de pago (el "(vacías)" del filtro de Excel): sin él, marcar meses
# descartaba todo lo provisionado que aún no se ha pagado.
#
# Todos los `hasta` que se reciben o se devuelven son INCLUSIVOS, como los lee
# quien los elige en pantalla (01/08 → 31/08 = todo agosto). La query compara
# con `<`, así que se le pasa el día siguiente (ver `excl`).
#
# Roles: admin / monitoreo / financiero / it_tech.
# ════════════════════════════════════════════════════════════════════════
module Api
  class PagosProvisionesClaimsController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_pagos_provisiones_claims

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze

    # Tope de filas. La query lo reporta con count() OVER () para que en
    # pantalla quede claro si la vista está truncada (mismo patrón que
    # AlertaSaldos).
    LIMITE_FILAS = 5_000

    # Orden de las columnas del reporte. Es el mismo para CSV, Excel y el valor
    # de cada fila en la respuesta JSON.
    COLUMNAS = [
      "ID booking", "Mes", "Fecha referencia", "Ticket PQR web", "Tiene ticket",
      "Fecha PQR", "Asunto PQR", "Descripcion del ticket", "Gestion del agente",
      "Estado PQR", "Adjunto PQR", "Empresa", "NIT empresa", "ID compañía",
      "ID usuario", "Nombre usuario", "Documento", "Correo electronico",
      "Telefono", "Provisionada", "Fecha de provision", "Valor declarado",
      "Valor provisionado", "Valor pagado", "Fecha de pago", "Agente que pago",
      "Moneda", "Estado reclamacion", "Observaciones",
    ].freeze

    VALORES_PROVISION = %w[SI NO SI_otro].freeze

    # Etiqueta EXACTA que pone la query cuando el booking no tiene company_id
    # (ver Q_PAGOS_PROVISIONES_CLAIMS). El filtro de tipo de cliente compara
    # contra ella, así que si cambia en la query hay que cambiarla acá.
    EMPRESA_PARTICULAR = "(sin empresa - usuario particular)".freeze

    VALORES_TIPO_CLIENTE = %w[empresa particular].freeze

    # Mes de pago: 'YYYY-MM'. Pueden venir varios separados por coma.
    MES_RE = /\A\d{4}-\d{2}\z/

    # Casilla "(Sin pago)" del filtro de mes de pago: bookings con
    # `Fecha de pago` vacía. Tiene que coincidir con el JS.
    SIN_PAGO = "sin_pago".freeze

    # Tope de meses por consulta: son 12 por año y el selector los saca del
    # resultado, así que un valor alto solo puede venir de una URL armada a
    # mano. Corta el OR antes de que crezca sin control.
    MAX_MESES = 60

    # ── GET /api/pagos_provisiones_claims/cargar ────────────────────────────
    def cargar
      return unless fechas_validas!

      res = cargar_filas(filtros_actuales)

      render json: limpiar({
        ok:                      true,
        fecha_desde:             f_desde_prov,
        fecha_hasta:             f_hasta_prov,
        fecha_desde_claims:      f_desde_claims,
        fecha_hasta_claims:      f_hasta_claims,
        fecha_desde_ayuda:       f_desde_ayuda,
        fecha_hasta_ayuda:       f_hasta_ayuda,
        filas:                   res[:filas],
        total:                   res[:filas].size,
        total_sin_truncar:       res[:total_sin_truncar],
        truncado:                res[:truncado],
        limite:                  LIMITE_FILAS,
        estadisticas:            estadisticas_de(res[:filas]),
        valores_provision:       VALORES_PROVISION,
        valores_tipo_cliente:    VALORES_TIPO_CLIENTE,
        meses_pago:              meses_pago_disponibles,
      })
    rescue => e
      Rails.logger.error("[PagosProvisionesClaimsController#cargar] #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(8).join("\n")) if e.backtrace
      render_error_publico(e)
    end

    # ── GET /api/pagos_provisiones_claims/export_csv ────────────────────────
    # Separador ';' porque Excel es-CO abre con ',' todo en una sola columna.
    def export_csv
      return unless fechas_validas!

      filas = cargar_filas(filtros_actuales)[:filas]

      csv_str = CSV.generate(col_sep: ";", force_quotes: true) do |csv|
        csv << COLUMNAS
        filas.each { |f| csv << COLUMNAS.map { |c| f[c] } }
      end

      nombre = "Pagos_Provisiones_Claims_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv"
      audit!(
        tipo: "export", modulo: "pagos_provisiones_claims",
        accion: "descargó #{nombre}",
        detalles: { filename: nombre, filas: filas.size },
      )
      # BOM para que Excel reconozca UTF-8 y no rompa los acentos. Va como
      # escape (\uFEFF) y no como carácter literal: pegado en el fuente es
      # invisible y cualquier editor se lo puede comer sin que nadie lo note.
      send_data "\uFEFF#{csv_str}", filename: nombre,
                type: "text/csv; charset=utf-8", disposition: "attachment"
    rescue => e
      Rails.logger.error("[PagosProvisionesClaimsController#export_csv] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/pagos_provisiones_claims/export ────────────────────────────
    def export
      return unless fechas_validas!

      f = filtros_actuales
      send_xlsx(build_xlsx(f))
    rescue => e
      Rails.logger.error("[PagosProvisionesClaimsController#export] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── POST /api/pagos_provisiones_claims/enviar_email ─────────────────────
    def enviar_email
      # El modal genérico de dashboard.js postea `email`; `to` es el escape
      # para llamadas directas (curl / tests) — misma convención que el resto.
      to  = parse_emails(params[:email] || params[:to])
      cc  = parse_emails(params[:cc])
      bcc = parse_emails(params[:bcc])
      return error_param("Indicá al menos un destinatario") if to.empty?
      return unless fechas_validas!

      invalidos = (to + cc + bcc).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Emails inválidos: #{invalidos.join(', ')}") if invalidos.any?

      f = filtros_actuales
      mensaje = MensajeEmailService.normalizar(params[:mensaje])

      job_id = BackgroundEmailJobsHelper.start(label: "PagosProvisionesClaims", to: to) do |progress|
        progress.call("cargando_datos")
        res = cargar_filas(f)

        progress.call("construyendo_excel")
        xlsx = build_xlsx(f, filas: res[:filas])

        progress.call("enviando_a_resend")
        ResendMailerService.send_email(
          to: to, cc: cc, bcc: bcc,
          subject: "Pagos y Provisiones Claims — #{f[:desde]} → #{f[:hasta]} (#{res[:filas].size} bookings)",
          html: html_email(res, f, mensaje: mensaje),
          attachment_bytes: xlsx[:data],
          attachment_filename: xlsx[:filename],
        )
      end

      audit!(
        tipo: "email", modulo: "pagos_provisiones_claims",
        accion: "envió el informe a #{to.join(', ')}",
        detalles: { to: to, cc: cc, bcc: bcc, desde: f[:desde], hasta: f[:hasta] },
      )
      render json: { ok: true, queued: true, job_id: job_id }, status: :accepted
    rescue => e
      Rails.logger.error("[PagosProvisionesClaimsController#enviar_email] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    # ── GET /api/pagos_provisiones_claims/enviar_email_status/:job_id ───────
    def enviar_email_status
      job = BackgroundEmailJobsHelper.get_status(params[:job_id])
      return render(json: { ok: false, error: "Job no encontrado o expirado" }, status: :not_found) if job.nil?
      render json: BackgroundEmailJobsHelper.serialize(job)
    end

    private

    # ── Fechas ──────────────────────────────────────────────────────────────

    def f_desde_prov = params[:desde].presence || (Date.today - 30).strftime("%Y-%m-%d")
    def f_hasta_prov = params[:hasta].presence || Date.today.strftime("%Y-%m-%d")

    # La ventana de claims/PQR es independiente y suele arrancar más atrás.
    # Si `desde` llegó inválido, Date.iso8601 reventaría antes de llegar a la
    # validación de formato; por eso el fallback a hoy.
    def f_desde_claims
      return params[:desde_claims] if params[:desde_claims].present?
      base = begin Date.iso8601(f_desde_prov) rescue Date.today end
      (base - 60).strftime("%Y-%m-%d")
    end
    def f_hasta_claims = params[:hasta_claims].presence || f_hasta_prov

    # Ayuda voluntaria: por defecto la misma ventana que provisiones, estirada
    # para cubrir los meses de `mes_pago` si los hay. Para incluir el mes N el
    # tope (inclusivo) es su último día.
    def f_desde_ayuda
      return params[:desde_ayuda] if params[:desde_ayuda].present?
      base = f_desde_prov
      m = meses_pago_pedidos.first
      m && m < base ? m : base
    end

    def f_hasta_ayuda
      return params[:hasta_ayuda] if params[:hasta_ayuda].present?
      base = f_hasta_prov
      m = meses_pago_pedidos.last
      return base if m.nil?
      tope = ((Date.strptime(m, "%Y-%m-%d") >> 1) - 1).strftime("%Y-%m-%d")
      tope > base ? tope : base
    rescue ArgumentError
      f_hasta_prov
    end

    # Meses válidos de `mes_pago`, como 'YYYY-MM-01' ordenados. Vacío si no vino
    # ninguno o si ninguno calza el formato.
    def meses_pago_pedidos
      @meses_pago_pedidos ||= params[:mes_pago].to_s.split(",").map(&:strip)
                                               .select { |x| x.match?(MES_RE) }
                                               .uniq.sort.first(MAX_MESES)
                                               .map { |x| "#{x}-01" }
    end

    FECHA_RE = /\A\d{4}-\d{2}-\d{2}\z/

    # 'YYYY-MM-DD' inclusivo → el día siguiente, que es el tope exclusivo que
    # espera la query. Sin esto, "hasta 31/08" dejaba afuera todo el 31.
    def excl(fecha) = (Date.strptime(fecha, "%Y-%m-%d") + 1).strftime("%Y-%m-%d")

    def fechas_validas!
      invalidas = {
        "desde"          => f_desde_prov,
        "hasta"          => f_hasta_prov,
        "desde_claims"   => f_desde_claims,
        "hasta_claims"   => f_hasta_claims,
        "desde_ayuda"    => f_desde_ayuda,
        "hasta_ayuda"    => f_hasta_ayuda,
      }.reject { |_, v| v.match?(FECHA_RE) && Date.strptime(v, "%Y-%m-%d") rescue false }

      return true if invalidas.empty?
      error_param("Fechas inválidas: #{invalidas.keys.map { |k| k.tr('_', '-') }.join(', ')}")
      false
    end

    # ── Filtros ─────────────────────────────────────────────────────────────

    # Los filtros se capturan en un hash para poder pasárselos al thread del
    # email: dentro del block de BackgroundEmailJobsHelper ya no hay `params`.
    def filtros_actuales
      {
        desde:         f_desde_prov,
        hasta:         f_hasta_prov,
        desde_claims:  f_desde_claims,
        hasta_claims:  f_hasta_claims,
        desde_ayuda:   f_desde_ayuda,
        hasta_ayuda:   f_hasta_ayuda,
        q:             params[:q].to_s.strip,
        asunto:        params[:asunto].to_s.strip,
        empresa:       params[:empresa].to_s.strip,
        tipo_cliente:  params[:tipo_cliente].to_s.strip,
        mes_pago:      params[:mes_pago].to_s.strip,
        provision:     params[:provision].to_s.strip,
        agente:        params[:agente].to_s.strip,
        moneda:        params[:moneda].to_s.strip,
        estado:        params[:estado].to_s.strip,
      }
    end

    # Las columnas llevan espacios y acentos, por eso los backticks y el
    # `esc`. Filtran sobre el alias del resultado (la query ya viene envuelta
    # en la subconsulta `t` justamente para poder referenciarlos en el WHERE).
    def filtros_sql(f)
      +"".tap do |sql|
        sql << filtro_busqueda(f[:q])
        sql << filtro_asunto(f[:asunto])
        sql << filtro_empresa(f[:empresa])
        sql << filtro_tipo_cliente(f[:tipo_cliente])
        sql << filtro_mes_pago(f[:mes_pago])
        sql << filtro_provision(f[:provision])
        sql << filtro_agente(f[:agente])
        sql << filtro_moneda(f[:moneda])
        sql << filtro_estado(f[:estado])
      end
    end

    def filtro_busqueda(q)
      return "" if q.empty?
      campos = %w[`ID booking` `NIT empresa` `ID usuario` `Correo electronico` `Telefono` `ID compañía`]
      "AND (#{campos.map { |c| "#{c} ILIKE '%#{esc(q)}%'" }.join(' OR ')})"
    end

    def filtro_asunto(a)
      return "" if a.empty?
      "AND `Asunto PQR` ILIKE '%#{esc(a)}%'"
    end

    def filtro_empresa(e)
      return "" if e.empty?
      "AND (`Empresa` ILIKE '%#{esc(e)}%' OR `ID usuario` ILIKE '%#{esc(e)}%' OR `Nombre usuario` ILIKE '%#{esc(e)}%')"
    end

    # Empresa vs. usuario particular. Compara contra la etiqueta de `Empresa` y
    # no contra `ID compañía` porque es la que se ve en la tabla: así el filtro
    # y lo que quedó en pantalla no se pueden contradecir.
    def filtro_tipo_cliente(t)
      case t
      when "empresa"    then "AND `Empresa` != '#{esc(EMPRESA_PARTICULAR)}'"
      when "particular" then "AND `Empresa` = '#{esc(EMPRESA_PARTICULAR)}'"
      else ""
      end
    end

    # `Fecha de pago` es String 'YYYY-MM-DD' (o '' si no hubo pago), así que el
    # mes se recorta por prefijo. Acepta varios meses separados por coma y los
    # une con OR; `sin_pago` suma los de fecha vacía. Lo que no calce con
    # 'YYYY-MM' se descarta en vez de llegar al SQL; si no queda ninguno
    # válido, el filtro entero no se aplica (= todos).
    def filtro_mes_pago(m)
      tokens  = m.to_s.split(",").map(&:strip)
      meses   = tokens.select { |x| x.match?(MES_RE) }.uniq.first(MAX_MESES)
      conds   = meses.map { |x| "startsWith(`Fecha de pago`, '#{esc(x)}')" }
      conds  << "`Fecha de pago` = ''" if tokens.include?(SIN_PAGO)
      return "" if conds.empty?
      "AND (#{conds.join(' OR ')})"
    end

    # Provisionada es exactamente 'SI' | 'NO' | 'SI (provisionada en otro mes)'.
    def filtro_provision(p)
      case p
      when "SI"      then "AND `Provisionada` = 'SI'"
      when "NO"      then "AND `Provisionada` = 'NO'"
      when "SI_otro" then "AND `Provisionada` = 'SI (provisionada en otro mes)'"
      else ""
      end
    end

    def filtro_agente(a)
      return "" if a.empty?
      "AND `Agente que pago` ILIKE '%#{esc(a)}%'"
    end

    def filtro_moneda(m)
      return "" if m.empty?
      "AND `Moneda` = '#{esc(m)}'"
    end

    def filtro_estado(e)
      return "" if e.empty?
      "AND `Estado reclamacion` = '#{esc(e)}'"
    end

    # ── Carga ───────────────────────────────────────────────────────────────

    # Meses con pagos, para el selector. NO sale del resultado en pantalla: ese
    # ya viene recortado por la ventana de provisiones y solo ofrecería el mes
    # que se está viendo. Consulta aparte, barata (~41 filas). Si falla, el
    # selector queda vacío pero el informe se rinde igual.
    def meses_pago_disponibles
      ch.query(QueriesService::Q_PPC_MESES_PAGO, timeout: 30).map do |r|
        { mes: r["mes"], bookings: r["bookings"].to_i }
      end
    rescue => e
      Rails.logger.error("[PagosProvisionesClaimsController#meses_pago_disponibles] #{e.class}: #{e.message}")
      []
    end

    def cargar_filas(f)
      sql = QueriesService.format(
        QueriesService::Q_PAGOS_PROVISIONES_CLAIMS,
        f_desde_prov:    f[:desde],
        f_hasta_prov:    excl(f[:hasta]),
        f_desde_claims:  f[:desde_claims],
        f_hasta_claims:  excl(f[:hasta_claims]),
        f_desde_ayuda:   f[:desde_ayuda],
        f_hasta_ayuda:   excl(f[:hasta_ayuda]),
        filtros:         filtros_sql(f),
        orden:           "ORDER BY `Fecha referencia` DESC, `ID booking` DESC",
        limite:          LIMITE_FILAS,
      )
      rows = ch.query(sql, timeout: 240)

      total = rows.first ? rows.first["total_filas"].to_i : 0
      filas = rows.map do |r|
        fila = {}
        COLUMNAS.each { |c| fila[c] = r[c] }
        # toDecimal64 vuelve como número JSON; el nil de `Valor provisionado`
        # (NULL en CH cuando la booking no tiene provisión) se conserva.
        fila["Valor declarado"]    = to_money(r["Valor declarado"])
        fila["Valor provisionado"] = to_money(r["Valor provisionado"])
        fila["Valor pagado"]       = to_money(r["Valor pagado"])
        fila
      end

      { filas: filas, total_sin_truncar: total, truncado: total > filas.size }
    end

    def to_money(v) = v.nil? ? nil : v.to_f

    def build_xlsx(f, filas: nil)
      filas = cargar_filas(f)[:filas] if filas.nil?
      PagosProvisionesClaimsExcelBuilder.build(
        filas: filas,
        estadisticas: estadisticas_de(filas),
        desde: f[:desde], hasta: f[:hasta],
        desde_claims: f[:desde_claims], hasta_claims: f[:hasta_claims],
      )
    end

    # ── Resumen analítico ───────────────────────────────────────────────────
    # En Ruby sobre las filas ya cargadas: son como máximo LIMITE_FILAS y evita
    # una segunda vuelta a ClickHouse. Los valores NO se suman entre monedas.
    def estadisticas_de(filas)
      {
        total:                           filas.size,
        por_mes:                         agrupar_simple(filas, "Mes"),
        por_moneda:                      agrupar_simple(filas, "Moneda"),
        por_estado_reclamacion:          agrupar_simple(filas, "Estado reclamacion"),
        por_estado_pqr:                  agrupar_simple(filas, "Estado PQR"),
        por_provisionada:                agrupar_simple(filas, "Provisionada"),
        valor_provisionado_por_moneda:   sumar_por_moneda(filas.select { |f| f["Provisionada"] == "SI" }, "Valor provisionado"),
        valor_pagado_por_moneda:         sumar_por_moneda(filas, "Valor pagado"),
        valor_declarado_por_moneda:      sumar_por_moneda(filas, "Valor declarado"),
      }
    end

    def agrupar_simple(filas, campo)
      filas.group_by { |f| fila_label(f[campo]) }
           .transform_values(&:size)
           .sort_by { |_, n| -n }.to_h
    end

    # Etiqueta de agrupación: "—" reemplaza nil y vacío (Moneda en bookings sin
    # provisión, Estado PQR/Estado reclamacion cuando no hay evento).
    def fila_label(v)
      v.is_a?(String) && !v.empty? ? v : "—"
    end

    def sumar_por_moneda(filas, campo)
      filas.group_by { |f| fila_label(f["Moneda"]) }
           .transform_values { |g| g.sum { |f| f[campo].to_f }.round(2) }
           .sort_by { |_, v| -v }.to_h
    end

    # ── Varios ──────────────────────────────────────────────────────────────

    def html_email(res, f, mensaje: "")
      st = estadisticas_de(res[:filas])
      <<~HTML
        <div style="font-family:Arial,Helvetica,sans-serif;color:#111827">
          <h2 style="margin:0 0 12px;font-size:18px">Pagos y Provisiones Claims</h2>
          <p style="margin:0 0 12px;font-size:14px;line-height:1.5">
            Provisiones, reclamaciones y PQR por booking.
            Provisiones: #{f[:desde]} → #{f[:hasta]} ·
            Claims/PQR: #{f[:desde_claims]} → #{f[:hasta_claims]} ·
            Ayuda voluntaria: #{f[:desde_ayuda]} → #{f[:hasta_ayuda]}.
          </p>
          <table style="border-collapse:collapse;font-size:14px;margin:0 0 16px">
            <tr><td style="padding:4px 12px 4px 0">Bookings en el reporte</td><td><strong>#{st[:total]}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Con provisión (SI)</td><td><strong>#{st[:por_provisionada]["SI"] || 0}</strong></td></tr>
            <tr><td style="padding:4px 12px 4px 0">Con reclamación</td><td><strong>#{st[:por_estado_reclamacion].size} estados distintos</strong></td></tr>
          </table>
          #{res[:truncado] ? "<p style=\"margin:0 0 12px;font-size:13px;color:#B45309\">El informe está truncado al tope de #{LIMITE_FILAS} filas; el total real es #{res[:total_sin_truncar]}.</p>" : ''}
          #{MensajeEmailService.bloque(mensaje, acento: "#1E3A5F")}
          <p style="margin:24px 0 0;color:#6B7280;font-size:12px;line-height:1.5">
            📎 <strong>Adjunto:</strong> Excel con el detalle booking por booking y la hoja de resumen.
          </p>
        </div>
      HTML
    end

    def parse_emails(v)
      Array(v.is_a?(String) ? v.split(/[,;\s]+/) : v).map { |e| e.to_s.strip }.reject(&:empty?)
    end

    def esc(v) = QueriesService.lit(v)

    def error_param(msg)
      render json: { ok: false, error: msg }, status: :bad_request
    end

    def validar_rol_pagos_provisiones_claims
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end