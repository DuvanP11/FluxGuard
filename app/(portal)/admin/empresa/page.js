import { requireUser } from "@/lib/auth";
import { one } from "@/lib/db";
import { PageHead } from "@/components/ui";
import { ActionForm, Field } from "@/components/Forms";
import { saveTenantAction } from "@/app/actions/admin";

export const metadata = { title: "Empresa" };
const ZONAS = [[-300, "Colombia, Perú, Ecuador (UTC−5)"], [-360, "México, Centroamérica (UTC−6)"], [-240, "Venezuela, Bolivia, Rep. Dominicana (UTC−4)"], [-180, "Argentina, Chile, Brasil (UTC−3)"], [0, "UTC"], [60, "España (UTC+1)"]];

export default async function Empresa() {
  const u = await requireUser("admin");
  const t = await one("SELECT * FROM tenants WHERE id = ?", u.tid);
  return (
    <>
      <PageHead crumb="Administración" title="Empresa" desc="Nombre y zona horaria. La moneda la define Fluxa al crear la empresa, porque cambia cómo se guardan los montos." />
      <div className="card card-pad" style={{ maxWidth: 640 }}>
        <ActionForm action={saveTenantAction} submit="Guardar" reset={false}>
          <Field label="Nombre" name="name" defaultValue={t.name} required maxLength={120} />
          <Field label="Zona horaria" name="tz">
            <select id="in-tz" name="tz" className="input" defaultValue={String(t.tz_offset)}>
              {ZONAS.map(([v, l]) => <option key={v} value={v}>{l}</option>)}
            </select>
          </Field>
          <Field label="Moneda" name="currency" defaultValue={`${t.currency} · ${t.decimals} decimales`} disabled />
          <Field label="Identificador" name="slug" defaultValue={t.slug} disabled />
        </ActionForm>
      </div>
    </>
  );
}
