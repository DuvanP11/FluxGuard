// Roles, permisos y menú de FluxGuard. Una sola fuente de verdad: el menú se arma con esto y cada página y
// acción vuelve a comprobar el permiso en el servidor (requireUser(modulo) en lib/auth.js).

export const ROLES = {
  plataforma:  { name: "Plataforma (Fluxa)",   desc: "Administra los clientes de FluxGuard." },
  admin:       { name: "Administrador",        desc: "Todo el portal de su empresa, usuarios y reglas." },
  financiero:  { name: "Analista financiero",  desc: "Monitoreo transaccional, pagos, auditorías e informes." },
  tesoreria:   { name: "Tesorería",            desc: "Cash out, cash in, saldos e informes." },
  contable:    { name: "Contabilidad",         desc: "Informes, saldos, storage y auditorías." },
  operaciones: { name: "Operaciones",          desc: "Monitoreo operacional: storage, pagos, bloqueos." },
  auditor:     { name: "Auditor (solo lectura)", desc: "Ve todos los módulos sin cambiar nada." },
};
export const TENANT_ROLES = Object.keys(ROLES).filter((r) => r !== "plataforma");

// Módulos y quién los ve. "edit" = puede registrar, cambiar estados o bloquear.
const M = {
  "tx.cashout":  { ver: ["admin", "financiero", "tesoreria", "auditor"] },
  "tx.cashin":   { ver: ["admin", "financiero", "tesoreria", "auditor"] },
  "tx.saldos":   { ver: ["admin", "financiero", "tesoreria", "contable", "auditor"] },
  "tx.compras":  { ver: ["admin", "financiero", "auditor"] },
  "op.storage":  { ver: ["admin", "operaciones", "contable", "auditor"], edit: ["admin", "operaciones"] },
  "op.auditorias": { ver: ["admin", "financiero", "contable", "auditor"], edit: ["admin", "financiero", "contable"] },
  "op.pagos":    { ver: ["admin", "financiero", "operaciones", "auditor"] },
  "op.bloqueos": { ver: ["admin", "financiero", "operaciones", "auditor"], edit: ["admin", "financiero", "operaciones"] },
  "informes":    { ver: ["admin", "financiero", "tesoreria", "contable", "auditor"] },
  "admin":       { ver: ["admin"], edit: ["admin"] },
  "plataforma":  { ver: ["plataforma"], edit: ["plataforma"] },
};
export const MODULES = Object.keys(M);

export function can(role, mod, action = "ver") {
  const m = M[mod];
  if (!m) return false;
  if (action === "edit") return (m.edit ?? m.ver).includes(role) && role !== "auditor";
  return m.ver.includes(role);
}

export const NAV = [
  {
    id: "transaccional", title: "Monitoreo Transaccional", icon: "trans",
    items: [
      { mod: "tx.cashout", href: "/transaccional/cash-out", label: "Cash Out" },
      { mod: "tx.cashin", href: "/transaccional/cash-in", label: "Cash In" },
      { mod: "tx.saldos", href: "/transaccional/saldos", label: "Saldos" },
      { mod: "tx.compras", href: "/transaccional/compras", label: "Control de compras" },
    ],
  },
  {
    id: "operacional", title: "Monitoreo Operacional", icon: "oper",
    items: [
      { mod: "op.storage", href: "/operacional/storage", label: "Storage" },
      { mod: "op.auditorias", href: "/operacional/auditorias", label: "Auditorías" },
      { mod: "op.pagos", href: "/operacional/pagos", label: "Pagos" },
      { mod: "op.bloqueos", href: "/operacional/bloqueos", label: "Bloqueos" },
    ],
  },
  {
    id: "informes", title: "Automatización de Informes", icon: "inf",
    items: [{ mod: "informes", href: "/informes", label: "Centro de informes" }],
  },
  {
    id: "admin", title: "Administración", icon: "admin",
    items: [
      { mod: "admin", href: "/admin/usuarios", label: "Usuarios" },
      { mod: "admin", href: "/admin/datos", label: "Datos e integraciones" },
      { mod: "admin", href: "/admin/reglas", label: "Reglas de monitoreo" },
      { mod: "admin", href: "/admin/seguridad", label: "Seguridad" },
      { mod: "admin", href: "/admin/empresa", label: "Empresa" },
    ],
  },
  {
    id: "plataforma", title: "Plataforma", icon: "plat",
    items: [{ mod: "plataforma", href: "/plataforma", label: "Clientes" }],
  },
];

/** Menú filtrado para un rol (secciones sin enlaces visibles no aparecen). */
export function navFor(role) {
  return NAV.map((g) => ({ ...g, items: g.items.filter((i) => can(role, i.mod)) })).filter((g) => g.items.length);
}
