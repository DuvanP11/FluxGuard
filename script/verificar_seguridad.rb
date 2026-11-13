# script/verificar_seguridad.rb
#
# Verificación local de los arreglos de seguridad (revisión post-incidente
# 2026-10-01, v3.3.171). NO toca producción: ClickhouseClient.query y
# UsuarioPortal.por_usuario se reemplazan por dobles en memoria, y además
# conviene correrlo con hosts inalcanzables para que cualquier fuga falle:
#
#   CLICKHOUSE_HOST=127.0.0.1 CLICKHOUSE_PORT=1 MONGODB_URI_TEST=mongodb://127.0.0.1:1/x \
#     RAILS_ENV=test bin/rails runner script/verificar_seguridad.rb
#
# Sale con código 1 si algún chequeo falla.

require "rack/mock"

$fallos = 0
$total  = 0
def check(desc)
  $total += 1
  ok = yield
  puts "#{ok ? '  ok ' : 'FALLA'}  #{desc}"
  $fallos += 1 unless ok
rescue => e
  $total += 0
  $fallos += 1
  puts "FALLA  #{desc} — #{e.class}: #{e.message}"
end

def lanza?(klass)
  yield
  false
rescue klass
  true
end

puts "\n== QueriesService.format / format_lit (sustitución en una pasada) =="
Q = QueriesService
check("format reemplaza claves conocidas") { Q.format("a=%{a} b=%{b}", a: 1, b: "x") == "a=1 b=x" }
check("format deja intactas las claves desconocidas") { Q.format("%{a} %{zz}", a: 1) == "1 %{zz}" }
check("format NO re-expande %{x} dentro de un valor") do
  Q.format("u='%{usuario}' AND r='%{rol}'", usuario: "%{rol}", rol: "admin") == "u='%{rol}' AND r='admin'"
end
check("format_lit NO re-expande %{x} dentro de un valor (rompía las comillas)") do
  sql = Q.format_lit("WHERE u = '%{usuario}' AND p = '%{pass}'", usuario: "%{pass}", pass: "' OR 1=1 --")
  sql == "WHERE u = '%{pass}' AND p = '\\' OR 1=1 --'"
end
check("format_lit escapa comilla y barra invertida") do
  Q.format_lit("x='%{v}'", v: "a\\'b") == "x='a\\\\\\'b'"
end
check("format_lit: el orden de las claves no cambia el resultado") do
  Q.format_lit("'%{a}' '%{b}'", a: "%{b}", b: "z") == Q.format_lit("'%{a}' '%{b}'", b: "z", a: "%{b}")
end
check("format con valores que traen backreferences (\\\\0, \\\\&) los inserta literal") do
  Q.format("%{a}", a: "\\0\\&\\'") == "\\0\\&\\'"
end
check("format_lit con nil produce literal vacío") { Q.format_lit("'%{a}'", a: nil) == "''" }

puts "\n== Validadores =="
check("fecha! acepta 2026-10-01") { Q.fecha!("2026-10-01") == "2026-10-01" }
check("fecha! rechaza inyección") { lanza?(Q::ParametroInvalido) { Q.fecha!("2026-10-01' OR '1'='1") } }
check("fecha! rechaza 2026-02-31") { lanza?(Q::ParametroInvalido) { Q.fecha!("2026-02-31") } }
check("opcion! rechaza país fuera de lista") { lanza?(Q::ParametroInvalido) { Q.opcion!("C'", Q::PAIS_A_ISO.keys) } }
check("entero! rechaza no numérico") { lanza?(Q::ParametroInvalido) { Q.entero!("1;DROP") } }

puts "\n== AuthService: secreto y tokens =="
check("el secreto NO sale de ClickHouse (origen = env o secret_key_base)") do
  %w[env:TOKEN_SECRET secret_key_base].include?(AuthService.secreto_origen)
