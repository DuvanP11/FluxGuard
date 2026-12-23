import { requireUser } from "@/lib/auth";
import { all } from "@/lib/db";
import { RULES, PARAM_LABEL, ruleParams, disabledRules } from "@/lib/rules";
import { tenantById } from "@/lib/tenants";
import { num } from "@/lib/format";
import { PageHead, SeverityBadge } from "@/components/ui";
import { ActionForm } from "@/components/Forms";
import { saveRulesAction } from "@/app/actions/admin";

export const metadata = { title: "Reglas de monitoreo" };
const MOD = { cashout: "Cash Out", cashin: "Cash In", saldos: "Saldos", compras: "Compras", auditorias: "Auditorías", pagos: "Pagos", bloqueos: "Bloqueos" };

export default async function Reglas() {
  const u = await requireUser("admin");
  const t = await tenantById(u.tid);
  const p = ruleParams(t);
  const off = disabledRules(t);
  const counts = Object.fromEntries((await all("SELECT rule, COUNT(*) AS n FROM alerts WHERE tenant_id = ? GROUP BY rule", t.id)).map((r) => [r.rule, Number(r.n)]));
  const shown = (k) => (PARAM_LABEL[k][1] === "money" ? String(p[k] / 10 ** t.decimals) : String(p[k]));
  return (
    <>
      <PageHead crumb="Administración" title="Reglas de monitoreo"
        desc="Enciende o apaga cada regla y ajusta sus umbrales. Al guardar, se revisan de nuevo los últimos 90 días (las alertas ya creadas no se duplican)." />
      <ActionForm action={saveRulesAction} submit="Guardar reglas" className="stack" reset={false}>
        {RULES.map((r) => (
          <div key={r.id} className="card card-pad">
            <div style={{ display: "flex", gap: 12, alignItems: "flex-start", flexWrap: "wrap" }}>
              <label style={{ display: "flex", gap: 10, alignItems: "center", flex: "1 1 320px", cursor: "pointer" }}>
                <input type="checkbox" name={`on_${r.id}`} value="1" defaultChecked={!off.has(r.id)} style={{ width: 18, height: 18, accentColor: "#4f46e5" }} />
                <span><b>{r.name}</b> <span className="muted">· {MOD[r.module]}</span><div className="sub" style={{ color: "var(--text-2)", fontSize: 12.5 }}>{r.desc}</div></span>
              </label>
              <SeverityBadge v={r.severity} />
              <span className="muted" style={{ fontSize: 12 }}>{num(counts[r.id] ?? 0)} alertas</span>
            </div>
            {r.params.length ? (
              <div className="form-grid" style={{ marginTop: 12 }}>
                {r.params.map((k) => (
                  <div className="field" key={k}>
                    <label htmlFor={`p-${k}`}>{PARAM_LABEL[k][0]}{PARAM_LABEL[k][1] === "money" ? ` (${t.currency})` : ""}</label>
                    <input id={`p-${k}`} name={k} className="input" inputMode="decimal" defaultValue={shown(k)} />
                  </div>
                ))}
              </div>
            ) : null}
          </div>
        ))}
      </ActionForm>
    </>
  );
}
