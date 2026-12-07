import { useQuery } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BidPackage, type ProjectDetail } from "../lib/api";
import { Card, EmptyState, Notice, Spinner, StatusChip } from "../components/ui";
import { BID_STATUS } from "./bidStatus";
import { CONTRACT_STATUS } from "./ProjectContractsTab";

type PackageRow = {
  id: string; name: string; status: BidPackage["status"]; lines: number; budget: number;
  award: { vendor_name: string; amount: number } | null;
  contract: { id: string; number: string; status: "draft" | "executed" | "terminated"; amount: number; original_amount: number } | null;
  committed: number; approved: number; paid: number; pending_changes: number; remaining: number;
};
type ByPackage = {
  packages: PackageRow[];
  unpackaged: { lines: number; budget: number; committed: number; approved: number; paid: number; remaining: number } | null;
};

/** The budget by bid package: what each package was budgeted, awarded, contracted and committed. */
export function ProjectBudgetPackages({ project, organizationId, token, money, version }: {
  project: ProjectDetail; organizationId: string; token: string; money: (n: number) => string; version: string;
}) {
  const query = useQuery({
    queryKey: ["budget-by-package", organizationId, project.id, version],
    queryFn: async () => (await api.get<ByPackage>(`/projects/${project.id}/budget/by-package`, { headers: authHeaders(token) })).data,
  });
  const rows = query.data?.packages ?? [];
  const other = query.data?.unpackaged;
  const sum = (pick: (p: PackageRow) => number) => rows.reduce((total, p) => total + pick(p), 0);

  return (
    <Card flush title="By bid package"
      description="Each package's budget against its award and contract. Committed is a signed contract's amount, including approved change orders; Approved is what its approved invoices billed, and Paid what has been paid.">
      {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {query.isSuccess && rows.length === 0 && <EmptyState title="No bid packages yet" description="Packages made on the Bids tab show here." />}
      {rows.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr>
                <th>Package</th><th className="num">Budget</th><th>Awarded</th><th>Contract</th>
                <th className="num">Committed</th><th className="num">Approved</th><th className="num">Paid</th><th className="num">Remaining</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((p) => (
                <tr key={p.id}>
                  <td>
                    <span className="cell-title">{p.name}</span>
                    <span className="cell-sub">
                      <StatusChip tone={BID_STATUS[p.status].tone}>{BID_STATUS[p.status].label}</StatusChip>{" "}
                      {p.lines} line{p.lines === 1 ? "" : "s"}
                    </span>
                  </td>
                  <td className="num">{money(p.budget)}</td>
                  <td>
                    {p.award ? <>{money(p.award.amount)}<span className="cell-sub">{p.award.vendor_name}</span></> : "—"}
                  </td>
                  <td>
                    {p.contract ? (
                      <>
                        {p.contract.number} <StatusChip tone={CONTRACT_STATUS[p.contract.status].tone}>{CONTRACT_STATUS[p.contract.status].label}</StatusChip>
                        {p.contract.amount !== p.contract.original_amount && (
                          <span className="cell-sub">{money(p.contract.original_amount)} + changes {money(p.contract.amount - p.contract.original_amount)}</span>
                        )}
                        {p.pending_changes !== 0 && <span className="cell-sub">In approval: {p.pending_changes > 0 ? "+" : ""}{money(p.pending_changes)}</span>}
                      </>
                    ) : "—"}
                  </td>
                  <td className="num">{money(p.committed)}</td>
                  <td className="num">{money(p.approved)}</td>
                  <td className="num">{money(p.paid)}</td>
                  <td className={`num${p.remaining < 0 ? " num-negative" : ""}`}>{money(p.remaining)}</td>
                </tr>
              ))}
              {other && other.lines > 0 && (
                <tr>
                  <td><span className="cell-title">Not in a package</span><span className="cell-sub">{other.lines} line{other.lines === 1 ? "" : "s"}</span></td>
                  <td className="num">{money(other.budget)}</td><td>—</td><td>—</td>
                  <td className="num">{money(other.committed)}</td>
                  <td className="num">{money(other.approved)}</td>
                  <td className="num">{money(other.paid)}</td>
                  <td className={`num${other.remaining < 0 ? " num-negative" : ""}`}>{money(other.remaining)}</td>
                </tr>
              )}
            </tbody>
            <tfoot>
              <tr>
                <th>Packages</th><th className="num">{money(sum((p) => p.budget))}</th>
                <th>{money(rows.reduce((t, p) => t + (p.award?.amount ?? 0), 0))}</th><th />
                <th className="num">{money(sum((p) => p.committed))}</th>
                <th className="num">{money(sum((p) => p.approved))}</th>
                <th className="num">{money(sum((p) => p.paid))}</th>
                <th className={`num${sum((p) => p.remaining) < 0 ? " num-negative" : ""}`}>{money(sum((p) => p.remaining))}</th>
              </tr>
            </tfoot>
          </table>
        </div>
      )}
      {rows.length > 0 && <p className="padded field-hint">A budget line in two packages counts in both rows.</p>}
    </Card>
  );
}