end
check("token sin versión no valida") do
  payload = Base64.urlsafe_encode64({ u: "x", r: "admin", ts: Time.now.to_f, lts: Time.now.to_f }.to_json, padding: false)
  sig = OpenSSL::HMAC.hexdigest("SHA256", AuthService.token_secret, payload)
  AuthService.verificar_token("#{payload}.#{sig}").nil?
end
check("token con firma de otra llave no valida") do
  payload = Base64.urlsafe_encode64({ u: "x", r: "admin", ts: Time.now.to_f, lts: Time.now.to_f, v: 0 }.to_json, padding: false)
  AuthService.verificar_token("#{payload}.#{OpenSSL::HMAC.hexdigest('SHA256', 'otra-llave', payload)}").nil?
end
check("token válido trae la versión") do
  AuthService.verificar_token(AuthService.crear_token("ana.p", "admin", version: 3))[:version] == 3
end

puts "\n== authenticate_user! (Mongo + ClickHouse simulados) =="

# ── Dobles ────────────────────────────────────────────────────────────────
CuentaFalsa = Struct.new(:usuario, :token_version, :aprobado, :rechazado, :bloqueado, :debe_cambiar, :rol, :activo,
                         keyword_init: true) do
  def sesion_permitida?     = aprobado && !rechazado && !bloqueado
  def debe_cambiar_password? = debe_cambiar
  def nombre = usuario
  def email  = ""
end

$cuentas = {}
$ch_rol  = {}     # usuario => { "rol" =>, "activo" => } | :error | nil (0 filas)
$ch_consultas = []

UsuarioPortal.singleton_class.prepend(Module.new do
  def por_usuario(handle) = $cuentas[handle.to_s.strip.downcase]
end)

ClickhouseClient.singleton_class.prepend(Module.new do
  def query(sql, **_opts)
    $ch_consultas << sql
    if sql.include?("FROM picapmongoprod.dashboard_users FINAL")
      u = sql[/usuario = '([^']*)'/, 1]
      r = $ch_rol[u]
      raise "ClickHouse simulado caído" if r == :error
      return r ? [r.merge("usuario" => u, "nombre" => u, "email" => "")] : []
    end
    [] # auditoría, fotos, etc.
  end
end)

def reset_caches!
  AuthService.instance_variable_get(:@rol_cache).clear
  AuthService.instance_variable_get(:@cuenta_cache).clear
end

def pedir(metodo, path, token: nil, body: nil)
  env = Rack::MockRequest.env_for(path, method: metodo, "HTTP_X_TOKEN" => token.to_s,
                                  "CONTENT_TYPE" => "application/json", input: body ? body.to_json : "",
                                  "REMOTE_ADDR" => "10.#{rand(255)}.#{rand(255)}.#{rand(255)}")
  status, headers, cuerpo = Rails.application.call(env)
  texto = +""
  cuerpo.each { |c| texto << c }
  [status, (JSON.parse(texto) rescue {}), headers]
end

def cuenta!(u, **attrs)
  $cuentas[u] = CuentaFalsa.new(usuario: u, token_version: 0, aprobado: true, rechazado: false, bloqueado: false,
                                debe_cambiar: false, rol: "monitoreo", activo: true, **attrs)
  $ch_rol[u] = { "rol" => "monitoreo", "activo" => 1 }
end

reset_caches!
cuenta!("ana.p")
tok = AuthService.crear_token("ana.p", "admin", version: 0)

check("token + cuenta + fila CH → 200 en /api/me") { pedir("GET", "/api/me", token: tok)[0] == 200 }
check("el rol del token (admin) NO se usa: /api/me devuelve el de CH") { pedir("GET", "/api/me", token: tok)[1]["rol"] == "monitoreo" }
check("rol del token no abre un endpoint de admin") do
  reset_caches!
  pedir("GET", "/api/admin/usuarios", token: tok)[0] == 403
end

reset_caches!
check("sin token → 401") { pedir("GET", "/api/me")[0] == 401 }

