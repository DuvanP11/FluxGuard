import Shell from "@/components/Shell";
import { currentUser } from "@/lib/auth";
import { navFor, ROLES } from "@/lib/access";
import { redirect } from "next/navigation";
import { logoutAction } from "@/app/actions/auth";
import { exitTenantAction } from "@/app/actions/platform";

export const dynamic = "force-dynamic";

export default async function PortalLayout({ children }) {
  const u = await currentUser();
  if (!u) redirect("/login");
  return (
    <Shell nav={navFor(u.role)} user={{ name: u.name, username: u.username }} tenantName={u.tenant?.name ?? "Plataforma FluxGuard"}
      roleName={u.viewing ? "Vista de Plataforma" : ROLES[u.role]?.name ?? u.role} logoutAction={logoutAction}
      viewing={u.viewing ? u.tenant.name : null} exitAction={exitTenantAction}>
      {children}
    </Shell>
  );
}
