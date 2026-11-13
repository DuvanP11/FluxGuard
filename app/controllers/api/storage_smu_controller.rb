# app/controllers/api/storage_smu_controller.rb
# Storage SMU — Informes → Storage → Storage SMU. SOLO LECTURA.
#
# La información se registra (y se corrige) únicamente en el módulo Bodega
# Storage SMU (Api::BodegaSmuController → dashboard_bodega_smu). Esta vista la
# lee, le aplica las fórmulas en el navegador (storage_smu.js, SMU_CONFIG) y
# sincroniza el resultado por cliente y mes en dashboard_storage_facturacion,
# que es de donde salen el resumen del mes, el Excel y el email.
#
# Endpoints:
#   GET  /api/storage_smu/resumen?mes=YYYY-MM                  → filas sincronizadas del mes (todos los clientes)
#   GET  /api/storage_smu/registro?cliente_id=…&mes=YYYY-MM    → una facturación completa (con detalle)
#   GET  /api/storage_smu/bodega?mes=YYYY-MM                   → lo registrado en la Bodega en el mes (lectura)
#   GET  /api/storage_smu/clientes                             → clientes creados en la Bodega (tarifas por vigencia)
#   POST /api/storage_smu/sincronizar (JSON {mes, filas, quitar}) → guarda solo lo que cambió respecto a la Bodega
#   GET  /api/storage_smu/excel?mes=YYYY-MM                    → "STORAGE SMU <MES> <AÑO>.xlsx" (plantilla manual)
#   POST /api/storage_smu/enviar_email  (mes, email, cc, bcc, asunto, mensaje) → Excel adjunto por Resend
#
# Tabla: picapmongoprod.dashboard_storage_facturacion (DDL en
# db/clickhouse/dashboard_storage_facturacion.sql; se crea sola en la primera
# sincronización). Una fila por cliente y mes: re-sincronizar sobrescribe.
# estado = 'anulada' marca un cliente al que se le borró todo lo de la Bodega
# en el mes: las lecturas lo excluyen.
#
# Los meses facturados antes de la Bodega (guardados a mano) siguen visibles
# tal cual mientras nadie registre en la Bodega para ese cliente y mes.
#
# Roles: los del grupo Informes.