reset_caches!
fantasma = AuthService.crear_token("no.existe", "admin", version: 0)
check("token firmado para usuario inexistente en Mongo → 401") { pedir("GET", "/api/me", token: fantasma)[0] == 401 }

reset_caches!
$cuentas["ana.p"].token_version = 1
check("token_version distinto (cambio de contraseña) → 401") { pedir("GET", "/api/me", token: tok)[0] == 401 }
$cuentas["ana.p"].token_version = 0

reset_caches!
$cuentas["ana.p"].bloqueado = true
check("cuenta bloqueada → 401") { pedir("GET", "/api/me", token: tok)[0] == 401 }
$cuentas["ana.p"].bloqueado = false

reset_caches!
$cuentas["ana.p"].rechazado = true
check("cuenta rechazada → 401") { pedir("GET", "/api/me", token: tok)[0] == 401 }
$cuentas["ana.p"].rechazado = false

reset_caches!
$ch_rol["ana.p"] = nil
check("0 filas en ClickHouse → 401 (ya no es fail-open)") { pedir("GET", "/api/me", token: tok)[0] == 401 }

reset_caches!
$ch_rol["ana.p"] = { "rol" => "monitoreo", "activo" => 0 }
check("activo=0 en ClickHouse → 401 desactivado") do
  s, b, = pedir("GET", "/api/me", token: tok)
  s == 401 && b["motivo"] == "desactivado"
end

reset_caches!
$ch_rol["ana.p"] = :error
check("ClickHouse caído y sin rol confirmado → 503 (no se usa el rol del token)") { pedir("GET", "/api/me", token: tok)[0] == 503 }

reset_caches!
$ch_rol["ana.p"] = { "rol" => "monitoreo", "activo" => 1 }
pedir("GET", "/api/me", token: tok) # confirma el rol y lo cachea
AuthService.instance_variable_get(:@rol_cache)["ana.p"][:expira] = 0 # vence el caché
$ch_rol["ana.p"] = :error
check("ClickHouse caído con rol confirmado hace < 10 min → usa el rol cacheado") do
  s, b, = pedir("GET", "/api/me", token: tok)
  # /api/me vuelve a consultar CH para la ficha y falla → 500 genérico, pero
  # authenticate_user! dejó pasar (no 401/503).
  ![401, 503].include?(s)
end

reset_caches!
$ch_rol["ana.p"] = { "rol" => "monitoreo", "activo" => 1 }
$cuentas["ana.p"].debe_cambiar = true
check("debe_cambiar_password: /api/me permitido y avisa") do
  s, b, = pedir("GET", "/api/me", token: tok)
  s == 200 && b["debe_cambiar_password"] == true
end
check("debe_cambiar_password: cualquier otro endpoint → 403") do
  s, b, = pedir("GET", "/api/audit/logs", token: tok)
  s == 403 && b["motivo"] == "debe_cambiar_password"
end
$cuentas["ana.p"].debe_cambiar = false

puts "\n== UsuarioPortal: versión de sesión y temporales (sin guardar en Mongo) =="
def portal_en_memoria(**attrs)
  u = UsuarioPortal.new({ usuario: "beto.q", nombre: "Beto", aprobado: true }.merge(attrs))
  u.instance_variable_set(:@new_record, false) # simula documento ya persistido
  u.send(:move_changes)                         # ...y recién leído (sin cambios pendientes)
  def u.save(*) = run_callbacks(:save) { true }
  def u.save!(*) = save
  u
end
check("cambiar la contraseña sube token_version") do
  u = portal_en_memoria(password: "una-clave-larga-1")
  u.save
  antes = u.token_version
  u.asignar_password_definitiva("otra-clave-larga-2")
  u.save
  u.token_version == antes + 1
end
check("bloquear por intentos sube token_version") do
  u = portal_en_memoria
  antes = u.token_version
  u.lock_access!
  u.token_version == antes + 1 && u.access_locked?
