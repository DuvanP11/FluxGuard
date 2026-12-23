import { requireUser } from "@/lib/auth";
import { readSp } from "@/components/ui";
import TxModule from "@/components/TxModule";

export const metadata = { title: "Cash In" };

export default async function CashIn({ searchParams }) {
  const u = await requireUser("tx.cashin");
  return (
    <TxModule u={u} sp={await readSp(searchParams)} cfg={{
      kind: "cash_in", base: "/transaccional/cash-in", alertModule: "cashin", report: "recaudos",
      title: "Cash In", desc: "Recaudos e ingresos de dinero por canal, con los ingresos de alto monto para revisión.",
      totalLabel: "Total recaudado", trendTitle: "Cash in por día",
      breakdowns: [{ field: "channel", title: "Por canal" }, { field: "status", title: "Por estado" }], counterparty: false,
    }} />
  );
}
