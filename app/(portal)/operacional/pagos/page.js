import { requireUser } from "@/lib/auth";
import { readSp } from "@/components/ui";
import TxModule from "@/components/TxModule";

export const metadata = { title: "Pagos" };

export default async function Pagos({ searchParams }) {
  const u = await requireUser("op.pagos");
  return (
    <TxModule u={u} sp={await readSp(searchParams)} cfg={{
      kind: "pago", base: "/operacional/pagos", alertModule: "pagos",
      title: "Pagos", desc: "Pagos por medio y estado, rechazos repetidos y uso de códigos promocionales.",
      totalLabel: "Total pagado", trendTitle: "Pagos por día",
      breakdowns: [{ field: "method", title: "Por medio de pago" }, { field: "status", title: "Por estado" }],
    }} />
  );
}
