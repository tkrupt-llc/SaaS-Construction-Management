import { useMemo, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BidAward, type BidPackage, type Organization } from "../lib/api";
import { formatDateTime, formatMoney } from "../lib/format";
import { Card, EmptyState, Field, Notice, PageHeader, SelectField, Spinner, StatusChip } from "../components/ui";
import { BID_STATUS } from "./bidStatus";

type BoardRow = {
  id: string; project_id: string; project_name: string; name: string; trade_name: string | null;
  status: BidPackage["status"]; deadline: string | null; opened_at: string | null; pricing: "lines" | "total";
  invited: number; bids_received: number; open_questions: number; budget: number; award: BidAward | null;
};

// "Active" hides what is finished: awarded and cancelled packages.
const SHOW: Record<string, { label: string; keep: (r: BoardRow) => boolean }> = {
  active: { label: "Active", keep: (r) => r.status !== "awarded" && r.status !== "cancelled" },
  to_open: { label: "Ready to open", keep: (r) => r.status === "closed" && r.bids_received > 0 },
  draft: { label: "Draft", keep: (r) => r.status === "draft" },
  open: { label: "Open", keep: (r) => r.status === "open" },
  evaluating: { label: "Evaluating", keep: (r) => r.status === "evaluating" },
  awarded: { label: "Awarded", keep: (r) => r.status === "awarded" },
  cancelled: { label: "Cancelled", keep: (r) => r.status === "cancelled" },
  all: { label: "All", keep: () => true },
};

/** Every bid package on the projects you can see. */
export function BidsPage({ organization, token, onOpen }: {
  organization: Organization; token: string; onOpen: (projectId: string, packageId: string) => void;
}) {
  const query = useQuery({
    queryKey: ["bid-board", organization.id],
    queryFn: async () => (await api.get<BoardRow[]>("/bids", { headers: authHeaders(token) })).data,
  });
  const [show, setShow] = useState("active");
  const [project, setProject] = useState("");
  const [search, setSearch] = useState("");
  const rows = useMemo(() => query.data ?? [], [query.data]);
  const projects = useMemo(() => [...new Map(rows.map((r) => [r.project_id, r.project_name])).entries()]
    .sort((a, b) => a[1].localeCompare(b[1])), [rows]);
  const text = search.trim().toLowerCase();
  const shown = rows.filter((r) => SHOW[show].keep(r) && (!project || r.project_id === project)
    && (!text || `${r.name} ${r.trade_name ?? ""} ${r.project_name}`.toLowerCase().includes(text)));
  const money = (amount: number) => formatMoney(amount, organization.currency);
  const late = (r: BoardRow) => r.status === "open" && r.deadline !== null && Date.parse(r.deadline) - Date.now() < 2 * 86_400_000;

  return (
    <>
      <PageHeader title="Bids" description="Bid packages on every project you can see." />
      <Card flush>
        <div className="padded vendor-filters">
          <Field label="Search" value={search} placeholder="Package, trade or project" onChange={(e) => setSearch(e.target.value)} />
          <SelectField label="Project" value={project} onChange={(e) => setProject(e.target.value)}>
            <option value="">All projects</option>
            {projects.map(([id, name]) => <option key={id} value={id}>{name}</option>)}
          </SelectField>
          <SelectField label="Show" value={show} onChange={(e) => setShow(e.target.value)}>
            {Object.entries(SHOW).map(([key, s]) => <option key={key} value={key}>{s.label}</option>)}
          </SelectField>
        </div>
        {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
        {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
        {query.isSuccess && shown.length === 0 && (
          <EmptyState title={rows.length ? "No packages match" : "No bid packages yet"}
            description={rows.length ? "Change the search or filters." : "Create one from a project's Bids tab."} />
        )}
        {shown.length > 0 && (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Package</th><th>Trade</th><th>Deadline</th><th>Vendors</th><th className="num">Budget</th><th>Status</th></tr></thead>
              <tbody>
                {shown.map((r) => (
                  <tr key={r.id}>
                    <td>
                      <button type="button" className="row-link" onClick={() => onOpen(r.project_id, r.id)}>{r.name}</button>
                      <span className="cell-sub">{r.project_name}</span>
                    </td>
                    <td>{r.trade_name ?? "—"}</td>
                    <td className={late(r) ? "num-negative" : undefined}>{r.deadline ? formatDateTime(r.deadline) : "—"}</td>
                    <td>{r.invited ? `${r.invited} invited, ${r.bids_received} bid${r.bids_received === 1 ? "" : "s"}` : "—"}</td>
                    <td className="num">{r.budget ? money(r.budget) : "—"}</td>
                    <td>
                      <StatusChip tone={BID_STATUS[r.status].tone}>{BID_STATUS[r.status].label}</StatusChip>
                      {r.status === "closed" && r.bids_received > 0 && <span className="cell-sub">Ready to open</span>}
                      {r.open_questions > 0 && <span className="cell-sub">{r.open_questions} question{r.open_questions === 1 ? "" : "s"} to answer</span>}
                      {r.award?.status === "in_review" && <span className="cell-sub">Award waiting for approval</span>}
                      {r.award?.status === "awarded" && <span className="cell-sub">{r.award.vendor_name}, {money(r.award.amount)}</span>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Card>
    </>
  );
}
