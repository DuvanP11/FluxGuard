# app/services/mensaje_email_service.rb
# El "Mensaje" que el usuario escribe en cualquier modal de Enviar por email.
#
# ── Por qué existe ──────────────────────────────────────────────────────────
# Cada módulo tenía su propia copia de esto:
#
#   msj_html = mensaje.to_s.empty? ? "" :
#     %Q(<p ...><strong>Mensaje:</strong> #{ERB::Util.h(mensaje)}</p>)
#
# Un solo `<p>` con el texto escapado, así que TODOS los saltos de línea se
# perdían: un mensaje de cuatro párrafos llegaba como un bloque corrido dentro
# de una cajita amarilla, y la gente no lo leía.
#
# Ahora el modal manda HTML (negrita, cursiva, subrayado, color de letra y de
# fondo) y acá se limpia con lista blanca antes de meterlo en el correo. Lo que
# llega del navegador es texto de usuario: NUNCA se interpola crudo.
#
# ── Qué sobrevive a la limpieza ─────────────────────────────────────────────
#   Etiquetas   b strong i em u s strike span p div br a ul ol li
#   Atributos   style (en todas) · href (sólo en <a>, y sólo http/https/mailto)
#   CSS         color · background-color · font-weight · font-style ·
#               text-decoration — cada uno validado contra su propio formato.
# Todo lo demás se descarta. Las etiquetas peligrosas (script, iframe, …) se
# borran con contenido incluido; las simplemente no permitidas se desenvuelven
# conservando el texto de adentro.
require "nokogiri"