end
check("temporal recién asignada no está vencida; a las 73 h sí") do
  u = portal_en_memoria
  u.asignar_password_temporal("ABCD-EFGH-JKLM")
  !u.password_temporal_vencida? && u.password_temporal_vencida?(Time.now + 73 * 3600)
end

puts "\n== Login: respuestas genéricas =="
reset_caches!
bloq = portal_en_memoria(usuario: "caro.b", password: "una-clave-larga-1")
bloq.locked_at = Time.now
$cuentas["caro.b"] = bloq
$ch_rol["caro.b"] = { "rol" => "monitoreo", "activo" => 1 }
check("cuenta bloqueada → mismo 401 genérico que clave incorrecta (sin 423)") do
  s1, b1, = pedir("POST", "/api/login", body: { usuario: "caro.b", password: "una-clave-larga-1" })
  s2, b2, = pedir("POST", "/api/login", body: { usuario: "nadie.x", password: "lo-que-sea-123" })
  s1 == 401 && s1 == s2 && b1["error"] == b2["error"] && b1["motivo"] == b2["motivo"]
end
venc = portal_en_memoria(usuario: "dani.v", password: "ABCD-EFGH-JKLM")
venc.debe_cambiar_password = true
venc.password_temporal_hasta = Time.now - 60
$cuentas["dani.v"] = venc
$ch_rol["dani.v"] = { "rol" => "monitoreo", "activo" => 1 }
check("temporal vencida → 401 genérico") do
  s, b, = pedir("POST", "/api/login", body: { usuario: "dani.v", password: "ABCD-EFGH-JKLM" })
  s == 401 && b["motivo"] == "credenciales"
end
okc = portal_en_memoria(usuario: "eva.ok", password: "una-clave-larga-1")
def okc.update_tracked_fields!(*) = true
def okc.set(*) = true
$cuentas["eva.ok"] = okc
$ch_rol["eva.ok"] = { "rol" => "monitoreo", "activo" => 1 }
check("login correcto emite token con la versión de la cuenta") do
  s, b, = pedir("POST", "/api/login", body: { usuario: "eva.ok", password: "una-clave-larga-1" })
  s == 200 && AuthService.verificar_token(b["token"])[:version] == okc.token_version
end

puts "\n== Errores al cliente =="
reset_caches!
check("ParametroInvalido en una acción con rescue local → 400 (no 500)") do
  s, b, = pedir("GET", "/api/reconocimiento?desde=2026-10-01'%20OR%201=1--", token: tok)
  s == 400 && b["ok"] == false
end
check("error interno → mensaje genérico, sin detalle de ClickHouse") do
  msg = ApplicationController.error_publico(RuntimeError.new("Code: 60. DB::Exception: Table picapmongoprod.secreta doesn't exist"))
  !msg.include?("picapmongoprod") && msg.include?("ref ")
end

puts "\n== Auditoría desde el cliente =="
reset_caches!
$ch_consultas.clear
pedir("POST", "/api/audit/log", token: tok, body: { tipo: "login", modulo: "x", accion: "falso" })
check("POST /api/audit/log fuerza tipo view_open") do
  ins = $ch_consultas.find { |q| q.include?("dashboard_audit_log") }
  ins && ins.include?("'view_open'") && !ins.match?(/'login'/)
end

puts "\n== Rack::Attack: variantes de ruta =="
req = ->(p) { Rack::Attack::Request.new(Rack::MockRequest.env_for(p, method: "POST")) }
check("/api/login, /api/login/, /api/login.json caen en el throttle") do
  ["/api/login", "/api/login/", "/api/login.json", "/api/LOGIN.JSON".sub("LOGIN", "login")].all? { |p| Rack::Attack.ruta_auth?(req.(p), "login") }
end
check("/api/loginx no cae en el throttle de login") { !Rack::Attack.ruta_auth?(req.("/api/loginx"), "login") }

puts "\n#{$total - $fallos}/#{$total} chequeos OK"
exit($fallos.zero? ? 0 : 1)
