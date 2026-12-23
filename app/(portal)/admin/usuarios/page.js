import { requireUser } from "@/lib/auth";
import { all } from "@/lib/db";
import { ROLES, TENANT_ROLES } from "@/lib/access";
import { PageHead } from "@/components/ui";
import { ActionForm, ActionButton, Field } from "@/components/Forms";
import { createUserAction, setUserActiveAction } from "@/app/actions/admin";
import { RoleSelect, ResetPassword } from "./UserControls";

export const metadata = { title: "Usuarios" };

export default async function Usuarios() {
  const u = await requireUser("admin");
  const users = await all("SELECT id, username, name, email, role, active, must_change, last_login, locked_until FROM users WHERE tenant_id = ? ORDER BY active DESC, name", u.tid);
  const now = Math.floor(Date.now() / 1000);
  return (
    <>
      <PageHead crumb="Administración" title="Usuarios" desc="Quién entra a FluxGuard en tu empresa y qué puede ver. Los cambios de rol cierran la sesión de esa persona." />
      <div className="card card-pad" style={{ marginBottom: 16 }}>
        <h2>Nuevo usuario</h2>
        <div className="sub" style={{ marginBottom: 12 }}>Se genera una contraseña temporal que la persona cambia al entrar por primera vez.</div>
        <ActionForm action={createUserAction} submit="Crear usuario">
          <Field label="Usuario" name="username" required pattern="[a-zA-Z0-9._\-]{3,40}" maxLength={40} autoComplete="off" />
          <Field label="Nombre" name="name" required maxLength={120} />
          <Field label="Correo (opcional)" name="email" type="email" maxLength={160} />
          <Field label="Rol" name="role">
            <select id="in-role" name="role" className="input" defaultValue="financiero">
              {TENANT_ROLES.map((r) => <option key={r} value={r}>{ROLES[r].name}</option>)}
            </select>
          </Field>
        </ActionForm>
      </div>
      <div className="card">
        <div className="table-wrap">
          <table className="t">
            <thead><tr><th>Usuario</th><th>Rol</th><th>Último ingreso</th><th>Estado</th><th>Acciones</th></tr></thead>
            <tbody>{users.map((x) => (
              <tr key={x.id}>
                <td>{x.name}<div className="muted">@{x.username}{x.email ? ` · ${x.email}` : ""}</div></td>
                <td>{x.id === u.id ? ROLES[x.role]?.name : <RoleSelect id={x.id} role={x.role} />}<div className="muted">{ROLES[x.role]?.desc}</div></td>
                <td className="muted">{x.last_login ? `${x.last_login} UTC` : "Nunca"}</td>
                <td>
                  {!x.active ? <span className="badge b-mute">Inactivo</span> : Number(x.locked_until) > now ? <span className="badge b-crit">Bloqueado por intentos</span> : x.must_change ? <span className="badge b-warn">Debe cambiar contraseña</span> : <span className="badge b-good">Activo</span>}
                </td>
                <td>{x.id === u.id ? <span className="muted">Tú</span> : (
                  <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
                    <ResetPassword id={x.id} />
                    <ActionButton action={setUserActiveAction} args={[x.id, !x.active]} label={x.active ? "Desactivar" : "Activar"}
                      className={`btn btn-sm${x.active ? " btn-danger" : ""}`} confirm={x.active ? `¿Desactivar a ${x.username}? Se cerrarán sus sesiones.` : undefined} done="Listo" />
                  </div>
                )}</td>
              </tr>
            ))}</tbody>
          </table>
        </div>
      </div>
    </>
  );
}