module Api
  class StorageSmuController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_storage_smu

    ROLES_PERMITIDOS = %w[admin monitoreo financiero it_tech].freeze
    TABLA      = "picapmongoprod.dashboard_storage_facturacion".freeze
    DDL        = File.read(Rails.root.join("db/clickhouse/dashboard_storage_facturacion.sql")).freeze
    MES        = /\A\d{4}-\d{2}\z/.freeze
    CLIENTE_ID = /\A[a-z0-9_]{1,40}\z/.freeze
    POSICIONES = %w[alistamientos estivas estantes extras m2 impresiones].freeze
    IVA        = ["incluido", "adicional", ""].freeze
    MAX_JSON   = 200_000
    MAX_CLIENTES = 100
    CAMPOS_TEXTO = %i[cliente kam ciudad iva_tratamiento estado observacion tarifas_json detalle_json].freeze
    CAMPOS_NUM   = (POSICIONES.map(&:to_sym) + %i[iva_porcentaje total_tarifas subtotal iva total]).freeze

    # Ojo: el alias NO puede llamarse `mes`: en ClickHouse el alias le gana a la
    # columna y el `WHERE mes = toDate(…)` compararía String con Date (Code 386).
    COLUMNAS_RESUMEN = <<~SQL.freeze
      cliente_id, formatDateTime(mes, '%Y-%m') AS periodo, cliente, kam, ciudad,
      alistamientos, estivas, estantes, extras, m2, impresiones,
      iva_tratamiento, iva_porcentaje, total_tarifas, subtotal, iva, total, estado,
      observacion, usuario, formatDateTime(guardado_en, '%Y-%m-%d %H:%i') AS guardado_en
    SQL

    # GET /api/storage_smu/resumen?mes=YYYY-MM
    def resumen
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)

      filas = ch.query(<<~SQL)
        SELECT #{COLUMNAS_RESUMEN}
        FROM #{TABLA} FINAL
        WHERE mes = toDate('#{mes}-01') AND estado != 'anulada'
        ORDER BY cliente
      SQL
      render json: { ok: true, disponible: true, mes: mes, filas: ClickhouseClient.limpiar(filas) }
    rescue => e
      # Tabla aún sin crear (nadie ha guardado): el resumen sale vacío, no error.
      return render json: { ok: true, disponible: false, mes: mes, filas: [] } if tabla_inexistente?(e)
      error_interno("resumen", e)
    end

    # GET /api/storage_smu/registro?cliente_id=…&mes=YYYY-MM
    def registro
      cliente_id = params[:cliente_id].to_s.strip
      mes        = params[:mes].to_s.strip
      return error_param("Cliente inválido") unless cliente_id.match?(CLIENTE_ID)
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)

      fila = ch.query(<<~SQL).first
        SELECT #{COLUMNAS_RESUMEN}, tarifas_json, detalle_json
        FROM #{TABLA} FINAL
        WHERE cliente_id = '#{esc(cliente_id)}' AND mes = toDate('#{mes}-01') AND estado != 'anulada'
        LIMIT 1
      SQL
      render json: { ok: true, registro: fila && ClickhouseClient.limpiar(fila) }
    rescue => e
      return render json: { ok: true, registro: nil } if tabla_inexistente?(e)
      error_interno("registro", e)
    end

    # GET /api/storage_smu/bodega?mes=YYYY-MM
    # Lo registrado en la Bodega en el mes. Los roles de Informes lo leen por acá
    # sin necesitar ser roles de la Bodega.
    def bodega
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)

      render json: { ok: true, mes: mes, **BodegaSmu.mes(mes) }
    rescue => e
      error_interno("bodega", e)
    end

    # GET /api/storage_smu/clientes → clientes creados en Bodega Storage SMU
    # (con sus tarifas por mes de vigencia), para mezclarlos con SMU_CONFIG.
    def clientes
      render json: { ok: true, clientes: BodegaSmu::Clientes.todas }
    rescue => e
      error_interno("clientes", e)
    end

    # POST /api/storage_smu/sincronizar
    # { mes, filas: [facturación calculada por cliente], quitar: [cliente_id] }
    # El navegador calcula cada cliente con datos en la Bodega y lo manda; acá
    # solo se escribe lo que difiere de lo guardado (abrir la vista no reescribe
    # nada si la Bodega no cambió). `quitar` = clientes que tuvieron registros
    # en la Bodega este mes y ya no les queda ninguno vigente.
    def sincronizar
      d   = JSON.parse(request.raw_post.presence || "{}")
      mes = d["mes"].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)

      quitar = Array(d["quitar"]).map { |x| x.to_s.strip }.first(MAX_CLIENTES)
      return error_param("Cliente inválido") unless quitar.all? { |x| x.match?(CLIENTE_ID) }

      nuevas = Array(d["filas"]).first(MAX_CLIENTES).map { |f| normalizar_fila(f) }
      error = nuevas.find { |v| v.is_a?(String) }
      return error_param(error) if error

      actuales = registros_mes_todos(mes).index_by { |r| r["cliente_id"] }
      cambios  = nuevas.reject { |v| igual?(v, actuales[v[:cliente_id]]) }
      (quitar - nuevas.map { |v| v[:cliente_id] }).each do |cid|
        r = actuales[cid]
        cambios << fila_anulada(r) if r && r["estado"] != "anulada"
      end

      asegurar_tabla! if cambios.any?
      cambios.each { |v| insertar_fila(v, mes) }
      render json: { ok: true, actualizados: cambios.map { |v| v[:cliente_id] } }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("sincronizar", e)
    end

    # GET /api/storage_smu/excel?mes=YYYY-MM
    def excel
      mes = params[:mes].to_s.strip
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)

      regs = registros_mes(mes)
      return error_param("No hay facturación guardada para #{mes}.") if regs.empty?

      x = StorageSmuExcelBuilder.build(regs, mes)
      send_data x[:data], filename: x[:filename], disposition: "attachment",
                type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    rescue => e
      error_interno("excel", e)
    end

    # POST /api/storage_smu/enviar_email
    def enviar_email
      mes      = params[:mes].to_s.strip
      to_list  = parse_email_list(params[:email] || params[:to])
      cc_list  = parse_email_list(params[:cc])
      bcc_list = parse_email_list(params[:bcc])
      asunto   = params[:asunto].to_s.strip
      mensaje  = MensajeEmailService.normalizar(params[:mensaje])
      usuario  = current_usuario.to_s

      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(MES)
      return error_param("Tenés que ingresar al menos un destinatario en 'Para'.") if to_list.empty?
      invalidos = (to_list + cc_list + bcc_list).reject { |e| e.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/) }
      return error_param("Email(s) inválido(s): #{invalidos.join(', ')}") if invalidos.any?

      # Se valida antes de encolar: sin facturación guardada no hay nada que enviar.
      regs = registros_mes(mes)
      return error_param("No hay facturación guardada para #{mes}.") if regs.empty?

      BackgroundMailerHelper.run("StorageSmu", usuario: usuario, destinatarios: to_list) do
        x = StorageSmuExcelBuilder.build(regs, mes)
        ResendMailerService.send_email(
          to: to_list, cc: cc_list, bcc: bcc_list,
          subject: asunto.empty? ? x[:filename].delete_suffix(".xlsx") : asunto,
          html: construir_html_email(regs, mes, mensaje, usuario),
          attachment_bytes: x[:data], attachment_filename: x[:filename],
        )
      end

      render json: {
        ok: true, queued: true, destinatarios: to_list, cc: cc_list, bcc: bcc_list,
        mensaje: "Informe en proceso. El email con el Excel llegará en unos minutos.",
      }, status: :accepted
    rescue => e
      error_interno("enviar_email", e)
    end

    private

    # Facturación calculada en el navegador → hash validado (o String con el error).
    def normalizar_fila(d)
      return "Fila inválida" unless d.is_a?(Hash)
      cliente_id = d["cliente_id"].to_s.strip
      iva_trat   = d["iva_tratamiento"].to_s
      return "Cliente inválido" unless cliente_id.match?(CLIENTE_ID)
      return "Tratamiento de IVA inválido" unless IVA.include?(iva_trat)

      pos = d["posiciones"].is_a?(Hash) ? d["posiciones"] : {}
      tarifas_json = Array(d["tarifas"]).to_json
      detalle_json = Array(d["detalle"]).to_json
      return "Detalle demasiado grande" if tarifas_json.size + detalle_json.size > MAX_JSON

      {
        cliente_id: cliente_id,
        cliente: texto(d["cliente"]), kam: texto(d["kam"]), ciudad: texto(d["ciudad"]),
        **POSICIONES.to_h { |k| [k.to_sym, num(pos[k])] },
        iva_tratamiento: iva_trat, iva_porcentaje: num(d["iva_porcentaje"]).to_i.clamp(0, 100),
        total_tarifas: num(d["total_tarifas"]), subtotal: num(d["subtotal"]), iva: num(d["iva"]), total: num(d["total"]),
        estado: d["estado"] == "completa" ? "completa" : "incompleta",
        observacion: texto(d["observacion"], 2_000), tarifas_json: tarifas_json, detalle_json: detalle_json,
      }
    end

    # ¿Lo calculado es lo mismo que ya está guardado? Si sí, no se reescribe.
    def igual?(v, r)
      return false unless r
      CAMPOS_TEXTO.all? { |k| v[k].to_s == r[k.to_s].to_s } &&
        CAMPOS_NUM.all? { |k| (v[k].to_f - r[k.to_s].to_f).abs < 0.005 }
    end

    def fila_anulada(r)
      {
        cliente_id: r["cliente_id"], cliente: r["cliente"].to_s, kam: r["kam"].to_s, ciudad: r["ciudad"].to_s,
        **POSICIONES.to_h { |k| [k.to_sym, 0.0] },
        iva_tratamiento: "", iva_porcentaje: r["iva_porcentaje"].to_i,
        total_tarifas: 0.0, subtotal: 0.0, iva: 0.0, total: 0.0,
        estado: "anulada", observacion: "", tarifas_json: "[]", detalle_json: "[]",
      }
    end

    def insertar_fila(v, mes)
      ch.query(<<~SQL)
        INSERT INTO #{TABLA}
          (cliente_id, mes, cliente, kam, ciudad,
           #{POSICIONES.join(', ')},
           iva_tratamiento, iva_porcentaje, total_tarifas, subtotal, iva, total, estado,
           observacion, tarifas_json, detalle_json, usuario, guardado_en)
        VALUES
          ('#{esc(v[:cliente_id])}', toDate('#{mes}-01'),
           '#{esc(v[:cliente])}', '#{esc(v[:kam])}', '#{esc(v[:ciudad])}',
           #{POSICIONES.map { |k| v[k.to_sym] }.join(', ')},
           '#{esc(v[:iva_tratamiento])}', #{v[:iva_porcentaje]},
           #{v[:total_tarifas]}, #{v[:subtotal]}, #{v[:iva]}, #{v[:total]},
           '#{esc(v[:estado])}',
           '#{esc(v[:observacion])}', '#{esc(v[:tarifas_json])}', '#{esc(v[:detalle_json])}',
           '#{esc(current_usuario)}', now())
      SQL
    end

    # Todo lo guardado del mes, incluidas las filas anuladas (para comparar).
    def registros_mes_todos(mes)
      ch.query(<<~SQL)
        SELECT #{COLUMNAS_RESUMEN}, tarifas_json, detalle_json
        FROM #{TABLA} FINAL
        WHERE mes = toDate('#{mes}-01')
      SQL
    rescue => e
      raise unless tabla_inexistente?(e)
      []
    end

    # Facturación guardada del mes, completa (con tarifas y detalle), para el Excel.
    def registros_mes(mes)
      ch.query(<<~SQL)
        SELECT #{COLUMNAS_RESUMEN}, tarifas_json, detalle_json
        FROM #{TABLA} FINAL
        WHERE mes = toDate('#{mes}-01') AND estado != 'anulada'
        ORDER BY cliente
      SQL
    rescue => e
      raise unless tabla_inexistente?(e)
      []
    end

    def parse_email_list(value)
      return [] if value.blank?
      list = value.is_a?(Array) ? value : value.to_s.split(/[,;\n]+/)
      list.map { |s| s.to_s.strip }.reject(&:empty?).uniq
    end

    # Cuerpo del correo: mismo resumen del portal (Posiciones · Facturación · IVA · Observación).
    def construir_html_email(regs, mes, mensaje_usuario, autor)
      money = ->(n) { "$ #{n.to_f.round.to_s.gsub(/\B(?=(\d{3})+(?!\d))/, '.')}" }
      num   = ->(n) { f = n.to_f; f == f.round ? f.round.to_s : f.to_s.tr(".", ",") }
      h     = ->(s) { ERB::Util.h(s.to_s) }
      td    = "padding:6px 8px;border:1px solid #333;text-align:center;"
      th    = "#{td}background:#7030A0;color:#FFF;font-weight:bold;"
      periodo = StorageSmuExcelBuilder.new([], mes).nombre_archivo.delete_prefix("STORAGE SMU ").delete_suffix(".xlsx")

      filas = regs.map { |r|
        <<~F
          <tr>
            <td style="#{td}">#{h.(r["cliente"])}</td><td style="#{td}">#{h.(r["kam"])}</td>
            <td style="#{td}">#{num.(r["alistamientos"])}</td><td style="#{td}">#{num.(r["estivas"])}</td>
            <td style="#{td}">#{num.(r["estantes"])}</td><td style="#{td}">#{num.(r["m2"])}</td>
            <td style="#{td}text-align:right;">#{money.(r["subtotal"])}</td><td style="#{td}text-align:right;">#{money.(r["iva"])}</td>
            <td style="#{td}text-align:right;font-weight:bold;">#{money.(r["total"])}</td>
            <td style="#{td}">#{r["iva_tratamiento"] == "adicional" ? "IVA ADICIONAL" : "IVA INCLUIDO"}</td>
            <td style="#{td}font-size:11px;">#{h.(r["observacion"])}</td>
          </tr>
        F
      }.join
      total = regs.sum { |r| r["total"].to_f }

      <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="font-family:Arial,Helvetica,sans-serif;background:#F8F7FB;margin:0;padding:24px;">
          <div style="max-width:900px;margin:0 auto;background:#FFFFFF;border-radius:12px;overflow:hidden;box-shadow:0 4px 16px rgba(30,19,51,0.08);">
            <div style="background:linear-gradient(135deg,#6366F1 0%,#4338CA 100%);padding:26px 30px;">
              <h1 style="margin:0;color:#FFFFFF;font-size:19px;">Storage SMU — Facturación de almacenamiento</h1>
              <p style="margin:6px 0 0 0;color:#E0E7FF;font-size:13px;">#{h.(periodo)}</p>
            </div>
            <div style="padding:26px 30px;">
              #{MensajeEmailService.bloque(mensaje_usuario)}
              <table width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse;font-size:12px;">
                <tr>
                  <td style="#{th}">Cliente</td><td style="#{th}">KAM</td><td style="#{th}">Alistamientos</td><td style="#{th}">Estibas</td>
                  <td style="#{th}">Estante</td><td style="#{th}">M2</td><td style="#{th}">Subtotal</td><td style="#{th}">IVA</td>
                  <td style="#{th}">Total</td><td style="#{th}">IVA</td><td style="#{th}">Obs</td>
                </tr>
                #{filas}
                <tr><td colspan="8" style="#{th}text-align:right;">Total #{h.(periodo.downcase)}</td>
                  <td style="#{th}text-align:right;">#{money.(total)}</td><td colspan="2" style="#{th}"></td></tr>
              </table>
              <p style="color:#666;font-size:12px;margin-top:18px;">
                #{regs.size} cliente(s) con facturación guardada. El Excel adjunto trae la hoja RESUMEN con posiciones,
                tarifas, facturación y el detalle de alistamientos de Envios Market.
              </p>
              <p style="color:#999;font-size:11px;margin-top:8px;">Generado por #{h.(autor)} · Portal Picap Monitoreo</p>
            </div>
          </div>
        </body></html>
      HTML
    end

    def ch = ClickhouseClient

    # Best-effort, como cash_out_revisiones: si no hay permiso CREATE pero la
    # tabla ya existe, el INSERT funciona igual.
    def asegurar_tabla!
      ch.query(DDL.gsub(/^--.*$/, ""))
    rescue => e
      Rails.logger.warn("[StorageSmu asegurar_tabla!] no se pudo CREATE (puede ya existir): #{e.message}")
    end

    def tabla_inexistente?(e) = e.message.include?("UNKNOWN_TABLE") || e.message.include?("Code: 60")

    def texto(v, max = 200) = v.to_s.strip[0, max]

    def num(v)
      f = Float(v.to_s.tr(",", "."), exception: false) || 0.0
      f.finite? ? f.round(4) : 0.0
    end

    def esc(v) = ::Revisiones::Resumen.esc(v)

    def error_param(msg) = render(json: { ok: false, error: msg }, status: :bad_request)

    def error_interno(accion, e)
      Rails.logger.error("[StorageSmuController##{accion}] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    def validar_rol_storage_smu
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end
