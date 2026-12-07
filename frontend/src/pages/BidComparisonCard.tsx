import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BidComparison, type BidPackage, type Organization, type ProjectDetail } from "../lib/api";
import { SidePanel } from "../components/SidePanel";
import { formatDate, formatDateTime, formatMoney } from "../lib/format";
import { Badge, Card, Notice, Spinner } from "../components/ui";

/** One CSV cell: quoted, with quotes doubled. Values starting with = + - @ are prefixed so Excel shows them as text. */
const cell = (value: string | number | null | undefined) => {
  const text = value === null || value === undefined ? "" : String(value);
  const safe = typeof value === "string" && /^[=+\-@]/.test(text) ? `'${text}` : text;
  return `"${safe.replace(/"/g, '""')}"`;
};

/** Downloads the comparison as a CSV file that opens in Excel. */
function exportCsv(name: string, data: BidComparison) {
  const { lines, bids } = data;
  const byLine = data.pricing === "lines";
  const rows: (string | number | null)[][] = [
    ["Budget line", "Budget", ...bids.map((b) => b.vendor_name)],
    ...lines.map((l) => [l.label, l.budget, ...bids.map((b) => (byLine ? b.prices[l.id] ?? "Not priced" : "In the total"))]),
    ["Total", lines.reduce((sum, l) => sum + l.budget, 0), ...bids.map((b) => b.total)],
    ["Tax", null, ...bids.map((b) => (b.includes_tax ? "Included" : "Not included"))],
    ["Earliest start", null, ...bids.map((b) => b.start_date ?? "")],
    ["Exclusions", null, ...bids.map((b) => b.exclusions ?? "")],
    ["Notes", null, ...bids.map((b) => b.notes ?? "")],
    ["Submitted", null, ...bids.map((b) => b.submitted_at)],
  ];
  const csv = "\uFEFF" + rows.map((r) => r.map(cell).join(",")).join("\r\n");
  const url = URL.createObjectURL(new Blob([csv], { type: "text/csv;charset=utf-8" }));
  const a = document.createElement("a");
  a.href = url;
  a.download = `${name.replace(/[^\w -]+/g, "").trim() || "bids"} - bid comparison.csv`;
  a.click();
  URL.revokeObjectURL(url);
}

const AWARD = { in_review: "is waiting for approval", rejected: "was rejected", withdrawn: "was withdrawn", cancelled: "was cancelled" };

