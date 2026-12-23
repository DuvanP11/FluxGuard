// Base de datos de FluxGuard.
//  - En la nube (Vercel): Turso, si existe TURSO_DATABASE_URL. Los datos no se pierden entre despliegues.
//  - En tu computador: un archivo SQLite en data/fluxguard.db, con el SQLite que trae Node.
// Ambas hablan el mismo SQL. El resto del código solo usa all / one / run / batch (asíncronas).
// Multiempresa: toda tabla de datos lleva tenant_id y cada consulta lo filtra (ver lib/auth.js → ctx.tid).

const SCHEMA = `
CREATE TABLE IF NOT EXISTS tenants (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  slug TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  currency TEXT NOT NULL DEFAULT 'COP',
  decimals INTEGER NOT NULL DEFAULT 0,
  tz_offset INTEGER NOT NULL DEFAULT -300,
  settings TEXT NOT NULL DEFAULT '{}',
  active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER,
  username TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  email TEXT,
  role TEXT NOT NULL,
  pass_hash TEXT NOT NULL,
  must_change INTEGER NOT NULL DEFAULT 0,
  active INTEGER NOT NULL DEFAULT 1,
  locked_until INTEGER NOT NULL DEFAULT 0,
  last_login TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS sessions (
  id_hash TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL,
  tenant_id INTEGER,
  ip TEXT,
  agent TEXT,
  expires_at INTEGER NOT NULL,
  last_seen INTEGER NOT NULL,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS sessions_user_idx ON sessions(user_id);
CREATE TABLE IF NOT EXISTS login_attempts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ip TEXT NOT NULL,
  username TEXT NOT NULL,
  ok INTEGER NOT NULL,
  at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS login_attempts_idx ON login_attempts(at, ip, username);
CREATE TABLE IF NOT EXISTS security_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER,
  user_id INTEGER,
  username TEXT,
  kind TEXT NOT NULL,
  ip TEXT,
  detail TEXT,
  at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS security_events_idx ON security_events(tenant_id, at);
-- tenant_id 0 = bloqueo global (lo pone Plataforma); otro valor = solo para los usuarios de esa empresa.
CREATE TABLE IF NOT EXISTS ip_blocks (
  ip TEXT NOT NULL,
  tenant_id INTEGER NOT NULL DEFAULT 0,
  reason TEXT,
  until INTEGER NOT NULL,
  created_by TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  PRIMARY KEY (ip, tenant_id)
);
CREATE TABLE IF NOT EXISTS api_keys (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER NOT NULL,
  name TEXT NOT NULL,
  prefix TEXT NOT NULL,
  key_hash TEXT NOT NULL UNIQUE,
  active INTEGER NOT NULL DEFAULT 1,
  last_used TEXT,
  created_by TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
-- Cuentas monitoreadas: billeteras de clientes, comercios, clientes corporativos o cuentas internas.
CREATE TABLE IF NOT EXISTS accounts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER NOT NULL,
  code TEXT NOT NULL,
  name TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'cliente',
  balance INTEGER NOT NULL DEFAULT 0,
  threshold INTEGER,
  blocked INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  UNIQUE (tenant_id, code)
);
-- Movimientos de dinero. amount en unidades mínimas de la moneda del cliente (tenants.decimals).
-- kind: cash_in | cash_out | compra | pago | ajuste | transferencia
-- status: aprobada | pendiente | rechazada | reversada
CREATE TABLE IF NOT EXISTS transactions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER NOT NULL,
  ext_id TEXT NOT NULL,
  ts TEXT NOT NULL,
  kind TEXT NOT NULL,
  channel TEXT NOT NULL DEFAULT '',
  method TEXT NOT NULL DEFAULT '',
  amount INTEGER NOT NULL,
  account_id INTEGER,
  counterparty TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'aprobada',
  reference TEXT NOT NULL DEFAULT '',
  promo_code TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  UNIQUE (tenant_id, ext_id)
);
CREATE INDEX IF NOT EXISTS tx_tenant_kind_ts ON transactions(tenant_id, kind, ts);
CREATE INDEX IF NOT EXISTS tx_tenant_account ON transactions(tenant_id, account_id, ts);
-- Storage: registro diario de lo almacenado por cliente (base de la facturación de almacenamiento).
CREATE TABLE IF NOT EXISTS storage_records (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER NOT NULL,
  day TEXT NOT NULL,
  account_id INTEGER NOT NULL,
  warehouse TEXT NOT NULL DEFAULT '',
  units INTEGER NOT NULL DEFAULT 0,
  volume_m3 REAL NOT NULL DEFAULT 0,
  rate INTEGER NOT NULL DEFAULT 0,
  notes TEXT NOT NULL DEFAULT '',
  created_by TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS storage_idx ON storage_records(tenant_id, day);
-- Alertas que generan las reglas de monitoreo; Auditorías las revisa y las cierra.
CREATE TABLE IF NOT EXISTS alerts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER NOT NULL,
  rule TEXT NOT NULL,
  module TEXT NOT NULL,
  severity TEXT NOT NULL,
  tx_id INTEGER,
  account_id INTEGER,
  amount INTEGER,
  detail TEXT NOT NULL,
  dedupe TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'abierta',
  resolution TEXT,
  assigned TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  updated_at TEXT NOT NULL DEFAULT (datetime('now')),
  UNIQUE (tenant_id, dedupe)
);
CREATE INDEX IF NOT EXISTS alerts_idx ON alerts(tenant_id, status, module);
-- Bloqueos de cuentas (con motivo, vigencia y quién los levantó).
CREATE TABLE IF NOT EXISTS blocks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tenant_id INTEGER NOT NULL,
  account_id INTEGER NOT NULL,
  reason TEXT NOT NULL,
  until TEXT,
  active INTEGER NOT NULL DEFAULT 1,
  created_by TEXT,
  lifted_by TEXT,
  lifted_at TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS blocks_idx ON blocks(tenant_id, active);
`;

