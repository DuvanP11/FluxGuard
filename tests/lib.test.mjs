// Pruebas de las piezas sin base de datos: CSV, formatos y rangos, permisos y política de contraseñas.
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseCsv, csvCell, normKey } from "../lib/csv.js";
import { parseMoney, range, money, daysBetween, addDays } from "../lib/format.js";
import { can, navFor } from "../lib/access.js";
import { passwordProblem } from "../lib/security.js";

test("CSV: separador ; de Excel, comillas y encabezados normalizados", () => {
  const rows = parseCsv('Código;"Nombre completo";Saldo\r\nCL-1;"Pérez; Ana";1500\r\n\r\nCL-2;"Dice ""hola""";0\n');
  assert.equal(rows.length, 2);
  assert.deepEqual(Object.keys(rows[0]), ["codigo", "nombre_completo", "saldo"]);
  assert.equal(rows[0].nombre_completo, "Pérez; Ana");
  assert.equal(rows[1].nombre_completo, 'Dice "hola"');
  assert.equal(normKey(" Código Promo "), "codigo_promo");
});

test("CSV: límite de filas", () => {
  assert.throws(() => parseCsv("a\n1\n2\n3\n4", { maxRows: 2 }));
});

test("CSV: neutraliza fórmulas al exportar", () => {
  assert.equal(csvCell("=HYPERLINK(1)"), "'=HYPERLINK(1)");
  assert.equal(csvCell("@cmd"), "'@cmd");
  assert.equal(csvCell("a,b"), '"a,b"');
});

test("Montos escritos por personas", () => {
  assert.equal(parseMoney("1.250.000", 0), 1250000);
  assert.equal(parseMoney("$ 5,000,000", 0), 5000000);
  assert.equal(parseMoney("1250,50", 2), 125050);
  assert.equal(parseMoney("1.250.000,5", 2), 125000050);
  assert.equal(parseMoney("abc", 0), null);
  assert.equal(parseMoney("", 0), null);
});

test("Rango de fechas en hora de Colombia", () => {
  const r = range({ desde: "2026-12-01", hasta: "2026-12-03" }, -300);
  assert.equal(r.fromUtc, "2026-12-01T05:00:00.000Z");
  assert.equal(r.toUtc, "2026-12-04T05:00:00.000Z");
  assert.equal(daysBetween(r.desde, r.hasta).length, 3);
  const inv = range({ desde: "2026-12-05", hasta: "2026-12-01" }, -300);
  assert.equal(inv.desde, "2026-12-01");
  const bad = range({ desde: "x'; DROP", hasta: "2026-12-10" }, -300, 7);
  assert.equal(bad.desde, addDays("2026-12-10", -6));
});

test("Formato de moneda por empresa", () => {
  assert.match(money(1500000, { currency: "COP", decimals: 0 }), /1\.500\.000/);
  assert.match(money(12345, { currency: "USD", decimals: 2 }), /123,45/);
});

test("Permisos: auditor solo lee, admin no entra a plataforma", () => {
  assert.equal(can("auditor", "op.bloqueos"), true);
  assert.equal(can("auditor", "op.bloqueos", "edit"), false);
  assert.equal(can("operaciones", "op.bloqueos", "edit"), true);
  assert.equal(can("tesoreria", "op.storage"), false);
  assert.equal(can("admin", "plataforma"), false);
  assert.equal(can("plataforma", "tx.cashout"), false);
  assert.deepEqual(navFor("plataforma").map((g) => g.id), ["plataforma"]);
  assert.ok(!navFor("tesoreria").some((g) => g.id === "admin"));
});

test("Política de contraseñas", () => {
  assert.ok(passwordProblem("corta1"));
  assert.ok(passwordProblem("solamenteletras"));
  assert.ok(passwordProblem("maria2026maria", "maria"));
  assert.equal(passwordProblem("Clave-Segura-2026", "maria"), null);
});
