import { requireUser } from "@/lib/auth";
import { readSp } from "@/components/ui";
import TxModule from "@/components/TxModule";

export const metadata = { title: "Control de compras" };

export default async function Compras({ searchParams }) {
  const u = await requireUser("tx.compras");
  return (
    <TxModule u={u} sp={await readSp(searchParams)} cfg={{
      kind: "compra", base: "/transaccional/compras", alertModule: "compras",
      title: "Control de compras", desc: "Compras por comercio y canal, con las compras inusuales frente al comportamiento de cada cuenta.",
      totalLabel: "Total en compras", trendTitle: "Compras por día",
      breakdowns: [{ field: "counterparty", title: "Por comercio" }, { field: "channel", title: "Por canal" }],
    }} />
  );
}
