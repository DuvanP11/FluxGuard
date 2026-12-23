// Datos de demostración (ficticios) para mostrar FluxGuard a un cliente: cuentas, ~60 días de movimientos,
// registros de storage, un par de bloqueos y anomalías sembradas a propósito para que las reglas las detecten.
// Todo con una semilla fija: la misma demo siempre da los mismos números.
import { batch, all } from "./db.js";
import { clearTenantData } from "./tenants.js";
import { runRules } from "./rules.js";

function prng(seed) {
  return () => {
    seed |= 0; seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const NOMBRES = ["Andrea", "Carlos", "Diana", "Felipe", "Gloria", "Hernán", "Isabel", "Jorge", "Karen", "Luis", "Marcela", "Nicolás", "Olga", "Pablo", "Rosa", "Sergio", "Tatiana", "Valentina", "Wilson", "Yesenia"];
const APELLIDOS = ["Gómez", "Rodríguez", "Martínez", "López", "Ramírez", "Torres", "Díaz", "Vargas", "Rojas", "Moreno", "Castro", "Ortiz"];
const COMERCIOS = ["Supermercado La Cosecha", "Droguería Vida", "Ferretería El Tornillo", "Restaurante Sabor Andino", "Tienda Tecno Plus", "Papelería Lápiz", "Panadería Trigal", "Óptica Visión", "Estación Combustible Ruta", "Almacén Moda Urbana", "Cine Estrella", "Librería Letras", "Mascotas Felices", "Gimnasio Activo", "Floristería Jardín", "Café Montaña", "Hotel Mirador", "Taller AutoMax", "Licorera La 80", "Electro Hogar"];
const CORPORATIVOS = ["Logística Andina S.A.S.", "Grupo Constructor Nova", "Clínica Santa Fe", "Distribuidora Caribe", "Agroindustrias del Valle", "Transportes Rápido Sur", "Colegio Nuevo Horizonte", "Textiles Medellín", "Energía Verde S.A.", "Seguros Cóndor"];

export async function seedDemo(tenant) {
  const r = prng(20261222);
  const pickOne = (a) => a[Math.floor(r() * a.length)];
  const between = (a, b) => Math.round(a + r() * (b - a));
  const round = (v, step = 1000) => Math.max(step, Math.round(v / step) * step);
  const tid = tenant.id, tz = tenant.tz ?? -300;

  await clearTenantData(tid);

  // ── Cuentas ──
  const accs = [];
  for (let i = 1; i <= 90; i++) accs.push({ code: `CL-${String(i).padStart(4, "0")}`, name: `${pickOne(NOMBRES)} ${pickOne(APELLIDOS)}`, kind: "cliente", balance: round(between(50_000, 6_000_000)), threshold: null });
  COMERCIOS.forEach((n, i) => accs.push({ code: `CO-${String(i + 1).padStart(3, "0")}`, name: n, kind: "comercio", balance: round(between(1_000_000, 15_000_000)), threshold: null }));
  CORPORATIVOS.forEach((n, i) => accs.push({ code: `CP-${String(i + 1).padStart(3, "0")}`, name: n, kind: "corporativo", balance: round(between(10_000_000, 80_000_000)), threshold: 100_000_000 }));
  accs.push({ code: "IN-001", name: "Cuenta puente de tesorería", kind: "interna", balance: 250_000_000, threshold: 500_000_000 });
  // Saldos que superan el umbral general (alerta de saldos).
  accs[3].balance = 26_500_000; accs[17].balance = 31_200_000; accs[41].balance = 22_800_000;
  await batch(accs.map((a) => ["INSERT INTO accounts (tenant_id, code, name, kind, balance, threshold) VALUES (?, ?, ?, ?, ?, ?)", [tid, a.code, a.name, a.kind, a.balance, a.threshold]]));
  const ids = new Map((await all("SELECT id, code FROM accounts WHERE tenant_id = ?", tid)).map((x) => [x.code, x.id]));
  const clientes = accs.filter((a) => a.kind === "cliente").map((a) => a.code);
  const corporativos = accs.filter((a) => a.kind === "corporativo").map((a) => a.code);

  // ── Movimientos ──
  const tx = [];
  let seq = 0;
  const hoyUtc = Date.now();
  const iso = (dayOffset, hour, minute, second = 0) => {
    const d = new Date(hoyUtc + tz * 60000);
    d.setUTCDate(d.getUTCDate() - dayOffset);
    d.setUTCHours(hour, minute, second, 0);
    return new Date(d.getTime() - tz * 60000).toISOString();
  };
  const hora = () => { const h = [7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21]; return pickOne(h); };
  const push = (o) => tx.push({ ext: `DEMO-${String(++seq).padStart(6, "0")}`, channel: "", method: "", counterparty: "", status: "aprobada", reference: "", promo: "", ...o });

  for (let d = 59; d >= 0; d--) {
    const dow = new Date(hoyUtc - d * 86400000).getUTCDay();
    const n = dow === 0 ? 45 : dow === 6 ? 70 : between(80, 110);
    for (let k = 0; k < n; k++) {
      const x = r(), ts = iso(d, hora(), between(0, 59), between(0, 59)), acc = pickOne(clientes);
      if (x < 0.3) push({ ts, kind: "cash_in", amount: round(between(20_000, 2_000_000)), acc, channel: pickOne(["PSE", "Corresponsal", "Efectivo", "Transferencia"]), status: r() < 0.03 ? "rechazada" : "aprobada", reference: `REC-${between(100000, 999999)}` });
      else if (x < 0.55) push({ ts, kind: "cash_out", amount: round(between(50_000, 3_000_000)), acc, channel: pickOne(["Daviplata", "Nequi", "Banco", "Cajero"]), status: r() < 0.06 ? "rechazada" : r() < 0.05 ? "pendiente" : "aprobada", counterparty: "Cuenta propia" });
      else if (x < 0.8) push({ ts, kind: "compra", amount: round(between(8_000, 600_000), 100), acc, channel: pickOne(["App", "Datáfono", "QR"]), counterparty: pickOne(COMERCIOS) });
      else if (x < 0.95) {
        const rech = r() < 0.12;
        push({ ts, kind: "pago", amount: round(between(15_000, 900_000), 100), acc, method: pickOne(["Tarjeta crédito", "Tarjeta débito", "PSE"]), channel: "Web", status: rech ? "rechazada" : "aprobada", promo: !rech && r() < 0.15 ? pickOne(["BIENVENIDA", "NAVIDAD25", "AMIGO10"]) : "", counterparty: pickOne(["Servicio mensual", "Recarga", "Factura"]) });
      } else if (x < 0.99) push({ ts, kind: "transferencia", amount: round(between(100_000, 4_000_000)), acc: pickOne(corporativos), channel: "Banco", counterparty: pickOne(CORPORATIVOS) });
      else push({ ts, kind: "ajuste", amount: round(between(10_000, 300_000)), acc, channel: "Back office", reference: `AJ-${between(1000, 9999)}` });
    }
  }

  // ── Anomalías sembradas ──
  const sosp = clientes[7], sosp2 = clientes[22], sosp3 = clientes[55];
  push({ ts: iso(2, 11, 15), kind: "cash_out", amount: 7_800_000, acc: clientes[12], channel: "Banco" });
  push({ ts: iso(9, 16, 40), kind: "cash_out", amount: 12_500_000, acc: clientes[30], channel: "Banco" });
  for (let i = 0; i < 4; i++) push({ ts: iso(3, 10 + i, 5 * i), kind: "cash_out", amount: 4_600_000 + i * 50_000, acc: sosp, channel: "Nequi" });
  for (let i = 0; i < 6; i++) push({ ts: iso(1, 14, 2 + i * 5), kind: "cash_out", amount: round(between(300_000, 900_000)), acc: sosp2, channel: "Daviplata" });
  push({ ts: iso(5, 9, 0, 10), kind: "cash_out", amount: 1_450_000, acc: sosp3, channel: "Banco" });
  push({ ts: iso(5, 9, 0, 55), kind: "cash_out", amount: 1_450_000, acc: sosp3, channel: "Banco" });
  push({ ts: iso(4, 2, 37), kind: "cash_out", amount: 2_900_000, acc: clientes[61], channel: "Cajero" });
  push({ ts: iso(6, 3, 12), kind: "compra", amount: 1_800_000, acc: clientes[64], channel: "App", counterparty: "Tienda Tecno Plus" });
  push({ ts: iso(2, 15, 30), kind: "compra", amount: 3_950_000, acc: clientes[70], channel: "App", counterparty: "Electro Hogar" });
  push({ ts: iso(7, 12, 0), kind: "ajuste", amount: 2_000_000, acc: clientes[33], channel: "Back office", reference: "" });
  push({ ts: iso(1, 18, 20), kind: "ajuste", amount: 850_000, acc: clientes[48], channel: "Back office", reference: "" });
  push({ ts: iso(3, 8, 10), kind: "cash_in", amount: 14_000_000, acc: clientes[9], channel: "Transferencia", reference: "REC-778812" });
  for (let i = 0; i < 4; i++) push({ ts: iso(2, 20, 10 + i * 3), kind: "pago", amount: 420_000, acc: clientes[80], method: "Tarjeta crédito", channel: "Web", status: "rechazada", counterparty: "Recarga" });
  for (let i = 0; i < 4; i++) push({ ts: iso(10 + i * 3, 13, 15), kind: "pago", amount: 60_000, acc: clientes[84], method: "Tarjeta débito", channel: "Web", promo: "BIENVENIDA", counterparty: "Servicio mensual" });

  await batch(tx.map((t) => [
    `INSERT INTO transactions (tenant_id, ext_id, ts, kind, channel, method, amount, account_id, counterparty, status, reference, promo_code)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    [tid, t.ext, t.ts, t.kind, t.channel, t.method, t.amount, ids.get(t.acc), t.counterparty, t.status, t.reference, t.promo],
  ]));

  // ── Storage: registro diario por cliente corporativo y bodega ──
  const st = [];
  corporativos.slice(0, 6).forEach((code, ci) => {
    let units = between(200, 1500);
    const rate = [350, 420, 500][ci % 3];
    for (let d = 59; d >= 0; d--) {
      if (new Date(hoyUtc - d * 86400000).getUTCDay() === 0) continue;
      units = Math.max(50, units + between(-60, 70));
      const dia = iso(d, 12, 0).slice(0, 10);
      st.push([tid, dia, ids.get(code), ci % 2 ? "Bodega Norte" : "Bodega Sur", units, Math.round(units * 0.08 * 10) / 10, rate]);
    }
  });
  await batch(st.map((s) => ["INSERT INTO storage_records (tenant_id, day, account_id, warehouse, units, volume_m3, rate, created_by) VALUES (?, ?, ?, ?, ?, ?, ?, 'demo')", s]));

  // ── Bloqueos: uno vigente (con un movimiento posterior) y uno ya levantado ──
  await batch([
    ["INSERT INTO blocks (tenant_id, account_id, reason, active, created_by, created_at) VALUES (?, ?, ?, 1, 'demo', datetime('now', '-4 days'))", [tid, ids.get(clientes[5]), "Suplantación reportada por el titular"]],
    ["INSERT INTO blocks (tenant_id, account_id, reason, active, created_by, lifted_by, lifted_at, created_at) VALUES (?, ?, ?, 0, 'demo', 'demo', datetime('now', '-10 days'), datetime('now', '-20 days'))", [tid, ids.get(clientes[15]), "Validación de identidad pendiente"]],
    ["UPDATE accounts SET blocked = 1 WHERE id = ?", [ids.get(clientes[5])]],
    [`INSERT INTO transactions (tenant_id, ext_id, ts, kind, channel, amount, account_id, status) VALUES (?, ?, ?, 'cash_out', 'Nequi', 650000, ?, 'aprobada')`, [tid, "DEMO-BLQ-1", iso(1, 10, 45), ids.get(clientes[5])]],
  ]);

  const alertas = await runRules(tenant, new Date(0).toISOString());
  return { cuentas: accs.length, movimientos: tx.length + 1, storage: st.length, alertas };
}
