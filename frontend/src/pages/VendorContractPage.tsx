import { useMutation, useQuery } from "@tanstack/react-query";
import { api, getApiError, type ContractType } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { CenteredScreen, Detail, Notice, Spinner } from "../components/ui";

type LinkFile = { id: string; file_name: string; file_size: number };
type VendorContract = {
  organization_name: string; project_name: string; timezone: string;
  contract_number: string; contract_type: ContractType; title: string; scope: string | null; vendor_name: string;
  currency: string; amount: number; original_amount: number; retention_rate: number | null; payment_terms_days: number | null;
  warranty_months: number | null; delay_penalty_per_day: number | null;
  start_date: string | null; end_date: string | null; signed_at: string | null;
  lines: { line_id: string; label: string; amount: number }[];
  files: LinkFile[]; package_files: LinkFile[];
  change_orders: { code: string; title: string; description: string | null; amount: number; decided_at: string | null }[];
};

const TYPE: Record<ContractType, string> = { subcontract: "Subcontract", purchase_order: "Purchase order" };
const day = (iso: string | null) => (iso ? formatDate(`${iso.slice(0, 10)}T12:00:00`) : "—");

/** Phase 9, task 1: what the vendor sees of a signed contract, without an account. */
export function VendorContractPage({ token }: { token: string }) {
  const query = useQuery({
    queryKey: ["vendor-contract", token],
    queryFn: async () => (await api.post<VendorContract>("/vendor-contracts/open", { token })).data,
    retry: false,
    refetchOnWindowFocus: false,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.post<{ url: string }>(`/vendor-contracts/files/${id}`, { token })).data.url);
    },
  });
  const c = query.data;
  if (query.isLoading) return <CenteredScreen><div className="inline-loading"><Spinner />Loading…</div></CenteredScreen>;
  if (!c) {
    return <CenteredScreen><h1 className="screen-title">We couldn’t open this contract</h1><Notice>{getApiError(query.error)}</Notice></CenteredScreen>;
  }
  const money = (n: number) => formatMoney(n, c.currency);
  const files = (list: LinkFile[]) => (
    <ul className="team-list">
      {list.map((f) => (
        <li key={f.id} className="team-row">
          <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(f.id)}>{f.file_name}</button>
          <span className="cell-sub">{Math.max(1, Math.round(f.file_size / 1024))} KB</span>
        </li>
      ))}
    </ul>
  );

  return (
    <CenteredScreen>
      <div className="vendor-bid stack">
        <div>
          <h1 className="screen-title">{c.contract_number} · {c.title}</h1>
          <p className="screen-subtitle">{c.organization_name} · {c.project_name}</p>
        </div>
        <Notice tone="success">Signed {day(c.signed_at)}. This page is personal to {c.vendor_name}; please do not forward the link.</Notice>
        <dl className="details">
          <Detail label="Type" value={TYPE[c.contract_type]} />
          <Detail label="Amount" value={c.amount !== c.original_amount
            ? <>{money(c.amount)} <span className="cell-sub">original {money(c.original_amount)}, changes {money(c.amount - c.original_amount)}</span></>
            : money(c.amount)} />
          {c.retention_rate !== null && <Detail label="Retention" value={`${c.retention_rate}% held from each payment`} />}
          {c.payment_terms_days !== null && <Detail label="Payment terms" value={`${c.payment_terms_days} days`} />}
          {c.warranty_months !== null && <Detail label="Warranty" value={`${c.warranty_months} months`} />}
          {!!c.delay_penalty_per_day && <Detail label="Delay penalty" value={`${money(c.delay_penalty_per_day)} per day`} />}
          <Detail label="Dates" value={`${day(c.start_date)} to ${day(c.end_date)}`} />
          {c.scope && <Detail label="Scope of work" value={<span className="pre-line">{c.scope}</span>} />}
        </dl>

        <h3>What you are paid for</h3>
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Line</th><th className="num">Amount</th></tr></thead>
            <tbody>
              {c.lines.map((l) => <tr key={l.line_id}><td>{l.label}</td><td className="num">{money(l.amount)}</td></tr>)}
              <tr className="budget-total"><td>Total</td><td className="num">{money(c.lines.reduce((s, l) => s + l.amount, 0))}</td></tr>
            </tbody>
          </table>
        </div>

        {c.change_orders.length > 0 && (
          <>
            <h3>Approved changes</h3>
            <ul className="team-list">
              {c.change_orders.map((co) => (
                <li key={co.code} className="question">
                  <span className="cell-title">{co.code}: {co.title} · {co.amount > 0 ? "+" : ""}{money(co.amount)}</span>
                  <span className="cell-sub">Approved {day(co.decided_at)}</span>
                  {co.description && <p className="pre-line">{co.description}</p>}
                </li>
              ))}
            </ul>
          </>
        )}

        <h3>Signed contract</h3>
        {c.files.length === 0 ? <p className="field-hint">No files.</p> : files(c.files)}
        {c.package_files.length > 0 && <><h3>Drawings and bid files</h3>{files(c.package_files)}</>}
        {open.isError && <Notice>{getApiError(open.error)}</Notice>}
        <p className="field-hint">Invoices and payments will show here too. Questions? Contact {c.organization_name}.</p>
      </div>
    </CenteredScreen>
  );
}