/** Task 8.6: the opened bids side by side, against the package's budget. */
export function BidComparisonCard({ bid, project, organization, token, refresh, onClose }: {
  bid: BidPackage; project: ProjectDetail; organization: Organization; token: string; refresh: () => Promise<void>; onClose?: () => void;
}) {
  const path = `/projects/${project.id}/bids/${bid.id}`;
  const queryClient = useQueryClient();
  const queryKey = ["bid-comparison", organization.id, bid.id];
  const [choosing, setChoosing] = useState<string | null>(null);
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<BidComparison>(`${path}/comparison`, { headers: authHeaders(token) })).data,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.get<{ url: string }>(`${path}/bid-files/${id}/link`, { headers: authHeaders(token) })).data.url);
    },
  });
  const money = (amount: number) => formatMoney(amount, organization.currency);
  const data = query.data;
  const close = onClose && <button type="button" className="btn btn-ghost" onClick={onClose}>Close</button>;
  if (query.isLoading) return <Card title="Compare bids" actions={close}><div className="inline-loading"><Spinner />Loading…</div></Card>;
  if (!data) return <Card title="Compare bids" actions={close}><Notice>{getApiError(query.error)}</Notice></Card>;

  const { lines, bids, award } = data;
  // Choosing is open while the bids are being compared and no award is waiting.
  const canChoose = bid.status === "evaluating" && award?.status !== "in_review";
  const after = async () => { setChoosing(null); await queryClient.invalidateQueries({ queryKey }); await refresh(); };
  const budget = lines.reduce((sum, l) => sum + l.budget, 0);
  const byLine = data.pricing === "lines";
  const complete = (b: (typeof bids)[number]) => !byLine || lines.every((l) => b.prices[l.id] !== undefined);
  const full = bids.filter(complete);
  // Comparing totals is only fair between bids that price every line and treat tax alike.
  const mixedTax = new Set(bids.map((b) => b.includes_tax)).size > 1;
  const lowestTotal = full.length > 1 && !mixedTax ? Math.min(...full.map((b) => b.total)) : null;
  const lowest = (id: string) => {
    const prices = bids.map((b) => b.prices[id]).filter((p): p is number => p !== undefined);
    return prices.length > 1 && !mixedTax ? Math.min(...prices) : null;
  };
  const gap = (amount: number, against: number) => {
    const diff = amount - against;
    return <span className={`cell-sub${diff > 0 ? " num-negative" : ""}`}>{diff === 0 ? "On budget" : `${money(Math.abs(diff))} ${diff > 0 ? "over" : "under"}`}</span>;
  };
  const row = (label: string, cell: (b: (typeof bids)[number]) => React.ReactNode) => (
    <tr><td>{label}</td><td className="num" />{bids.map((b) => <td key={b.id} className="num">{cell(b)}</td>)}</tr>
  );

  const actions = (
    <div className="btn-row">
      <button type="button" className="btn btn-secondary btn-sm" onClick={() => exportCsv(bid.name, data)}>Export to Excel</button>
      {close}
    </div>
  );
  return (
    <Card flush title="Compare bids" actions={actions}
      description={`Opened ${formatDateTime(data.opened_at)} by ${data.opened_by}.${data.no_bid.length ? ` No bid from ${data.no_bid.join(", ")}.` : ""}`}>
      {award && (
        <div className="padded">
          {award.status === "awarded"
            ? <Notice tone="success">Awarded to {award.vendor_name} for {money(award.amount)}{award.awarded_at && ` on ${formatDate(award.awarded_at)}`}.</Notice>
            : <Notice tone="info">The award to {award.vendor_name} for {money(award.amount)} {AWARD[award.status]}.
                {award.status === "in_review" && " You can follow it in Approvals."}</Notice>}
        </div>
      )}
      {mixedTax && <div className="padded"><Notice tone="info">Some prices include tax and some don't, so the lowest price isn't marked.</Notice></div>}
      <div className="table-wrap">
        <table className="table">
          <thead><tr><th>Budget line</th><th className="num">Budget</th>{bids.map((b) => <th key={b.id} className="num">{b.vendor_name}</th>)}</tr></thead>
          <tbody>
            {lines.map((l) => {
              const low = lowest(l.id);
              return (
                <tr key={l.id}>
                  <td>{l.label}</td>
                  <td className="num">{money(l.budget)}</td>
                  {bids.map((b) => {
                    const price = b.prices[l.id];
                    return (
                      <td key={b.id} className="num">
                        {!byLine ? <span className="cell-sub">In the total</span>
                          : price === undefined ? <span className="num-negative">Not priced</span>
                          : <>{money(price)}{price === low && <> <Badge tone="success">Lowest</Badge></>}</>}
                      </td>
                    );
                  })}
                </tr>
              );
            })}
            <tr className="budget-total">
              <td>Total</td>
              <td className="num">{money(budget)}</td>
              {bids.map((b) => (
                <td key={b.id} className="num">
                  {money(b.total)}{complete(b) && b.total === lowestTotal && <> <Badge tone="success">Lowest</Badge></>}
                  {complete(b) ? gap(b.total, budget) : <span className="cell-sub num-negative">Incomplete</span>}
                </td>
              ))}
            </tr>
            {row("Tax", (b) => (b.includes_tax ? "Included" : "Not included"))}
            {row("Earliest start", (b) => (b.start_date ? formatDate(`${b.start_date}T12:00:00`) : "—"))}
            {row("Exclusions", (b) => <span className="pre-line">{b.exclusions ?? "—"}</span>)}
            {row("Notes", (b) => <span className="pre-line">{b.notes ?? "—"}</span>)}
            {row("Files", (b) => (b.files.length === 0 ? "—" : b.files.map((f) => (
              <div key={f.id}><button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(f.id)}>{f.file_name}</button></div>
            ))))}
            {row("Submitted", (b) => <>{formatDateTime(b.submitted_at)}{b.version > 1 && <span className="cell-sub">Version {b.version}</span>}</>)}
            {canChoose && row("", (b) => (
              <button type="button" className="btn btn-secondary btn-sm" disabled={choosing !== null} onClick={() => setChoosing(b.id)}>Recommend award</button>
            ))}
          </tbody>
        </table>
      </div>
      {choosing && (
        <SidePanel open center onOpenChange={(next) => { if (!next) setChoosing(null); }}
          title={`Award to ${bids.find((b) => b.id === choosing)!.vendor_name}`}
          description="This goes for approval. Nobody is told until it is approved.">
          <AwardForm path={path} token={token} bid={bids.find((b) => b.id === choosing)!}
            lowest={Math.min(...bids.map((b) => b.total))} money={money} onCancel={() => setChoosing(null)} onDone={after} />
        </SidePanel>
      )}
      {open.isError && <div className="padded"><Notice>{getApiError(open.error)}</Notice></div>}
    </Card>
  );
}

type Bid = BidComparison["bids"][number];

/** Task 8.9: ask to award the package to one bid. It goes for approval. */
function AwardForm({ path, token, bid, lowest, money, onCancel, onDone }: {
  path: string; token: string; bid: Bid; lowest: number; money: (amount: number) => string;
  onCancel: () => void; onDone: () => Promise<void>;
}) {
  const [reason, setReason] = useState("");
  const [tell, setTell] = useState(true);
  const needsReason = bid.total > lowest;
  const send = useMutation({
    mutationFn: async () => {
      await api.post(`${path}/award`, { bid_id: bid.id, reason, notify_others: tell }, { headers: authHeaders(token) });
    },
    onSuccess: onDone,
  });
  return (
    <form className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); send.mutate(); }}>
      <fieldset className="stack" disabled={send.isPending}>
        <p>Award for <strong>{money(bid.total)}</strong>.</p>
        <label className="field">
          <span className="field-label">{needsReason ? "Why this bid? It is not the lowest." : "Reason (optional)"}</span>
          <textarea className="input textarea" rows={3} maxLength={5000} required={needsReason} value={reason}
            onChange={(e) => setReason(e.target.value)} />
        </label>
        <label className="check-inline">
          <input type="checkbox" checked={tell} onChange={(e) => setTell(e.target.checked)} />
          <span>When approved, tell the other bidders they were not selected (no names or prices)</span>
        </label>
        {send.isError && <Notice>{getApiError(send.error)}</Notice>}
        <div className="btn-row">
          <button type="button" className="btn btn-ghost" onClick={onCancel}>Cancel</button>
          <button type="submit" className="btn btn-primary" disabled={needsReason && !reason.trim()}>
            {send.isPending ? <><Spinner />Sending…</> : "Send for approval"}
          </button>
        </div>
      </fieldset>
    </form>
  );
}
