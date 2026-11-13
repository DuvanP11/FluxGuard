# app/services/motivo_mapper.rb
# Mapea texto libre de motivo de bloqueo al motivo oficial más cercano.
# Replica mapear_motivo() de api.py Python.
# Quita tildes (NFD) para hacer match insensible a acentos.

module MotivoMapper
  # Mapeo keyword → motivo oficial.
  # IMPORTANTE: el orden importa — se evalúa de arriba abajo y se devuelve
  # el primer match. Las keywords más específicas van primero.
  KEYWORDS_MOTIVOS = [
    [["cobrar dos", "doble cobro", "dos veces", "diferentes medios de pago"],      "Cobrar dos o más veces el mismo servicio"],
    [["cobros adicionales", "cobro adicional"],                                    "Realizar cobros adicionales no acordados"],
    [["no cumplir con la totalidad"],                                              "No cumplir con la totalidad del servicio"],
    [["fake gps", "modificar la ubicacion", "finaliza el servicio", "modificar ubicacion"], "Modificar ubicación de destino (Fake GPS)"],
    [["no devolver el vehiculo", "arrendataria"],                                  "No devolver vehículo al arrendatario"],
    [["cobrar el valor del servicio en tarjeta", "cobrar en tc", "picash y no realizarlo"], "Cobrar en TC/Pica$h y no realizar el servicio"],
    [["no prestar el servicio por no aceptar el metodo de pago", "no aceptar el metodo de pago"], "No prestar servicio por método de pago"],
    [["cobro excesivo", "tarifa excesiva", "cobro excesivo en la tarifa"],         "Cobro excesivo en tarifa"],
    [["vehiculo diferente", "vehiculo registrado"],                                "Servicio con vehículo diferente al registrado"],
    [["preguntar el lugar de destino y negarse"],                                  "Preguntar destino y negarse a prestar servicio"],
    [["vocabulario adecuado", "agente de servicio al cliente", "no manejar un vocabulario"], "Vocabulario inadecuado con agente SAC"],
    [["no devolver", "dinero que sobre", "efectivo"],                              "No devolver dinero sobrante al usuario"],
    [["solicitar al usuario", "cancelar el servicio para no prestarlo"],           "Solicitar al usuario cancelar para no prestar"],
    [["no pagar el valor del servicio al usuario prestador"],                      "No pagar valor del servicio al prestador"],
    [["cancelar los servicios para evitar pagar la comision", "evadir comision", "cancelar servicios para"], "Cancelar servicios para evadir comisión"],
    [["insultar al usuario prestador"],                                            "Insultar al usuario prestador"],
    [["bonificacion por cancelacion", "solicitar al usuario consumidor cancelar el servicio y si realizarlo"], "Solicitar cancelación para generar bonificación"],
    [["cancelar servicios de forma reiterada"],                                    "Cancelar servicios de forma reiterada"],
    [["comercializar o vender saldos", "picash entre"],                            "Comercializar saldos Pica$h"],
    [["insultar o amenazar", "chat del servicio"],                                 "Insultar o amenazar por chat"],
    [["documento que no corresponda"],                                             "Registrar documento que no corresponde"],
    [["cuenta nueva cuando se haya cancelado", "crear una cuenta nueva"],          "Crear cuenta nueva con cuenta cancelada"],
    [["fraude dentro de la app", "realizar cualquier fraude"],                     "Fraude dentro de la APP"],
    [["estafa dentro de la app", "realizar cualquier estafa"],                     "Estafa dentro de la APP"],
    [["alterar cualquier documento", "datos registrados en la app"],               "Alterar documentos o datos en la APP"],
    [["prestar o alquilar su cuenta", "cuenta de otro usuario"],                   "Prestar o alquilar cuenta personal"],
    [["hurtar las pertenencias", "hurtar"],                                        "Hurtar pertenencias del usuario"],
    [["amenazar o atentar contra", "atentar contra de la vida"],                   "Amenazar contra la vida del usuario"],
    [["arma de fuego", "arma blanca", "elemento que pueda atentar"],               "Portar armas al prestar el servicio"],
    [["mal estado al destinatario"],                                               "Entregar paquete en mal estado"],
    [["no entregar el paquete al destinatario el mismo dia"],                      "No entregar paquete el mismo día"],
    [["paquete incompleto"],                                                       "Entregar paquete incompleto"],
    [["direccion equivocada"],                                                     "Entregar paquete en dirección equivocada"],
    [["no entregar el dinero recaudado a pibox"],                                  "No entregar dinero recaudado a Pibox"],
    [["no entregar el paquete al destinatario"],                                   "No entregar paquete al destinatario"],
    [["apropiarse del paquete"],                                                   "Apropiarse del paquete"],
    [["sustancia ilicita", "peligrosa"],                                           "Solicitar envío de sustancias ilícitas"],
    [["comparendo d12"],                                                           "Presentar comparendo D12 fraudulento"],
    [["no finalizar el servicio en el lugar de destino"],                          "No finalizar servicio en destino"],
    [["negarse a prestar el soat", "soat"],                                        "Negarse a presentar SOAT en accidente"],
    [["malas practicas en la prestacion del servicio"],                            "Malas prácticas en prestación del servicio"],
    [["normas basicas de seguridad", "casco", "chaleco reflectivo"],               "No cumplir normas de seguridad (casco/chaleco)"],
    [["normas de transito", "maniobras peligrosas"],                               "Conducción peligrosa o sin respetar tránsito"],
    [["hostigar", "comportamiento vulgar", "obsceno"],                             "Hostigar/molestar con comportamiento vulgar"],
    [["evidencias de haber realizado el servicio", "no tomar correctamente las evidencias"], "No tomar evidencias del servicio"],
    [["accion de mejora"],                                                         "Incumplir acción de mejora propuesta"],
    [["horario establecido"],                                                      "Incumplir horario establecido"],
    [["no asistir al servicio programado"],                                        "No asistir al servicio programado"],
    [["insultar al cliente"],                                                      "Insultar al cliente"],
    [["no entregar el paquete"],                                                   "No entregar paquete"],
    [["no entregar del recaudo"],                                                  "No entregar recaudo del paquete"],
    [["servicios corporativos"],                                                   "Malas prácticas en servicios corporativos"],
    # v3.3.138: la plantilla de CANCELACIÓN por validación de la cuenta ("...con
    # base en la facultad discrecional que tenemos de imponer sanciones...,
    # hemos tomado la decisión de cancelar su cuenta") es la que Monitoreo usa
    # para ejecutar la falta grave de antecedentes penales. Antes caía en
    # "En Validación por Monitoreo" por su primera frase ("Luego de realizar una
    # validación de su cuenta"), que es un estado de gestión y no una falta: el
    # bloqueo quedaba fuera de la tabla de faltas aunque fuera una expulsión ya
    # ejecutada. Va ANTES de la entrada de validación a propósito, para ganarle.
    #
    # La keyword es "facultad discrecional" y no la frase de las políticas
    # internas: en los 231 mensajes de esta plantilla que hay desde 2026-01-01
    # (125 con comilla inicial + 106 sin ella) las dos frases van SIEMPRE juntas,
    # así que la segunda no suma cobertura y sí sería la que podría secuestrar
    # una plantilla futura de suspensión temporal redactada parecido.
    [["antecedentes penales", "facultad discrecional"],                            "Tener antecedentes penales"],
    # v3.3.138: plantilla de SUSPENSIÓN PREVENTIVA mientras Monitoreo revisa
    # ("...podría representar un incumplimiento de las políticas de seguridad de
    # la plataforma... suspendida de manera preventiva y temporal... Chat
    # Central..."). No nombra la falta concreta, así que antes no matcheaba
    # ninguna keyword y caía al fallback de 80 caracteres — un motivo distinto
    # por cada fecha límite que trae el texto, todos en el balde de "otros".
    # OJO: "chat central" NO sirve como keyword — desde 2026-01-01 hay 1670
    # suspensiones que lo mencionan y son las plantillas de las faltas concretas,
    # contra 16 de esta. Las dos frases de abajo sólo aparecen en esta plantilla.
    [["incumplimiento de las politicas de seguridad", "suspendida de manera preventiva"],
                                                                                   "Actividad identificada como de alto riesgo según las políticas de la plataforma"],
    # v2.6: nuevos keywords detectados en data real
    # v3.3.127: Monitoreo pidió el nombre operativo, no la descripción del texto
    # crudo: la cuenta queda en revisión, no "suspendida por validación".
    # "en validacion" cubre las notas que el equipo escribe a mano en el campo
    # message ("EN VALIDACIÓN", "EN VALIDACIÓN POR PAQUETE NO ENTREGADO",
    # "CUENTA EN VALIDACIÓN"). Va al final de la lista a propósito: cualquier
    # keyword más específica gana primero.
    [["luego de realizar una validacion", "en validacion"],                        "En Validación por Monitoreo"],
  ].freeze

  # v2.6 (May 2026): clasificación oficial de cada motivo en (lado, servicio).
  # Basado en la tabla de FALTAS de Picap compartida por el cliente.
  #   lado: :prestador (piloto), :consumidor (pasajero), :ambiguo (cualquiera)
  #         :consumidor_salvo_prestador → pasajero, salvo que el bloqueo se le
  #         haya aplicado al piloto (ver aplicar_clasificacion!)
  #   servicio: :pibox, :rent, :general (cuando aplica a ambos)
  # Si lado != :ambiguo, override la clasificación enrollment-based.
  # Si servicio != :general y lado=:prestador, override tipo_cuenta a Piloto X.
  MOTIVO_CLASIFICACION = {
    # ── PRESTADOR + Pibox (FALTAS PARTICULARES PIBOX) ──
    "Entregar paquete en mal estado"                  => { lado: :prestador, servicio: :pibox },
    "No entregar paquete el mismo día"                => { lado: :prestador, servicio: :pibox },
    "Entregar paquete incompleto"                     => { lado: :prestador, servicio: :pibox },
    "Entregar paquete en dirección equivocada"        => { lado: :prestador, servicio: :pibox },
    "No entregar dinero recaudado a Pibox"            => { lado: :prestador, servicio: :pibox },
    "No entregar paquete al destinatario"             => { lado: :prestador, servicio: :pibox },
    "Apropiarse del paquete"                          => { lado: :prestador, servicio: :pibox },
    "Presentar comparendo D12 fraudulento"            => { lado: :prestador, servicio: :pibox },
    "No tomar evidencias del servicio"                => { lado: :prestador, servicio: :pibox },
    "Incumplir acción de mejora propuesta"            => { lado: :prestador, servicio: :pibox },
    "Incumplir horario establecido"                   => { lado: :prestador, servicio: :pibox },
    "No asistir al servicio programado"               => { lado: :prestador, servicio: :pibox },
    "Insultar al cliente"                             => { lado: :prestador, servicio: :pibox },
    "No entregar paquete"                             => { lado: :prestador, servicio: :pibox },
    "No entregar recaudo del paquete"                 => { lado: :prestador, servicio: :pibox },
    "Malas prácticas en servicios corporativos"       => { lado: :prestador, servicio: :pibox },
    # ── PRESTADOR + Rent (FALTAS PARTICULARES RENT) ──
    "No finalizar servicio en destino"                => { lado: :prestador, servicio: :rent },
    "Negarse a presentar SOAT en accidente"           => { lado: :prestador, servicio: :rent },
    "Malas prácticas en prestación del servicio"      => { lado: :prestador, servicio: :rent },
    "No cumplir normas de seguridad (casco/chaleco)"  => { lado: :prestador, servicio: :rent },
    "Conducción peligrosa o sin respetar tránsito"    => { lado: :prestador, servicio: :rent },
    "No devolver vehículo al arrendatario"            => { lado: :prestador, servicio: :rent },
    # ── PRESTADOR + General (FALTAS GENERALES) ──
    "Cobrar dos o más veces el mismo servicio"        => { lado: :prestador, servicio: :general },
    "Realizar cobros adicionales no acordados"        => { lado: :prestador, servicio: :general },
    "No cumplir con la totalidad del servicio"        => { lado: :prestador, servicio: :general },
    "Modificar ubicación de destino (Fake GPS)"       => { lado: :prestador, servicio: :general },
    "Cobrar en TC/Pica$h y no realizar el servicio"   => { lado: :prestador, servicio: :general },
    "No prestar servicio por método de pago"          => { lado: :prestador, servicio: :general },
    "Cobro excesivo en tarifa"                        => { lado: :prestador, servicio: :general },
    "Servicio con vehículo diferente al registrado"   => { lado: :prestador, servicio: :general },
    "Preguntar destino y negarse a prestar servicio"  => { lado: :prestador, servicio: :general },
    "No devolver dinero sobrante al usuario"          => { lado: :prestador, servicio: :general },
    "Solicitar al usuario cancelar para no prestar"   => { lado: :prestador, servicio: :general },
    "Cancelar servicios para evadir comisión"         => { lado: :prestador, servicio: :general },
    "Solicitar cancelación para generar bonificación" => { lado: :prestador, servicio: :general },
    "Portar armas al prestar el servicio"             => { lado: :prestador, servicio: :general },
    # v3.3.127: Monitoreo lo reclasifica como falta del piloto, aplique a Rent o
    # a Pibox (el servicio concreto sale de service_types de la suspensión).
    "Prestar o alquilar cuenta personal"              => { lado: :prestador, servicio: :general },
    # ── CONSUMIDOR (acciones del pasajero contra el prestador o app) ──
    "No pagar valor del servicio al prestador"        => { lado: :consumidor, servicio: :general },
    "Insultar al usuario prestador"                   => { lado: :consumidor, servicio: :general },
    "Hurtar pertenencias del usuario"                 => { lado: :consumidor, servicio: :general },
    "Solicitar envío de sustancias ilícitas"          => { lado: :consumidor, servicio: :general },
    # v3.3.127: Monitoreo lo reclasifica como falta del pasajero.
    "Comercializar saldos Pica$h"                     => { lado: :consumidor, servicio: :general },
    # ── CONSUMIDOR salvo que se haya bloqueado al piloto ──
    # v3.3.127: el hostigamiento se cuenta en Pasajero, pero cuando la suspensión
    # se ejecutó del lado piloto (driver_suspensions) se respeta tal cual.
    "Hostigar/molestar con comportamiento vulgar"     => { lado: :consumidor_salvo_prestador, servicio: :general },
    # ── AMBIGUO (cualquier lado, dejar enrollment-based) ──
    "Vocabulario inadecuado con agente SAC"           => { lado: :ambiguo,    servicio: :general },
    "Cancelar servicios de forma reiterada"           => { lado: :ambiguo,    servicio: :general },
    "Insultar o amenazar por chat"                    => { lado: :ambiguo,    servicio: :general },
    "Registrar documento que no corresponde"          => { lado: :ambiguo,    servicio: :general },
    "Crear cuenta nueva con cuenta cancelada"         => { lado: :ambiguo,    servicio: :general },
    "Fraude dentro de la APP"                         => { lado: :ambiguo,    servicio: :general },
    "Estafa dentro de la APP"                         => { lado: :ambiguo,    servicio: :general },
    "Alterar documentos o datos en la APP"            => { lado: :ambiguo,    servicio: :general },
    "Amenazar contra la vida del usuario"             => { lado: :ambiguo,    servicio: :general },
    "Tener antecedentes penales"                      => { lado: :ambiguo,    servicio: :general },
    "En Validación por Monitoreo"                     => { lado: :ambiguo,    servicio: :general },
    # v3.3.138: la plantilla preventiva se le manda igual a pilotos y pasajeros y
    # no dice de qué lado es la conducta, así que se respeta la clasificación por
    # enrollment que trae la query.
    "Actividad identificada como de alto riesgo según las políticas de la plataforma" =>
                                                         { lado: :ambiguo,    servicio: :general },
  }.freeze

  # v3.3.127: aplica la clasificación del motivo sobre una fila de Q_BLOQUEOS,
  # mutando `quien_suspende` y `tipo_cuenta`. Vive acá y no en los controllers
  # porque la Vista de Bloqueos y el Excel tienen que clasificar IDÉNTICO: antes
  # era el mismo `case` copiado en los dos, y un motivo reclasificado en uno solo
  # dejaba el reporte contradiciendo a la pantalla.
  def self.aplicar_clasificacion!(row)
    cfg = inferir_lado_y_servicio(row["motivo_mapeado"])
    case cfg[:lado]
    when :prestador
      row["quien_suspende"] = "USUARIO PRESTADOR"
      row["tipo_cuenta"]    = tipo_cuenta_piloto(cfg[:servicio], row["service_types"])
    when :consumidor
      row["quien_suspende"] = "USUARIO CONSUMIDOR"
      row["tipo_cuenta"]    = "Pasajero"
    when :consumidor_salvo_prestador
      # `quien_suspende_tabla` es el único campo que dice de qué lado se ejecutó
      # el bloqueo (passenger_suspensions vs driver_suspensions). No sirve
      # `quien_suspende`, que deriva del enrollment del usuario: un piloto
      # inscrito bloqueado como pasajero seguiría cayendo en Piloto.
      unless row["quien_suspende_tabla"].to_s == "USUARIO PRESTADOR"
        row["quien_suspende"] = "USUARIO CONSUMIDOR"
        row["tipo_cuenta"]    = "Pasajero"
      end
    when :ambiguo
      # Se mantiene la clasificación enrollment-based que trae la query.
    end
    row
  end

  # Piloto Pibox / Rent / Pibox+Rent según el servicio del motivo o, cuando el
  # motivo aplica a ambos, según los service_types de la suspensión.
  # v2.7: el campo raw trae 'picap' para Rent (no 'rent'); se buscan los dos.
  #
  # v3.3.127: cuando service_types viene vacío el default es Piloto Rent, no
  # Pibox. Ese campo sólo lo trae driver_suspensions: una suspensión ejecutada
  # del lado pasajero llega sin servicio, y antes caía en Pibox por descarte.
  # Criterio de Monitoreo: si no consta que sea Pibox, va a Rent.
  def self.tipo_cuenta_piloto(servicio, service_types_raw)
    case servicio
    when :pibox then "Piloto Pibox"
    when :rent  then "Piloto Rent"
    else
      st        = service_types_raw.to_s.downcase
      has_rent  = st.include?("rent") || st.include?("picap")
      has_pibox = st.include?("pibox")
      if has_pibox && has_rent then "Piloto Pibox+Rent"
      elsif has_pibox          then "Piloto Pibox"
      else                          "Piloto Rent"
      end
    end
  end

  # Devuelve {lado:, servicio:} para un motivo oficial. Si el motivo no está
  # mapeado (texto crudo nunca antes visto), retorna ambiguo/general.
  def self.inferir_lado_y_servicio(motivo_oficial)
    MOTIVO_CLASIFICACION[motivo_oficial.to_s] || { lado: :ambiguo, servicio: :general }
  end

  PAISES_MAP = {
    "CO" => "Colombia", "MX" => "México", "NI" => "Nicaragua",
    "GT" => "Guatemala", "PE" => "Perú", "EC" => "Ecuador",
  }.freeze

  # v2.1 (May 2026): normalización de ciudades. La data en Mongo tiene Bogotá
  # escrita de 5+ formas distintas (Bogotá, Bogotá D.C, Bogotá D.C., "Bogotá,
  # D.C.", Bogota, etc.) lo cual fragmenta los conteos en el top de ciudades.
  # Devuelve "Bogotá" para cualquier variante; en otro caso devuelve la
  # ciudad tal cual venía (manteniendo capitalización original).
  def self.normalizar_ciudad(ciudad)
    return "" if ciudad.nil?
    s = ciudad.to_s.strip
    return "" if s.empty?
    # Match permisivo: bogota / bogotá [(,)? d.? c.?]
    return "Bogotá" if s.match?(/\Abogot[áa](?:[\s,]+d\.?\s*c\.?)?\z/i)
    s
  end

  # Quita tildes (descomposición NFD + elimina caracteres combinantes) y colapsa
  # los espacios en blanco.
  #
  # v3.3.127: el colapso de whitespace es lo que arregla el motivo fantasma
  # "Hola, hemos sido informados que aparentemente co…" (378 suspensiones del
  # 2026-06-19). Ese texto trae saltos de línea DENTRO de la frase de la falta:
  #
  #     falta grave: "No \n  entregar el paquete al destinatario"
  #
  # Como el match es por substring contiguo, la keyword
  # "no entregar el paquete al destinatario" nunca aparecía y el motivo caía al
  # fallback de 80 caracteres, que es puro encabezado de la plantilla y no dice
  # nada. Normalizando el whitespace de ambos lados, matchea igual que las
  # versiones del mismo mensaje que vienen en una sola línea.
  def self.normalizar(texto)
    return "" if texto.nil?
    texto.to_s.downcase.unicode_normalize(:nfd).gsub(/[̀-ͯ]/, "").gsub(/\s+/, " ").strip
  end

  # Mapea texto libre al motivo oficial más cercano.
  # Si no hay match, devuelve el texto recortado a 80 chars.
  # Si está vacío, devuelve nil.
  def self.mapear(texto)
    return nil if texto.nil? || texto.to_s.strip.empty?
    t_norm = normalizar(texto)
    KEYWORDS_MOTIVOS.each do |keywords, motivo|
      keywords.each do |kw|
        return motivo if t_norm.include?(normalizar(kw))
      end
    end
    # Sin match → primeros 80 chars del texto original. v3.3.127: también se le
    # colapsa el whitespace, si no un mensaje multilínea sin match mete saltos
    # de línea crudos en la etiqueta del top de motivos.
    limpio = texto.to_s.gsub(/\s+/, " ").strip
    limpio.length > 80 ? "#{limpio[0, 80]}…" : limpio
  end

  # Resuelve el motivo según el tipo de usuario (prioridad distinta).
  # v2.0: con fallback al otro lado si el comentario propio está vacío.
  def self.mapear_segun_tipo(tipo_usuario, comentario_driver:, comentario_user:, comentario_expulsion_user:)
    candidatos = if tipo_usuario.to_s == "PILOTO"
      [comentario_driver, comentario_user, comentario_expulsion_user]
    else
      [comentario_user, comentario_expulsion_user, comentario_driver]
    end
    raw = candidatos.map(&:to_s).map(&:strip).find { |x| !x.empty? }
    mapear(raw)
  end

  # v2.3: Modo ESTRICTO — solo usa comentarios del MISMO lado.
  # CONSUMIDOR (ps suspension) → solo comentario_user / comentario_expulsion_user.
  # PRESTADOR (ds suspension) → solo comentario_driver.
  # Si el comentario propio está vacío, devuelve nil (no fallback cruzado).
  # Esto fixea el caso en que un pasajero ve "no entregar paquete" como motivo
  # porque el user también es piloto y `driver_suspension_comment` se filtraba
  # como fallback.
  def self.mapear_estricto(quien_suspende, comentario_driver:, comentario_user:, comentario_expulsion_user:)
    candidatos = if quien_suspende.to_s == "USUARIO PRESTADOR"
      [comentario_driver]
    else
      [comentario_user, comentario_expulsion_user]
    end
    raw = candidatos.map(&:to_s).map(&:strip).find { |x| !x.empty? }
    mapear(raw)
  end
end
