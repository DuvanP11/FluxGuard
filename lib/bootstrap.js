// Primer arranque: crea el usuario de Plataforma (Fluxa) desde PLATFORM_USER / PLATFORM_PASSWORD si todavía no
// existe ninguno. Así un despliegue nuevo en Vercel queda listo sin tocar la base a mano.
import { one, run } from "./db.js";
import { hashPassword } from "./auth.js";
import { passwordProblem, logEvent } from "./security.js";

export async function ensurePlatformUser() {
  if (globalThis.__fgBootstrapped) return;
  const has = await one("SELECT 1 FROM users WHERE role = 'plataforma' LIMIT 1");
  if (!has) {
    const user = process.env.PLATFORM_USER?.trim().toLowerCase();
    const pass = process.env.PLATFORM_PASSWORD;
    if (user && pass && !passwordProblem(pass, user)) {
      await run(
        "INSERT INTO users (tenant_id, username, name, role, pass_hash, must_change) VALUES (NULL, ?, ?, 'plataforma', ?, 1)",
        user, "Plataforma Fluxa", await hashPassword(pass),
      );
      await logEvent({ username: user, kind: "usuario_plataforma_creado" });
    } else if (user && pass) {
      console.error("PLATFORM_PASSWORD no cumple la política (10+ caracteres, letras y números, sin el usuario).");
    }
  }
  globalThis.__fgBootstrapped = true;
}
