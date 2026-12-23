import { requireUser } from "@/lib/auth";
import { readSp } from "@/components/ui";
import TxModule from "@/components/TxModule";

export const metadata = { title: "Cash Out" };

export default async function CashOut({ searchParams }) {
  const u = await requireUser("tx.cashout");
  return (
    <TxModule u={u} sp={await readSp(searchParams)} cfg={{
      kind: "cash_out", base: "/transaccional/cash-out", alertModule: "cashout", report: "dispersiones",
      title: "Cash Out", desc: "Retiros y dispersiones: montos, canales, pendientes y señales de fraccionamiento o ráfagas.",
      totalLabel: "Total dispersado", trendTitle: "Cash out por día",
      breakdowns: [{ field: "channel", title: "Por canal" }, { field: "status", title: "Por estado" }], counterparty: false,
    }} />
  );
}
