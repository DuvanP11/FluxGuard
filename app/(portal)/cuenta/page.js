import { currentUser } from "@/lib/auth";
import { redirect } from "next/navigation";
import { PageHead } from "@/components/ui";
import { ROLES } from "@/lib/access";
import ChangePassword from "./ChangePassword";

export const metadata = { title: "Mi cuenta" };

export default async function Cuenta({ searchParams }) {
  const u = await currentUser();
  if (!u) redirect("/login");
  const sp = (await searchParams) || {};
  return (
    <>
      <PageHead crumb="Cuenta" title="Mi cuenta" desc={`${u.name} · @${u.username} · ${ROLES[u.role]?.name ?? u.role}`} />
      {u.mustChange || sp.cambiar ? <div className="notice info">Por seguridad, cambia la contraseña temporal antes de continuar.</div> : null}
      <div className="card card-pad" style={{ maxWidth: 520 }}>
        <h2>Cambiar contraseña</h2>
        <div className="sub" style={{ marginBottom: 14 }}>Mínimo 10 caracteres, con letras y números. Al cambiarla se cierran tus demás sesiones.</div>
        <ChangePassword />
      </div>
    </>
  );
}
