// Crea o restablece un usuario desde la terminal (útil para el primer acceso o si alguien queda por fuera).
//   node --env-file=.env.local scripts/usuario.mjs <usuario> <contraseña> [rol] [empresa-slug]
// Sin rol: solo cambia la contraseña de un usuario existente. Con rol "plataforma" no lleva empresa.
// Usa la misma base que la app: Turso si TURSO_DATABASE_URL está definida, si no data/fluxguard.db.
import { scrypt, randomBytes } from "node:crypto";
import { promisify } from "node:util";
import { one, run } from "../lib/db.js";
import { passwordProblem } from "../lib/security.js";
import { ROLES } from "../lib/access.js";

const [, , userRaw, pass, role, slug] = process.argv;
const username = String(userRaw ?? "").trim().toLowerCase();
if (!username || !pass) {
  console.error("Uso: node --env-file=.env.local scripts/usuario.mjs <usuario> <contraseña> [rol] [empresa-slug]");
  process.exit(1);
}
const problem = passwordProblem(pass, username);
if (problem) { console.error(problem); process.exit(1); }
const salt = randomBytes(16);
const key = await promisify(scrypt)(pass, salt, 64, { N: 16384, r: 8, p: 1 });
const hash = `scrypt$${salt.toString("base64")}$${key.toString("base64")}`;
const existing = await one("SELECT id FROM users WHERE username = ?", username);
if (existing) {
  await run("UPDATE users SET pass_hash = ?, must_change = 0, locked_until = 0, active = 1 WHERE id = ?", hash, existing.id);
  await run("DELETE FROM sessions WHERE user_id = ?", existing.id);
  console.log(`Contraseña de ${username} actualizada.`);
} else {
  if (!ROLES[role]) { console.error(`El usuario no existe. Indica un rol para crearlo: ${Object.keys(ROLES).join(", ")}`); process.exit(1); }
  let tid = null;
  if (role !== "plataforma") {
    const t = await one("SELECT id FROM tenants WHERE slug = ?", slug ?? "");
    if (!t) { console.error("Indica el slug de una empresa existente."); process.exit(1); }
    tid = t.id;
  }
  await run("INSERT INTO users (tenant_id, username, name, role, pass_hash) VALUES (?, ?, ?, ?, ?)", tid, username, username, role, hash);
  console.log(`Usuario ${username} (${role}) creado.`);
}
process.exit(0);