// Cambios a tablas que ya existen en bases creadas antes (se ignoran si ya se aplicaron).
const MIGRATIONS = [
  "ALTER TABLE sessions ADD COLUMN view_tenant_id INTEGER",
];

export const usingCloudDb = () => !!process.env.TURSO_DATABASE_URL?.trim();

async function openCloud() {
  const { createClient } = await import("@libsql/client");
  const client = createClient({ url: process.env.TURSO_DATABASE_URL.trim(), authToken: process.env.TURSO_AUTH_TOKEN?.trim() || undefined });
  await client.executeMultiple(SCHEMA);
  for (const m of MIGRATIONS) { try { await client.execute(m); } catch {} }
  const plain = (rs) => rs.rows.map((r) => Object.fromEntries(rs.columns.map((c, i) => [c, r[i]])));
  return {
    all: async (sql, p) => plain(await client.execute({ sql, args: p })),
    run: async (sql, p) => {
      const rs = await client.execute({ sql, args: p });
      return { changes: rs.rowsAffected, lastInsertRowid: rs.lastInsertRowid == null ? null : Number(rs.lastInsertRowid) };
    },
    // Varias sentencias en una sola transacción (una ida y vuelta a Turso).
    batch: async (stmts) => { await client.batch(stmts.map(([sql, args]) => ({ sql, args })), "write"); },
  };
}

async function openLocal() {
  const fs = await import("node:fs"), path = await import("node:path");
  // Se pide en tiempo de ejecución para que el empaquetador de Next no lo toque.
  const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
  const dir = path.join(process.cwd(), "data");
  fs.mkdirSync(dir, { recursive: true });
  const db = new DatabaseSync(path.join(dir, "fluxguard.db"));
  db.exec("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;");
  db.exec(SCHEMA);
  for (const m of MIGRATIONS) { try { db.exec(m); } catch {} }
  return {
    all: async (sql, p) => db.prepare(sql).all(...p),
    run: async (sql, p) => {
      const r = db.prepare(sql).run(...p);
      return { changes: Number(r.changes), lastInsertRowid: Number(r.lastInsertRowid) };
    },
    batch: async (stmts) => {
      db.exec("BEGIN");
      try { for (const [sql, args] of stmts) db.prepare(sql).run(...args); db.exec("COMMIT"); }
      catch (e) { db.exec("ROLLBACK"); throw e; }
    },
  };
}

function getDb() {
  // Una sola conexión por proceso (en desarrollo el módulo se recarga y se reutiliza).
  globalThis.__fgDb ??= (async () => (usingCloudDb() ? openCloud() : openLocal()))()
    .catch((e) => { globalThis.__fgDb = null; throw e; });
  return globalThis.__fgDb;
}

export const all = async (sql, ...p) => (await getDb()).all(sql, p);
export const one = async (sql, ...p) => (await all(sql, ...p))[0];
export const run = async (sql, ...p) => (await getDb()).run(sql, p);
/** stmts: [[sql, [args]], ...] en una transacción. Se parte en lotes para no exceder límites de Turso. */
export async function batch(stmts, size = 400) {
  const db = await getDb();
  for (let i = 0; i < stmts.length; i += size) await db.batch(stmts.slice(i, i + size));
}
