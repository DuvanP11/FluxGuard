# FluxGuard

Portal de **monitoreo financiero** de Fluxa, multiempresa: cada cliente (empresa) tiene sus propios datos, usuarios, reglas y llaves de API, aislados de los demás.

- **Monitoreo Transaccional:** Cash Out, Cash In, Saldos, Control de compras.
- **Monitoreo Operacional:** Storage, Auditorías (bandeja de alertas), Pagos, Bloqueos.
- **Automatización de Informes:** Excel de regulatorio trimestral, dispersiones, recaudos, facturación contable, facturación de almacenamiento, facturación corporativa, confirmación de saldos y alertas.
- **Administración:** usuarios y roles, carga CSV y API de integración, reglas de monitoreo, seguridad (eventos, sesiones, IPs bloqueadas) y datos de la empresa.
- **Plataforma (Fluxa):** alta de empresas cliente con su primer administrador y datos de demostración.

Stack: Next.js 15 (App Router) + React 19, JavaScript, base SQLite (archivo local) o **Turso** (en la nube, para Vercel).

## Correr en local

Requiere Node 22.13 o superior.

```bash
npm install
cp .env.example .env.local     # y completa AUTH_SECRET, PLATFORM_USER, PLATFORM_PASSWORD
npm run dev                    # http://localhost:3020
```

Sin `TURSO_DATABASE_URL`, la base queda en `data/fluxguard.db` (ignorada por git). El primer ingreso crea el usuario de Plataforma con `PLATFORM_USER` / `PLATFORM_PASSWORD` y pide cambiar la contraseña.

Desde **Plataforma → Nueva empresa** se crea un cliente (con la opción "Cargar demo") y se obtiene la contraseña temporal de su administrador.

Si alguien queda por fuera:

```bash
node --env-file=.env.local scripts/usuario.mjs <usuario> <contraseña-nueva>
```

Pruebas: `npm test`.

## Publicar en Vercel

1. **Base de datos (Turso):** crea una base en <https://turso.tech> y copia su URL (`libsql://…`) y un token.
2. **Repositorio:** sube este proyecto a GitHub.
3. **Vercel:** *Add New → Project*, importa el repositorio (Vercel detecta Next.js solo).
4. **Variables de entorno** (Settings → Environment Variables):
   | Variable | Valor |
   |---|---|
   | `AUTH_SECRET` | 32+ caracteres al azar: `node -e "console.log(require('crypto').randomBytes(32).toString('base64url'))"` |
   | `TURSO_DATABASE_URL` | `libsql://…` |
   | `TURSO_AUTH_TOKEN` | token de Turso |
   | `PLATFORM_USER` / `PLATFORM_PASSWORD` | usuario inicial de Plataforma (10+ caracteres, letras y números) |
5. **Deploy.** Las tablas se crean solas en el primer arranque. Entra con el usuario de Plataforma y cambia la contraseña.

## Seguridad

Los mismos parches que el sitio de Fluxa:

- **Cabeceras:** CSP estricta con nonce por petición (sin scripts de terceros), HSTS, `X-Frame-Options: DENY`, `nosniff`, Referrer-Policy, Permissions-Policy, COOP y CORP. Fuentes servidas desde el propio sitio y `no-store` en todo el portal.
- **Contraseñas y sesiones:** contraseñas con scrypt y política de 10+ caracteres. Las sesiones viven en la base como hash y se pueden revocar. La cookie `__Host-`, HttpOnly, SameSite=Strict, va firmada con HMAC. La sesión dura máximo 12 h y se cierra tras 2 h sin actividad.
- **Intentos de ingreso:** límites por usuario+IP, por IP y por usuario, con bloqueo temporal. Los bloqueos de IP pueden ser de una empresa o globales (los globales los pone Plataforma).
- **Peticiones:** CSRF por verificación de origen en todo POST. Los bots de escaneo (`/wp-admin`, `/.env`…) reciben 404.
- **Registro:** eventos de seguridad guardados 90 días y también en los logs de Vercel (prefijo `SECURITY`).
- **Permisos:** cada página y acción revisa el permiso en el servidor; el rol auditor es de solo lectura.
- **Archivos y API:** las llaves de API se guardan como hash y solo se ven al crearlas. Las cargas tienen tope de 4 MB y 20.000 filas. En los Excel y CSV las celdas se escriben como texto, para que una fórmula maliciosa no se ejecute.
- `robots.txt` bloquea la indexación y existe `/.well-known/security.txt`.

## API de integración

```
POST /api/ingest/movimientos      (o /api/ingest/cuentas)
Authorization: Bearer fg_…
Content-Type: application/json    { "rows": [ { "id": "TX-1", "fecha": "2026-12-01T14:30:00Z", "tipo": "cash_out", "monto": 250000, "cuenta": "CL-0001", "estado": "aprobada", "canal": "ATM" } ] }
Content-Type: text/csv            (mismas columnas como encabezados)
```

Tipos de movimiento: `cash_in`, `cash_out`, `compra`, `pago`, `ajuste`, `transferencia`. Estados: `aprobada`, `pendiente`, `rechazada`, `reversada`. Cada carga corre las reglas y devuelve cuántas alertas nuevas se generaron.
