import { useMemo, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ProjectDetail } from "../lib/api";
import { formatDate } from "../lib/format";
import { DataGrid, type GridColumn } from "../components/DataGrid";

type Entry = {
  id: string; n: number; at: string; kind: string; note: string; amount: number; total: number;
  line_id: string; line: string; by: string | null; approved_by: string | null;
};
const KIND: Record<string, string> = {
  original: "Original budget", added: "New line", transfer: "Moved between lines", contingency: "From contingency",
  funding: "Additional funding",
};

/** Every movement of the approved budget, newest first. `version` changes when the budget does. */
export function ProjectBudgetLedger({ project, organizationId, token, money, version }: {
  project: ProjectDetail; organizationId: string; token: string; money: (amount: number) => string; version: string;
}) {
  const query = useQuery({
    queryKey: ["budget-ledger", organizationId, project.id, version],
    queryFn: async () => (await api.get<Entry[]>(`/projects/${project.id}/budget/ledger`, { headers: authHeaders(token) })).data,
  });
  const [lineId, setLineId] = useState("");
  const rows = useMemo(() => query.data ?? [], [query.data]);
  const lines = useMemo(() => [...new Map(rows.map((r) => [r.line_id, r.line])).entries()]
    .sort((a, b) => a[1].localeCompare(b[1])), [rows]);
  // With one line chosen, the running amount is that line's own.
  const shown = useMemo(() => {
    if (!lineId) return rows;
    let running = 0;
    return rows.filter((r) => r.line_id === lineId).map((r) => ({ ...r, total: (running += r.amount) }));
  }, [rows, lineId]);
  const columns = useMemo<GridColumn<Entry>[]>(() => [
    { id: "n", header: "No.", value: (r) => r.n, searchable: false },
    { id: "at", header: "Date", value: (r) => r.at, exportValue: (r) => r.at.slice(0, 10), cell: (r) => formatDate(r.at), searchable: false },
    { id: "what", header: "What", value: (r) => r.note,
      cell: (r) => <div className="person-text"><span>{r.note}</span><span className="cell-meta">{KIND[r.kind] ?? r.kind}</span></div> },
    { id: "line", header: "Budget line", value: (r) => r.line },
    { id: "amount", header: "Amount", align: "right", value: (r) => r.amount, searchable: false,
      cell: (r) => <span className={r.amount < 0 ? "num-negative" : undefined}>{r.amount > 0 ? "+" : ""}{money(r.amount)}</span> },
    { id: "total", header: lineId ? "Line after" : "Total after", align: "right", value: (r) => r.total, searchable: false, cell: (r) => money(r.total) },
    { id: "by", header: "Requested by", value: (r) => r.by ?? "—" },
    { id: "approved_by", header: "Approved by", value: (r) => r.approved_by ?? "—" },
  ], [lineId, money]);

  return (
    <DataGrid title="Ledger" description="Everything that has changed this budget." data={shown} columns={columns}
      getRowId={(r) => r.id} itemLabel="entries" exportName="budget-ledger" searchPlaceholder="Search the ledger"
      loading={query.isLoading} error={query.isError ? getApiError(query.error) : undefined}
      emptyTitle="Nothing yet" initialSort={{ id: "n", desc: true }}
      filters={(
        <label className="grid-filter">
          <span>Line</span>
          <select className="input input-sm select" value={lineId} onChange={(e) => setLineId(e.target.value)}>
            <option value="">All lines</option>
            {lines.map(([id, name]) => <option key={id} value={id}>{name}</option>)}
          </select>
        </label>
      )} />
  );
}
