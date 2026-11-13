# app/services/tabla_bloqueos.rb
# v3.3.137 — Tabla oficial de FALTAS Y SANCIONES de Picap (la que armó Monitoreo).
#
# Es el catálogo de referencia: qué faltas existen hoy, cuánto dura el bloqueo en
# cada reincidencia, con qué mensaje se ejecuta, qué área lo atribuye y qué tan
# grave es. Vive en Ruby (y no en el ERB) por dos razones:
#
#   1. El endpoint le pega el CONTEO REAL del período a cada fila. Para eso hay
#      que unir contra `motivo_mapeado`, que lo produce MotivoMapper — la unión
#      se hace del lado del servidor, con las MISMAS cadenas que ya usan la
#      Estadística General y el Excel. Si la tabla viviera en el front habría dos
#      listas de motivos escritas a mano y una terminaría contradiciendo a la otra.
#   2. `verificar!` valida el catálogo contra MotivoMapper (ver abajo), y eso solo
#      se puede hacer si los dos están en el mismo lado.
#
# ── Sobre `motivos` ────────────────────────────────────────────────────────────
# Cada fila lista los motivos oficiales de MotivoMapper que le corresponden. NO
# es el texto de la falta: es la etiqueta corta a la que MotivoMapper reduce el
# `message` de la suspensión. Reglas:
#   - un motivo pertenece a UNA sola fila (si no, se contaría dos veces y los
#     porcentajes pasarían de 100);
#   - una fila puede quedarse sin motivos (`[]`) — es una falta que existe en el
#     reglamento pero que todavía no tiene una etiqueta propia en el mapeo. Se
#     muestra con conteo 0 y una marca de "sin motivo mapeado", que es info útil
#     para Monitoreo: significa que esos bloqueos, si se ejecutan, están cayendo
#     en el balde de "otros".
module TablaBloqueos
  # Sanción indefinida / permanente — se repiten lo suficiente para nombrarlas.
  EXPULSION   = "EXPULSIÓN".freeze
  INDEFINIDO  = "Indefinido".freeze
  BLQ_INVIT   = "BLOQUEADO PARA INVITACIONES PIBOX".freeze

  # ── Grupos de la tabla ───────────────────────────────────────────────────────
  # `sanciones_titulo` describe qué significan las 3 columnas de tiempo en ese
  # grupo (no son iguales en todos: Pibox no tiene reincidencia, tiene bloqueo
  # de invitaciones).
  GRUPOS = [
    {
      id:    "generales",
      nombre: "FALTAS GENERALES PARA PICAP RENT Y PIBOX",
      sanciones_titulo: "Suspensión 1ra y 2da vez · Expulsión a la 3ra",
      filas: [
        # ── FALTAS LEVES ──
        { n: 1, gravedad: "LEVE",
          mensaje: "Cobrar dos o más veces el mismo servicio a través de diferentes medios de pago. (efectivo, Pica$h y tarjeta de crédito)",
          s1: "3 días", s2: "5 días", s3: EXPULSION, area: "RECLAMACIONES",
          motivos: ["Cobrar dos o más veces el mismo servicio"] },
        { n: 2, gravedad: "LEVE",
          mensaje: "Realizar cobros adicionales a los acordados con el Usuario Consumidor a través de las Aplicaciones Móviles",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "RECLAMACIONES",
          motivos: ["Realizar cobros adicionales no acordados", "Cobro excesivo en tarifa"] },
        { n: 3, gravedad: "LEVE",
          mensaje: "Cobrar el valor del servicio en Tarjeta de Crédito o Pica$h y no realizarlo",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "RECLAMACIONES",
          motivos: ["Cobrar en TC/Pica$h y no realizar el servicio"] },
        { n: 4, gravedad: "LEVE",
          mensaje: "No prestar el servicio por no aceptar el método de pago (Tarjeta de Crédito y Pica$h)",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "MONITOREO/RECLAMACIONES",
          motivos: ["No prestar servicio por método de pago"] },
        { n: 5, gravedad: "LEVE",
          mensaje: "Realizar un servicio con un vehiculo diferente registrado en la APP",
          s1: INDEFINIDO, s2: nil, s3: nil, area: "MONITOREO",
          motivos: ["Servicio con vehículo diferente al registrado"] },
        { n: 6, gravedad: "LEVE",
          mensaje: "Preguntar el lugar de destino y negarse a prestar el servicio",
          s1: "2 días", s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Preguntar destino y negarse a prestar servicio",
                    "Solicitar al usuario cancelar para no prestar",
                    "No cumplir con la totalidad del servicio"] },
        { n: 7, gravedad: "LEVE",
          mensaje: "No manejar un vocabulario adecuado con el agente de servicio al cliente",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "SAC",
          motivos: ["Vocabulario inadecuado con agente SAC"] },
        { n: 8, gravedad: "LEVE",
          mensaje: "No devolver al Usuario Consumidor el dinero que sobre de lo que haya pagado por el valor final del servicio, cuando el medio de pago sea en efectivo",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "RECLAMACIONES",
          motivos: ["No devolver dinero sobrante al usuario"] },
        { n: 9, gravedad: "LEVE",
          mensaje: "No pagar el valor del servicio al Usuario Prestador",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "RECLAMACIONES",
          motivos: ["No pagar valor del servicio al prestador"] },
        { n: 10, gravedad: "LEVE",
          mensaje: "Insultar al Usuario Prestador/Consumidor",
          s1: "3 días", s2: "10 días", s3: EXPULSION, area: "MONITOREO",
          motivos: ["Insultar al usuario prestador", "Insultar o amenazar por chat"] },
        # ── FALTAS GRAVES ── (todas expulsión directa, sin reincidencia)
        { n: 11, gravedad: "GRAVE",
          mensaje: "Registrar cualquier documento que no corresponda con el usuario",
          s1: EXPULSION, s2: nil, s3: nil, area: "SAC / MONITOREO",
          motivos: ["Registrar documento que no corresponde"] },
        { n: 12, gravedad: "GRAVE",
          mensaje: "Crear una cuenta nueva cuando se haya cancelado anteriormente la cuenta de ese Usuario",
          s1: EXPULSION, s2: nil, s3: nil, area: "SAC / MONITOREO",
          motivos: ["Crear cuenta nueva con cuenta cancelada"] },
        { n: 13, gravedad: "GRAVE",
          mensaje: "Realizar cualquier Fraude dentro de la APP",
          s1: EXPULSION, s2: nil, s3: nil, area: "MONITOREO",
          motivos: ["Fraude dentro de la APP",
                    "Modificar ubicación de destino (Fake GPS)",
                    "Cancelar servicios para evadir comisión",
                    "Solicitar cancelación para generar bonificación"] },
        { n: 14, gravedad: "GRAVE",
          mensaje: "Realizar cualquier estafa dentro de la APP",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Estafa dentro de la APP"] },
        { n: 15, gravedad: "GRAVE",
          mensaje: "Tener antecedentes penales",
          s1: EXPULSION, s2: nil, s3: nil, area: "MONITOREO",
          motivos: ["Tener antecedentes penales"] },
        { n: 16, gravedad: "GRAVE",
          mensaje: "Engañar a la APP presentando un comparendo D12 para obtener alguna retribución",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Presentar comparendo D12 fraudulento"] },
        { n: 17, gravedad: "GRAVE",
          mensaje: "Alterar cualquier documento o datos registrados en la APP",
          s1: EXPULSION, s2: nil, s3: nil, area: "SAC / MONITOREO",
          motivos: ["Alterar documentos o datos en la APP"] },
        { n: 18, gravedad: "GRAVE",
          mensaje: "Prestar o alquilar su cuenta personal o utilizar la cuenta de otro Usuario",
          s1: EXPULSION, s2: nil, s3: nil, area: "MONITOREO",
          motivos: ["Prestar o alquilar cuenta personal"] },
        { n: 19, gravedad: "GRAVE",
          mensaje: "Hurtar las pertenencias y/o objetos de propiedad de los Usuarios",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Hurtar pertenencias del usuario", "Apropiarse del paquete"] },
        { n: 20, gravedad: "GRAVE",
          mensaje: "Amenazar o atentar contra de la vida de los Usuarios",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Amenazar contra la vida del usuario"] },
        { n: 21, gravedad: "GRAVE",
          mensaje: "Tener en su poder, al momento de la prestación del servicio, cualquier arma de fuego, arma blanca o cualquier elemento que pueda atentar contra la vida de los Usuarios.",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Portar armas al prestar el servicio"] },
        { n: 22, gravedad: "GRAVE",
          mensaje: "Comercializar o vender saldos disponibles en Pica$h entre los Usuarios de las Aplicaciones Móviles",
          s1: EXPULSION, s2: nil, s3: nil, area: "MONITOREO",
          motivos: ["Comercializar saldos Pica$h"] },
        # v3.3.138: no sale del reglamento original — es la medida preventiva que
        # ejecuta Monitoreo cuando detecta la conducta pero todavía no imputa la
        # falta concreta (el usuario tiene plazo para dar su versión por el Chat
        # Central). Se lista acá, y no entre los estados de gestión, porque es un
        # bloqueo ya aplicado: Monitoreo necesita ver cuánto pesa. La sanción es
        # indefinida porque dura hasta que se resuelva el caso; si termina en
        # expulsión, esa se ejecuta con el mensaje de la falta que corresponda.
        { n: 23, gravedad: "GRAVE",
          mensaje: "Actividad identificada como de alto riesgo según las políticas de la plataforma",
          s1: INDEFINIDO, s2: nil, s3: nil, area: "MONITOREO",
          motivos: ["Actividad identificada como de alto riesgo según las políticas de la plataforma"] },
      ],
    },
    {
      id:    "pibox",
      nombre: "FALTAS PARTICULARES PARA PILOTOS DE PIBOX",
      sanciones_titulo: "Suspensión de invitaciones · Suspensión definitiva",
      filas: [
        { n: 1, gravedad: "LEVE",
          mensaje: "Entregar el paquete en mal estado al destinatario",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Entregar paquete en mal estado"] },
        { n: 2, gravedad: "LEVE",
          mensaje: "Entregar el paquete incompleto al destinatario",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Entregar paquete incompleto"] },
        { n: 3, gravedad: "LEVE",
          mensaje: "Entregar el paquete en una dirección equivocada",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Entregar paquete en dirección equivocada"] },
        { n: 4, gravedad: "LEVE",
          mensaje: "No entregar el dinero recaudado a Pibox",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["No entregar dinero recaudado a Pibox", "No entregar recaudo del paquete"] },
        { n: 5, gravedad: "LEVE",
          mensaje: "No entregar el paquete al destinatario",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["No entregar paquete al destinatario",
                    "No entregar paquete",
                    "No entregar paquete el mismo día"] },
        { n: 6, gravedad: "LEVE",
          mensaje: "Solicitar el servicio para enviar alguna sustancia ilícita o peligrosa.",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Solicitar envío de sustancias ilícitas"] },
      ],
    },
    {
      id:    "rent",
      nombre: "FALTAS PARTICULARES PARA PILOTOS DE PICAP RENT",
      sanciones_titulo: "Suspensión 1ra y 2da vez · Expulsión a la 3ra",
      filas: [
        { n: 1, gravedad: "LEVE",
          mensaje: "Negarse a prestar el SOAT al Usuario Consumidor en caso de accidente",
          s1: INDEFINIDO, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Negarse a presentar SOAT en accidente"] },
        { n: 2, gravedad: "LEVE",
          mensaje: "Realizar malas practicas en la prestación del servicio que afectan al cliente",
          s1: "3 días", s2: "5 días", s3: nil, area: "MONITOREO",
          motivos: ["Malas prácticas en prestación del servicio",
                    "No finalizar servicio en destino",
                    "No tomar evidencias del servicio",
                    "Incumplir acción de mejora propuesta",
                    "Cancelar servicios de forma reiterada",
                    "No devolver vehículo al arrendatario"] },
        { n: 3, gravedad: "LEVE",
          mensaje: "No cumplir con las normas básicas de seguridad (No cumplir con la reglamentación nacional del uso del casco y chaleco reflectivo)",
          s1: "3 días", s2: "5 días", s3: nil, area: "SAC",
          motivos: ["No cumplir normas de seguridad (casco/chaleco)"] },
        { n: 4, gravedad: "LEVE",
          mensaje: "Conducir sin respetar las normas de Tránsito, y realizar maniobras peligrosas que pongan en peligro la vida de los Usuarios durante la prestación del servicio.",
          s1: "2 días", s2: "4 días", s3: EXPULSION, area: "SAC",
          motivos: ["Conducción peligrosa o sin respetar tránsito"] },
        { n: 5, gravedad: "LEVE",
          mensaje: "Hostigar o molestar a los usuarios con un comportamiento vulgar u obsceno",
          s1: EXPULSION, s2: nil, s3: nil, area: "RECLAMACIONES",
          motivos: ["Hostigar/molestar con comportamiento vulgar"] },
      ],
    },
    {
      id:    "corporativo",
      nombre: "TABLA DE FALTAS Y SANCIONES PIBOX CORPORATIVO",
      sanciones_titulo: "Sanción por necesidad de booking del servicio",
      filas: [
        { n: 1, gravedad: "LEVE",
          mensaje: "Incumplir con el horario establecido por el cliente",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "OPERACIONES/MONITOREO",
          motivos: ["Incumplir horario establecido"] },
        { n: 2, gravedad: "LEVE",
          mensaje: "No asistir al servicio programado",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "OPERACIONES/MONITOREO",
          motivos: ["No asistir al servicio programado"] },
        { n: 3, gravedad: "LEVE",
          mensaje: "Insultar al cliente",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "OPERACIONES/MONITOREO",
          motivos: ["Insultar al cliente"] },
        { n: 4, gravedad: "LEVE",
          mensaje: "Realizar malas prácticas en la prestación de servicios corporativos",
          s1: BLQ_INVIT, s2: nil, s3: nil, area: "OPERACIONES/MONITOREO",
          motivos: ["Malas prácticas en servicios corporativos"] },
      ],
    },
  ].freeze

  # Motivos de MotivoMapper que a propósito NO se cuentan en ninguna fila: no son
  # una falta del reglamento sino un estado de gestión. Se listan acá para que
  # `verificar!` no los reporte como olvidados y para poder excluirlos del balde
  # de "otros" con una explicación en pantalla.
  MOTIVOS_NO_TIPIFICADOS = {
    "En Validación por Monitoreo" =>
      "La cuenta quedó en revisión: todavía no hay una falta imputada.",
  }.freeze

  # Todos los motivos oficiales que la tabla reclama, aplanados.
  def self.motivos_cubiertos
    @motivos_cubiertos ||= GRUPOS.flat_map { |g| g[:filas].flat_map { |f| f[:motivos] } }.freeze
  end

  # Índice motivo oficial → [grupo_id, n] para unir los conteos en O(1).
  def self.indice_motivos
    @indice_motivos ||= GRUPOS.each_with_object({}) { |g, h|
      g[:filas].each { |f| f[:motivos].each { |m| h[m] = [g[:id], f[:n]] } }
    }.freeze
  end

  # Chequeo de integridad del catálogo. Se corre en el arranque de la acción
  # (barato: son ~200 strings) y en `script/verificar_tabla_bloqueos.rb`.
  #
  # Devuelve un hash de problemas; vacío = todo bien. Verifica que:
  #   - ningún motivo esté repetido en dos filas (doble conteo → pct > 100);
  #   - todo motivo citado exista de verdad en MotivoMapper (un typo dejaría la
  #     fila en 0 para siempre y nadie se daría cuenta);
  #   - ningún motivo de MotivoMapper quede sin fila y sin excusa (esos caen al
  #     balde de "otros" y la tabla dejaría de explicar el total).
  def self.verificar!
    problemas = {}

    repetidos = motivos_cubiertos.group_by(&:itself).select { |_, v| v.size > 1 }.keys
    problemas[:motivos_repetidos] = repetidos if repetidos.any?

    oficiales   = MotivoMapper::KEYWORDS_MOTIVOS.map(&:last).uniq
    inexistentes = motivos_cubiertos.uniq - oficiales
    problemas[:motivos_inexistentes] = inexistentes if inexistentes.any?

    huerfanos = oficiales - motivos_cubiertos - MOTIVOS_NO_TIPIFICADOS.keys
    problemas[:motivos_sin_fila] = huerfanos if huerfanos.any?

    problemas
  end

  # Arma la tabla lista para el front, con el conteo y el porcentaje de cada fila.
  #
  # `conteos` es {motivo_oficial => cantidad} tal como sale de agrupar
  # `motivo_mapeado` sobre las filas del período. `total` es el total de
  # suspensiones del período — la base del porcentaje, para que la suma de la
  # columna (tabla + no tipificados + otros) dé 100%.
  def self.con_conteos(conteos, total)
    total = total.to_i
    pct   = ->(c) { total > 0 ? (c.to_f / total * 100).round(1) : 0.0 }

    grupos = GRUPOS.map { |g|
      filas = g[:filas].map { |f|
        cantidad = f[:motivos].sum { |m| conteos[m].to_i }
        f.merge(
          cantidad:      cantidad,
          pct:           pct.call(cantidad),
          # El desglose se muestra en el tooltip: una fila puede agrupar varios
          # motivos y sin esto no hay forma de saber cuál de ellos pesa.
          motivos_detalle: f[:motivos].map { |m| { motivo: m, cantidad: conteos[m].to_i } },
          sin_mapeo:     f[:motivos].empty?,
        )
      }
      g.merge(
        filas:          filas,
        cantidad_grupo: filas.sum { |f| f[:cantidad] },
        pct_grupo:      pct.call(filas.sum { |f| f[:cantidad] }),
      )
    }

    en_tabla = grupos.sum { |g| g[:cantidad_grupo] }

    # Lo que quedó afuera, con nombre y apellido. Sin esto la columna de
    # porcentajes no cierra en 100 y el primero que sume la columna a mano abre
    # un ticket.
    no_tipificados = MOTIVOS_NO_TIPIFICADOS.map { |m, nota|
      { motivo: m, nota: nota, cantidad: conteos[m].to_i, pct: pct.call(conteos[m].to_i) }
    }.reject { |x| x[:cantidad].zero? }

    otros = conteos.reject { |m, _| indice_motivos.key?(m) || MOTIVOS_NO_TIPIFICADOS.key?(m) }
                   .sort_by { |_, c| -c }
                   .map { |m, c| { motivo: m, cantidad: c, pct: pct.call(c) } }

    # Las dos formas de quedar afuera de la tabla son distintas y se cuentan por
    # separado a propósito:
    #   - `otros`      → el mensaje SÍ se mapeó, pero a un motivo que la tabla no
    #                    contempla (o a texto crudo que MotivoMapper no reconoció).
    #                    Es la lista de trabajo para ampliar el catálogo.
    #   - `sin_motivo` → la suspensión llegó sin `message` ni comentarios. No hay
    #                    nada que mapear; es un problema de captura, no de mapeo.
    # Sumarlas en un solo balde escondería cuál de los dos problemas hay que ir a
    # arreglar.
    sin_motivo     = total - conteos.values.sum
    otros_mapeados = otros.sum { |x| x[:cantidad] }
    n_no_tipif     = no_tipificados.sum { |x| x[:cantidad] }

    {
      grupos:         grupos,
      no_tipificados: no_tipificados,
      otros:          otros.first(25),
      resumen: {
        total:            total,
        en_tabla:         en_tabla,
        pct_en_tabla:     pct.call(en_tabla),
        no_tipificados:   n_no_tipif,
        otros:            otros_mapeados,
        pct_otros:        pct.call(otros_mapeados),
        otros_distintos:  otros.size,
        otros_truncados:  [otros.size - 25, 0].max,
        sin_motivo:       sin_motivo,
        pct_sin_motivo:   pct.call(sin_motivo),
      },
    }
  end
end
