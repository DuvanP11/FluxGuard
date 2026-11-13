# app/controllers/api/bodega_smu_controller.rb
# Bodega Storage SMU — registro diario de la bodega (módulo del sidebar).
#
# Es la única puerta para CAMBIAR la información de Storage SMU: aquí se
# registran, editan y eliminan los movimientos del día, los alistamientos con
# detalle y el cierre del mes (IVA + observación). Informes → Storage SMU solo
# lee esto y aplica las fórmulas. Este módulo no calcula tarifas.
#
# Endpoints:
#   GET  /api/bodega_smu/mes?mes=YYYY-MM[&cliente_id=…] → registros, cierres y clientes tocados
#   POST /api/bodega_smu/guardar   (JSON)                → crea o edita un registro (por id)
#   POST /api/bodega_smu/eliminar  (JSON {id})           → baja lógica (eliminado = 1)
#   POST /api/bodega_smu/cierre    (JSON)                → IVA y observación del cliente en el mes
#   GET  /api/bodega_smu/clientes                         → clientes creados en el portal (todas las versiones)
#   POST /api/bodega_smu/cliente   (JSON)                → crea o edita un cliente y sus tarifas
#   POST /api/bodega_smu/cliente_eliminar (JSON)         → el cliente deja de aparecer desde un mes
#   GET  /api/bodega_smu/guardado?cliente_id=…&mes=…      → facturación guardada antes de la Bodega
#   POST /api/bodega_smu/importar  (JSON {cliente_id, mes}) → la convierte en registros de la Bodega
#
# Clientes nuevos: picapmongoprod.dashboard_storage_clientes (BodegaSmu::Clientes).
#
# Tabla: picapmongoprod.dashboard_bodega_smu (BodegaSmu, DDL en
# db/clickhouse/dashboard_bodega_smu.sql; se crea sola en el primer guardado).
#
# Roles: pibox, admin, it_tech, operaciones, financiero (espejado en
# dashboard.js → FLY_ROLES['nav-bodega_smu']; si cambia uno, cambiar el otro).

