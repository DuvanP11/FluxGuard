# app/services/extractos_picash_excel_builder.rb
# v3.3.165 — Excel del Extracto Picash (adjunto del email y descarga).
#
# Hojas:
#   1. "Extracto"     — cabecera (empresa, titular, cuenta, período) + resumen.
#   2. "Pagos RRHH"   — sólo los BatchDispersion del período.
#   3. "Movimientos"  — todos los movimientos del período con saldo registrado.
#
# `datos` es el hash de ExtractosPicashService.construir; `edicion` son los campos
# que el usuario ajustó en el editor de la página (empresa, cargo, salarios, etc.).
require "caxlsx"

class ExtractosPicashExcelBuilder
  MORADO    = "9726D7".freeze
  MORADO_DK = "5B1A82".freeze
  GRIS      = "F3F0F8".freeze
  # Sin comillas dobles: caxlsx 4.5 no las escapa en styles.xml y el archivo
  # queda con XML inválido (openpyxl lo rechaza; Excel lo "repara" a ciegas).
  COP_FMT   = "$ #,##0;[Red]-$ #,##0;$ 0".freeze

  def self.build(datos:, edicion:)
    new(datos, edicion).call
  end

  def initialize(datos, edicion)
    @d = datos.deep_symbolize_keys
    @e = (edicion || {}).to_h.deep_symbolize_keys
  end

  def call
    pkg = Axlsx::Package.new
    wb  = pkg.workbook
    estilos(wb)
    hoja_extracto(wb)
    hoja_rrhh(wb)
    hoja_movimientos(wb)
    pkg.to_stream.read
  end

  private

  def estilos(wb)
    s = wb.styles
    @st = {
      titulo:  s.add_style(b: true, sz: 16, fg_color: MORADO_DK),
      banda:   s.add_style(b: true, fg_color: "FFFFFF", bg_color: MORADO, alignment: { horizontal: :center }),
      hdr:     s.add_style(b: true, fg_color: "FFFFFF", bg_color: MORADO_DK, border: { style: :thin, color: "B0B0B0" }),
      lbl:     s.add_style(b: true, fg_color: "5F5876", bg_color: GRIS),
      txt:     s.add_style(border: { style: :thin, color: "E5E1EE" }),
      cop:     s.add_style(format_code: COP_FMT, border: { style: :thin, color: "E5E1EE" }),
      cop_b:   s.add_style(format_code: COP_FMT, b: true, bg_color: GRIS, border: { style: :thin, color: "B0B0B0" }),
      lbl_b:   s.add_style(b: true, bg_color: GRIS, border: { style: :thin, color: "B0B0B0" }),
    }
  end

  def v(k, fallback = "")
    val = @e[k]
    val.nil? || val.to_s.strip.empty? ? fallback : val.to_s
  end

  def periodo
    d = @d[:periodo] || {}
    [v(:desde, d[:desde].to_s), v(:hasta, d[:hasta].to_s)]
  end

  # Movimientos del período (mismo filtro que la página).
  def movs_periodo
    desde, hasta = periodo
    (@d[:movimientos] || []).select do |m|
      f = m[:fecha].to_s[0, 10]
      (desde.empty? || f >= desde) && (hasta.empty? || f <= hasta)
    end
  end

  def num(x)
    x.nil? || x.to_s.strip.empty? ? nil : x.to_f
  end

  def hoja_extracto(wb)
    r = @d[:resumen] || {}
    t = @d[:titular] || {}
    c = @d[:cuenta]  || {}
    desde, hasta = periodo
    wb.add_worksheet(name: "Extracto") do |ws|
      ws.add_row ["EXTRACTO DE CUENTA PICASH"], style: @st[:titulo]
      ws.add_row [v(:empresa, "DIGITAL PLATFORMS COLOMBIA S.A.S"), "", "NIT", v(:nit, "901381198")]
      ws.add_row [v(:direccion), "", "Tel.", v(:telefono)]
      ws.add_row [v(:ciudad), "", "Email", v(:email)]
      ws.add_row []
      ws.add_row ["ESTADO DE CUENTA", "", "", ""], style: @st[:banda]
      ws.add_row ["Desde", desde, "Hasta", hasta], style: [@st[:lbl], @st[:txt], @st[:lbl], @st[:txt]]
      ws.add_row ["Número de cuenta", v(:numero, c[:numero].to_s), "Banco", "#{v(:banco, c[:banco].to_s)} · #{v(:tipo, c[:tipo].to_s)}"], style: [@st[:lbl], @st[:txt], @st[:lbl], @st[:txt]], types: [:string] * 4
      ws.add_row ["Generado", v(:generacion, Date.today.strftime("%Y-%m-%d")), "ID Picash", @d[:wallet_id].to_s], style: [@st[:lbl], @st[:txt], @st[:lbl], @st[:txt]]
      ws.add_row []
      ws.add_row ["TITULAR", "", "", ""], style: @st[:banda]
      ws.add_row ["Nombre", v(:nombre, t[:nombre].to_s), "Documento", v(:documento, t[:documento].to_s)], style: [@st[:lbl], @st[:txt], @st[:lbl], @st[:txt]], types: [:string] * 4
      ws.add_row ["Cargo", v(:cargo), "Fecha de ingreso", v(:ingreso)], style: [@st[:lbl], @st[:txt], @st[:lbl], @st[:txt]]
      ws.add_row ["Salario básico", num(@e[:salario_basico]), "Salario Picash", num(@e[:salario_picash])], style: [@st[:lbl], @st[:cop], @st[:lbl], @st[:cop]]
      ws.add_row []
      ws.add_row ["RESUMEN", "", "", ""], style: @st[:banda]
      ws.add_row ["Saldo anterior", num(r[:saldo_anterior]), "Movimientos en el período", r[:movimientos]], style: [@st[:lbl], @st[:cop], @st[:lbl], @st[:txt]]
      ws.add_row ["Total abonos (#{r.dig(:abonos, :cantidad)})", num(r.dig(:abonos, :valor)), "Pagos RRHH (#{r.dig(:rrhh, :cantidad)})", num(r.dig(:rrhh, :valor))], style: [@st[:lbl], @st[:cop], @st[:lbl], @st[:cop]]
      ws.add_row ["Total cargos (#{r.dig(:cargos, :cantidad)})", num(r.dig(:cargos, :valor)), "Saldo en billetera (hoy)", num(c[:saldo_billetera])], style: [@st[:lbl], @st[:cop], @st[:lbl], @st[:cop]]
      ur = c[:ultimo_retiro] || {}
      ws.add_row ["Saldo según movimientos", num(r[:saldo_final]), "Último retiro", "#{ur[:fecha]} · ##{ur[:consecutivo]}"], style: [@st[:lbl_b], @st[:cop_b], @st[:lbl], @st[:txt]]
      ws.add_row []
      ws.add_row [v(:nota)]
      ws.column_widths 28, 22, 26, 34
      ws.merge_cells "A1:D1"
      ws.merge_cells "A6:D6"; ws.merge_cells "A11:D11"; ws.merge_cells "A16:D16"
    end
  end

  def hoja_rrhh(wb)
    filas = movs_periodo.select { |m| m[:rrhh] }
    wb.add_worksheet(name: "Pagos RRHH") do |ws|
      ws.add_row ["Fecha", "Descripción", "Detalle", "Referencia", "Valor"], style: @st[:hdr]
      filas.each do |m|
        ws.add_row [m[:fecha], m[:descripcion], m[:detalle], m[:referencia].presence || m[:id].to_s[-8..], num(m[:valor])],
                   style: [@st[:txt], @st[:txt], @st[:txt], @st[:txt], @st[:cop]]
      end
      ws.add_row ["TOTAL", "#{filas.size} pago(s)", "", "", filas.sum { |m| m[:valor].to_f }], style: [@st[:lbl_b], @st[:lbl_b], @st[:lbl_b], @st[:lbl_b], @st[:cop_b]]
      ws.column_widths 20, 26, 36, 14, 16
      ws.auto_filter = "A1:E#{[filas.size, 1].max + 1}"
    end
  end

  def hoja_movimientos(wb)
    filas = movs_periodo
    wb.add_worksheet(name: "Movimientos") do |ws|
      ws.add_row ["Fecha", "Descripción", "Detalle", "Referencia", "Tipo", "Estado", "Moneda", "Valor", "Saldo registrado"], style: @st[:hdr]
      filas.each do |m|
        estado = m[:estado] == -1 ? "Rechazado" : (m[:rrhh] ? "RRHH" : "")
        ws.add_row [m[:fecha], m[:descripcion], m[:detalle], m[:referencia].presence || m[:id].to_s[-8..], m[:tipo], estado, m[:moneda], num(m[:valor]), num(m[:saldo_despues])],
                   style: [@st[:txt]] * 7 + [@st[:cop], @st[:cop]]
      end
      ws.column_widths 20, 28, 34, 14, 44, 11, 8, 16, 18
      ws.auto_filter = "A1:I#{[filas.size, 1].max + 1}"
      ws.sheet_view.pane { |p| p.top_left_cell = "A2"; p.state = :frozen; p.y_split = 1 }
    end
  end
end