module MensajeEmailService
  # Tope de caracteres del mensaje. Antes era 1.000 sobre texto plano; con HTML
  # las etiquetas se comen ese presupuesto enseguida.
  LIMITE_CARACTERES = 20_000

  TAGS_PERMITIDOS = %w[b strong i em u s strike span p div br a ul ol li].freeze

  # Estas se van con todo lo que tengan adentro (el texto de un <script> no es
  # texto que el usuario quiso escribir).
  TAGS_DESTRUCTIVOS = %w[
    script style iframe object embed link meta head title base
    form input button select textarea svg math noscript template
  ].freeze

  # Propiedad CSS => formato válido de su valor.
  COLOR = /\A(#[0-9a-f]{3}|#[0-9a-f]{6}|rgb\(\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}\s*\)|rgba\(\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*(0|1|0?\.\d+)\s*\)|[a-z]{3,20})\z/i
  CSS_PERMITIDO = {
    "color"            => COLOR,
    "background-color" => COLOR,
    "font-weight"      => /\A(bold|bolder|normal|lighter|[1-9]00)\z/i,
    "font-style"       => /\A(italic|normal|oblique)\z/i,
    "text-decoration"  => /\A(none|underline|line-through|underline line-through|line-through underline)\z/i,
  }.freeze

  # Espaciado de párrafo. Va inline y no en un <style> porque los clientes de
  # correo descartan las hojas de estilo.
  #
  # Sólo se le pone a los <p>, NUNCA a los <div>. El editor del navegador
  # modela una línea por <div> y una línea en blanco como <div><br></div>: si
  # se le agrega margen a cada uno, dos renglones seguidos salen separados en
  # el correo aunque el usuario los haya escrito pegados, y las líneas en
  # blanco quedan con el doble de aire. Sin margen, el correo se ve igualito
  # al editor. Los <p> en cambio los genera este mismo servicio (camino de
  # texto plano), uno por párrafo y sin separador en el medio, así que ahí el
  # margen es el que hace el trabajo.
  ESTILO_PARRAFO = "margin:0 0 10px 0".freeze

  ESQUEMAS_HREF = %w[http https mailto].freeze

  module_function

  # Punto de entrada de los controllers: toma `params[:mensaje]` crudo y
  # devuelve HTML listo y seguro para incrustar en el correo ("" si venía vacío).
  def normalizar(raw)
    texto = raw.to_s.strip
    return "" if texto.empty?

    texto = texto[0, LIMITE_CARACTERES]
    html  = parece_html?(texto) ? sanitizar(texto) : desde_texto_plano(texto)
    # Un mensaje que era sólo etiquetas vacías (<div><br></div>) no es mensaje.
    sin_texto?(html) ? "" : html
  end

  # Bloque que se inserta en el cuerpo del correo. Devuelve "" si no hay
  # mensaje, así que los llamadores lo pueden interpolar sin preguntar.
  #
  # El recuadro es NEUTRO a propósito: si el usuario eligió color de letra o de
  # fondo, el suyo tiene que leerse, no pelearse con el de la caja.
  def bloque(html, acento: "#6B21A8")
    return "" if html.to_s.strip.empty?

    <<~HTML
      <table width="100%" cellpadding="0" cellspacing="0" border="0" role="presentation" style="margin:16px 0">
        <tr>
          <td style="background:#FFFFFF;border:1px solid #E5E7EB;border-left:4px solid #{acento};border-radius:6px;padding:14px 18px">
            <div style="font-size:10px;font-weight:700;letter-spacing:0.08em;text-transform:uppercase;color:#9CA3AF;margin:0 0 8px">Mensaje</div>
            <div style="font-size:14px;line-height:1.6;color:#1F2937">#{html}</div>
          </td>
        </tr>
      </table>
    HTML
  end

  # Atajo para el caso más común: normalizar y envolver en un solo paso.
  def bloque_desde(raw, acento: "#6B21A8")
    bloque(normalizar(raw), acento: acento)
  end

  # ── internas ──────────────────────────────────────────────────────────────

  # ¿Trae alguna etiqueta de las que produce el editor? Si no, es texto plano y
  # se trata como tal (así un "5 < 10" no se rompe).
  def parece_html?(texto)
    texto.match?(%r{<\s*/?\s*(#{TAGS_PERMITIDOS.join('|')})[\s/>]}i)
  end

  # Texto plano → HTML: línea en blanco separa párrafos, salto simple es <br>.
  def desde_texto_plano(texto)
    texto.gsub(/\r\n?/, "\n").split(/\n{2,}/).map do |bloque_txt|
      lineas = bloque_txt.split("\n").map { |l| ERB::Util.h(l) }.join("<br>")
      %(<p style="#{ESTILO_PARRAFO}">#{lineas}</p>)
    end.join
  end

  def sanitizar(html)
    frag = Nokogiri::HTML.fragment(html)

    frag.traverse do |nodo|
      next unless nodo.element?

      nombre = nodo.name.to_s.downcase
      if TAGS_DESTRUCTIVOS.include?(nombre)
        nodo.remove
        next
      end
      unless TAGS_PERMITIDOS.include?(nombre)
        # No permitida pero inofensiva (font, h1, table…): se conserva el texto.
        nodo.replace(nodo.children)
        next
      end

      limpiar_atributos(nodo, nombre)
    end

    frag.to_html
  end

  def limpiar_atributos(nodo, nombre)
    nodo.attribute_nodes.each do |attr|
      clave = attr.name.to_s.downcase
      case clave
      when "style" then nil # se reescribe abajo
      when "href"
        nodo.remove_attribute(attr.name) unless nombre == "a" && href_segura?(attr.value)
      else
        nodo.remove_attribute(attr.name)
      end
    end

    estilo = css_seguro(nodo["style"])
    # `margin` no está en la lista blanca de CSS, así que esto no puede chocar
    # con nada que haya escrito el usuario.
    estilo = [ESTILO_PARRAFO, estilo].reject { |x| x.nil? || x.empty? }.join(";") if nombre == "p"

    if estilo.nil? || estilo.empty?
      nodo.remove_attribute("style")
    else
      nodo["style"] = estilo
    end

    # Los enlaces salen a pestaña nueva y sin filtrar el referer.
    if nombre == "a" && nodo["href"]
      nodo["target"] = "_blank"
      nodo["rel"]    = "noopener noreferrer"
    end
  end

  def css_seguro(style)
    return nil if style.to_s.strip.empty?

    style.to_s.split(";").map do |decl|
      prop, valor = decl.split(":", 2)
      next if valor.nil?
      prop  = prop.to_s.strip.downcase
      valor = valor.to_s.strip
      patron = CSS_PERMITIDO[prop]
      next if patron.nil?
      # Cinturón y tirantes: aunque el patrón ya es estricto, nada que huela a
      # url()/expression()/escapes entra.
      next if valor.match?(/url\(|expression|javascript:|@import|\\/i)
      next unless valor.match?(patron)
      "#{prop}:#{valor}"
    end.compact.join(";")
  end

  def href_segura?(valor)
    v = valor.to_s.strip
    return false if v.empty?
    esquema = v[/\A([a-z][a-z0-9+.\-]*):/i, 1]
    return true if esquema.nil? # relativa
    ESQUEMAS_HREF.include?(esquema.downcase)
  end

  def sin_texto?(html)
    Nokogiri::HTML.fragment(html.to_s).text.gsub(/[[:space:]]| /, "").empty?
  end
end