module Api
  class BodegaSmuController < ApplicationController
    before_action :authenticate_user!
    before_action :validar_rol_bodega_smu

    ROLES_PERMITIDOS = %w[admin it_tech operaciones financiero pibox].freeze
    # Tipo de cada posición, como SMU_CONFIG.posiciones (entero | monto | decimal).
    ENTEROS = %w[alistamientos].freeze   # estibas y estantes admiten fracciones (1/2 estante)

    # GET /api/bodega_smu/mes?mes=YYYY-MM[&cliente_id=…]
    def mes
      mes        = params[:mes].to_s.strip
      cliente_id = params[:cliente_id].to_s.strip.presence
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(BodegaSmu::MES)
      return error_param("Cliente inválido") if cliente_id && !cliente_id.match?(BodegaSmu::CLIENTE_ID)

      render json: { ok: true, mes: mes, **BodegaSmu.mes(mes, cliente_id) }
    rescue => e
      error_interno("mes", e)
    end

    # POST /api/bodega_smu/guardar
    # { id?, cliente_id, tipo: 'posiciones'|'alistamiento', fecha: 'YYYY-MM-DD', … }
    def guardar
      d    = cuerpo_json
      tipo = d["tipo"].to_s
      return error_param("Tipo de registro inválido") unless %w[posiciones alistamiento].include?(tipo)

      base = base_registro(d)
      return if performed?

      fila = tipo == "posiciones" ? campos_posiciones(d) : campos_alistamiento(d, base[:fecha])
      return if performed?

      BodegaSmu.escribir!(base.merge(fila).merge(tipo: tipo, nota: texto(d["nota"], 300)))
      render json: { ok: true, id: base[:id] }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("guardar", e)
    end

    # POST /api/bodega_smu/eliminar  { id }
    def eliminar
      id = cuerpo_json["id"].to_s.strip
      return error_param("Registro inválido") unless id.match?(BodegaSmu::ID)

      actual = BodegaSmu.leer(id)
      return error_param("El registro no existe o ya fue eliminado.") if actual.nil? || actual["eliminado"].to_i == 1

      BodegaSmu.escribir!(desde_fila(actual).merge(eliminado: true, usuario: current_usuario.to_s))
      render json: { ok: true }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("eliminar", e)
    end

    # POST /api/bodega_smu/cierre  { cliente_id, mes: 'YYYY-MM', iva_tratamiento, observacion }
    def cierre
      d          = cuerpo_json
      cliente_id = d["cliente_id"].to_s.strip
      mes        = d["mes"].to_s.strip
      iva        = d["iva_tratamiento"].to_s
      return error_param("Cliente inválido") unless cliente_id.match?(BodegaSmu::CLIENTE_ID)
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(BodegaSmu::MES)
      return error_param("Tratamiento de IVA inválido") unless BodegaSmu::IVA.include?(iva)

      id = "cierre:#{cliente_id}:#{mes}"
      actual = BodegaSmu.leer(id)
      BodegaSmu.escribir!(
        id: id, cliente_id: cliente_id, fecha: "#{mes}-01", tipo: "cierre",
        iva_tratamiento: iva, observacion: texto(d["observacion"], 2_000),
        creado_por: actual ? actual["creado_por"] : current_usuario.to_s,
        creado_en:  actual && actual["creado_txt"],
        usuario: current_usuario.to_s,
      )
      render json: { ok: true }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("cierre", e)
    end

    # GET /api/bodega_smu/guardado?cliente_id=…&mes=YYYY-MM
    # Facturación guardada en Storage SMU antes de la Bodega, para ofrecer
    # importarla cuando el cliente no tiene nada en la Bodega ese mes.
    def guardado
      cliente_id = params[:cliente_id].to_s.strip
      mes        = params[:mes].to_s.strip
      return error_param("Cliente inválido") unless cliente_id.match?(BodegaSmu::CLIENTE_ID)
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(BodegaSmu::MES)

      g = BodegaSmu.facturacion_guardada(cliente_id, mes)
      render json: { ok: true, guardado: g && g.except("detalle_json").merge("n_detalle" => parse_detalle(g).size) }
    rescue => e
      error_interno("guardado", e)
    end

    # POST /api/bodega_smu/importar { cliente_id, mes }
    # Convierte la facturación guardada antes de la Bodega en registros de la
    # Bodega (alistamientos con detalle, un registro de posiciones al cierre
    # del mes y el cierre con IVA y observación), para poder editarla aquí.
    # Storage SMU recalcula con las mismas fórmulas y da los mismos valores.
    def importar
      d          = cuerpo_json
      cliente_id = d["cliente_id"].to_s.strip
      mes        = d["mes"].to_s.strip
      return error_param("Cliente inválido") unless cliente_id.match?(BodegaSmu::CLIENTE_ID)
      return error_param("Mes inválido (YYYY-MM)") unless mes.match?(BodegaSmu::MES)
      return error_param("Este cliente ya tiene registros en la Bodega para ese mes.") if BodegaSmu.mes(mes, cliente_id)[:tocados].any?

      g = BodegaSmu.facturacion_guardada(cliente_id, mes)
      return error_param("No hay facturación guardada para ese cliente y mes.") unless g

      usuario = current_usuario.to_s
      nota    = "Importado de la facturación guardada por #{g['usuario']} el #{g['guardado_txt']}"
      ultimo  = (Date.iso8601("#{mes}-01").next_month - 1).iso8601
      detalle = parse_detalle(g)
      base    = { cliente_id: cliente_id, creado_por: usuario, usuario: usuario }

      detalle.each do |f|
        recibido = iso_dmy(f["recibido"])
        BodegaSmu.escribir!(base.merge(
          id: SecureRandom.uuid, tipo: "alistamiento", mes: mes,
          fecha: recibido || "#{mes}-01", fecha_salida: iso_dmy(f["salida"]), dias: f["dias"].to_s[/\A\d+\z/]&.to_i,
          piloto: texto(f["piloto"], 120), tipo_alistamiento: texto(f["tipo"], 40), descripcion: texto(f["descripcion"], 200),
          nota: recibido ? nota : "#{nota} (fecha de recibido original: #{texto(f['recibido'], 20)})",
        ))
      end

      # Con detalle, alistamientos y extras (Cross) salen del detalle.
      auto = detalle.any? ? %w[alistamientos extras] : []
      pos = BodegaSmu::POSICIONES.to_h { |k| [k.to_sym, (auto.include?(k) || g[k].to_f.zero?) ? nil : g[k].to_f] }
      if pos.values.any?
        BodegaSmu.escribir!(base.merge(pos).merge(id: SecureRandom.uuid, tipo: "posiciones", fecha: ultimo, nota: nota))
      end

      BodegaSmu.escribir!(base.merge(
        id: "cierre:#{cliente_id}:#{mes}", tipo: "cierre", fecha: "#{mes}-01",
        iva_tratamiento: BodegaSmu::IVA.include?(g["iva_tratamiento"].to_s) ? g["iva_tratamiento"].to_s : "",
        observacion: texto(g["observacion"], 2_000), nota: nota,
      ))
      render json: { ok: true, alistamientos: detalle.size }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("importar", e)
    end

    # GET /api/bodega_smu/clientes → versiones de los clientes creados en el portal
    def clientes
      render json: { ok: true, clientes: BodegaSmu::Clientes.todas }
    rescue => e
      error_interno("clientes", e)
    end

    # POST /api/bodega_smu/cliente
    # { cliente_id? (vacío = nuevo), desde: 'YYYY-MM', nombre, kam, ciudad, iva_tratamiento, conceptos: [...] }
    def cliente
      d      = cuerpo_json
      id     = d["cliente_id"].to_s.strip
      desde  = d["desde"].to_s.strip
      nombre = texto(d["nombre"], 80)
      kam    = texto(d["kam"], 80)
      ciudad = texto(d["ciudad"], 80)
      iva    = d["iva_tratamiento"].to_s
      return error_param("Escribe el nombre del cliente.") if nombre.empty?
      return error_param("Escribe el KAM.") if kam.empty?
      return error_param("Escribe la ciudad.") if ciudad.empty?
      return error_param("Mes de vigencia inválido (YYYY-MM)") unless desde.match?(BodegaSmu::MES)
      return error_param("Tratamiento de IVA inválido") unless BodegaSmu::IVA.include?(iva)

      conceptos = BodegaSmu::Clientes.normalizar_conceptos(d["conceptos"])
      return error_param(conceptos) if conceptos.is_a?(String)

      versiones = BodegaSmu::Clientes.todas
      if id.empty?
        id = BodegaSmu::Clientes.nuevo_id(nombre, versiones.map { |v| v["cliente_id"] })
      else
        return error_param("Cliente inválido") unless id.match?(BodegaSmu::Clientes::ID)
        return error_param("El cliente no existe.") unless versiones.any? { |v| v["cliente_id"] == id }
      end

      BodegaSmu::Clientes.escribir!(
        cliente_id: id, desde: desde, nombre: nombre, kam: kam, ciudad: ciudad,
        iva_tratamiento: iva, conceptos: conceptos, usuario: current_usuario.to_s,
      )
      render json: { ok: true, cliente_id: id }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("cliente", e)
    end

    # POST /api/bodega_smu/cliente_eliminar { cliente_id, desde: 'YYYY-MM' }
    # El cliente deja de aparecer desde ese mes (los meses anteriores y lo ya
    # facturado no se tocan). Si se creó ese mismo mes, desaparece del todo.
    def cliente_eliminar
      d     = cuerpo_json
      id    = d["cliente_id"].to_s.strip
      desde = d["desde"].to_s.strip
      return error_param("Cliente inválido") unless id.match?(BodegaSmu::Clientes::ID)
      return error_param("Mes inválido (YYYY-MM)") unless desde.match?(BodegaSmu::MES)

      versiones = BodegaSmu::Clientes.todas.select { |v| v["cliente_id"] == id }
      vigente = versiones.select { |v| v["desde_mes"] <= desde }.max_by { |v| v["desde_mes"] }
      return error_param("El cliente no existe en ese mes o ya fue eliminado.") if vigente.nil? || vigente["eliminado"].to_i == 1

      # La vigente se marca desde ese mes y también las versiones posteriores
      # (si no, el cliente "volvería" el mes de su siguiente cambio de tarifas).
      [vigente.merge("desde_mes" => desde), *versiones.select { |v| v["desde_mes"] > desde }].each do |v|
        BodegaSmu::Clientes.escribir!(
          cliente_id: id, desde: v["desde_mes"], nombre: v["nombre"], kam: v["kam"], ciudad: v["ciudad"],
          iva_tratamiento: v["iva_tratamiento"].to_s, conceptos: v["conceptos"], eliminado: true,
          usuario: current_usuario.to_s,
        )
      end
      render json: { ok: true }
    rescue JSON::ParserError
      error_param("JSON inválido")
    rescue => e
      error_interno("cliente_eliminar", e)
    end

    private

    def cuerpo_json = JSON.parse(request.raw_post.presence || "{}")

    def parse_detalle(g)
      v = JSON.parse(g["detalle_json"].to_s.presence || "[]")
      v.is_a?(Array) ? v.select { |x| x.is_a?(Hash) } : []
    rescue JSON::ParserError
      []
    end

    # 'D/M/AAAA' (formato del detalle) → 'AAAA-MM-DD', o nil.
    def iso_dmy(txt)
      m = %r{\A(\d{1,2})[/-](\d{1,2})[/-](\d{4})\z}.match(txt.to_s.strip)
      return nil unless m
      Date.new(m[3].to_i, m[2].to_i, m[1].to_i).iso8601
    rescue Date::Error
      nil
    end

    # id, cliente, fecha y autoría. Al editar conserva quién lo creó y cuándo.
    def base_registro(d)
      cliente_id = d["cliente_id"].to_s.strip
      fecha      = d["fecha"].to_s.strip
      id         = d["id"].to_s.strip
      return error_param("Cliente inválido") unless cliente_id.match?(BodegaSmu::CLIENTE_ID)
      return error_param("Fecha inválida") unless fecha_valida?(fecha)

      if id.empty?
        return { id: SecureRandom.uuid, cliente_id: cliente_id, fecha: fecha,
                 creado_por: current_usuario.to_s, usuario: current_usuario.to_s }
      end
      return error_param("Registro inválido") unless id.match?(BodegaSmu::ID) && !id.start_with?("cierre:")

      actual = BodegaSmu.leer(id)
      return error_param("El registro no existe o fue eliminado.") if actual.nil? || actual["eliminado"].to_i == 1
      return error_param("No se puede cambiar el tipo de un registro.") if actual["tipo"] != d["tipo"].to_s

      # Si la fecha no cambia, conserva el mes (alistamientos importados que se
      # recibieron el mes anterior siguen contando en el mes facturado).
      { id: id, cliente_id: cliente_id, fecha: fecha, mes: (actual["periodo"] if actual["fecha"] == fecha),
        creado_por: actual["creado_por"], creado_en: actual["creado_txt"], usuario: current_usuario.to_s }
    end

    # Movimiento del día. Vacío = no informado (NULL). Al menos un valor.
    def campos_posiciones(d)
      pos = d["posiciones"].is_a?(Hash) ? d["posiciones"] : {}
      out = {}
      BodegaSmu::POSICIONES.each do |k|
        v = pos[k]
        if v.nil? || v.to_s.strip.empty?
          out[k.to_sym] = nil
          next
        end
        n = Float(v.to_s, exception: false)
        return error_param("#{k.capitalize}: valor inválido") if n.nil? || !n.finite? || n.negative? || n > 1e12
        return error_param("#{k.capitalize}: debe ser un número entero") if ENTEROS.include?(k) && n != n.round
        out[k.to_sym] = n
      end
      return error_param("Registra al menos una posición.") if out.values.all?(&:nil?)
      out
    end

    # Alistamiento con detalle. fecha = recibido; la salida puede llegar después
    # (se edita el registro). Días = salida − recibido + 1, como el Excel.
    def campos_alistamiento(d, recibido)
      salida = d["fecha_salida"].to_s.strip.presence
      return error_param("Fecha de salida inválida") if salida && !fecha_valida?(salida)
      dias = salida && (Date.iso8601(salida) - Date.iso8601(recibido)).to_i + 1
      return error_param("La fecha de salida no puede ser anterior a la de recibido.") if dias && dias < 1

      tipo_al = texto(d["tipo_alistamiento"], 40)
      return error_param("Tipo de alistamiento inválido") unless tipo_al.empty? || tipo_al.match?(/\A[[:alpha:] ]+\z/)

      { fecha_salida: salida, dias: dias, piloto: texto(d["piloto"], 120),
        tipo_alistamiento: tipo_al, descripcion: texto(d["descripcion"], 200) }
    end

    # Fila leída de la tabla → hash de BodegaSmu.escribir! (para la baja lógica).
    def desde_fila(f)
      num = ->(v) { v.nil? ? nil : v.to_f }
      {
        id: f["id"], cliente_id: f["cliente_id"], fecha: f["fecha"], mes: f["periodo"], tipo: f["tipo"],
        **BodegaSmu::POSICIONES.to_h { |k| [k.to_sym, num.(f[k])] },
        fecha_salida: f["fecha_salida"], dias: f["dias"], piloto: f["piloto"].to_s,
        tipo_alistamiento: f["tipo_alistamiento"].to_s, descripcion: f["descripcion"].to_s,
        iva_tratamiento: f["iva_tratamiento"].to_s, observacion: f["observacion"].to_s, nota: f["nota"].to_s,
        creado_por: f["creado_por"].to_s, creado_en: f["creado_txt"],
      }
    end

    def fecha_valida?(s)
      return false unless s.match?(BodegaSmu::FECHA)
      d = Date.iso8601(s)
      d.year.between?(2024, Date.current.year + 1)
    rescue Date::Error
      false
    end

    def texto(v, max = 200) = v.to_s.strip[0, max]

    def error_param(msg) = render(json: { ok: false, error: msg }, status: :bad_request)

    def error_interno(accion, e)
      Rails.logger.error("[BodegaSmuController##{accion}] #{e.class}: #{e.message}")
      render_error_publico(e)
    end

    def validar_rol_bodega_smu
      return if ROLES_PERMITIDOS.include?(current_rol.to_s)
      render json: {
        ok: false,
        error: "Acceso restringido — solo roles: #{ROLES_PERMITIDOS.join(', ')}. Tu rol: #{current_rol || 'sin rol'}",
      }, status: :forbidden
    end
  end
end
