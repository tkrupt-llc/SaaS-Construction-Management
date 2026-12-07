import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, getApiError, type BidAddendum, type BidContent, type BidQuestion } from "../lib/api";
import { formatDateTime, formatMoney } from "../lib/format";
import { CenteredScreen, Detail, Field, Notice, Spinner } from "../components/ui";
import { confirmAction } from "../components/Confirm";

type BidFile = { id: string; file_name: string; file_size: number; addendum_number?: string | null };
type VendorBid = {
  organization_name: string; project_name: string; vendor_name: string; package_name: string;
  deadline: string; timezone: string; currency: string; pricing: "lines" | "total"; status: "open" | "closed" | "cancelled"; my_bid: BidContent | null;
  scope?: string; trade_name?: string | null; files?: BidFile[]; lines?: { id: string; label: string }[];
  addenda?: BidAddendum[]; questions?: BidQuestion[];
};

/** Tasks 8.4 and 8.6: what an invited vendor sees, without an account. */
export function VendorBidPage({ token }: { token: string }) {
  const queryClient = useQueryClient();
  const queryKey = ["vendor-bid", token];
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.post<VendorBid>("/vendor-bids/open", { token })).data,
    retry: false,
    refetchOnWindowFocus: false,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.post<{ url: string }>(`/vendor-bids/files/${id}`, { token })).data.url);
    },
  });
  const [editing, setEditing] = useState(false);
  const bid = query.data;
  if (query.isLoading) return <CenteredScreen><div className="inline-loading"><Spinner />Loading…</div></CenteredScreen>;
  if (!bid) {
    return <CenteredScreen><h1 className="screen-title">We couldn’t open this bid</h1><Notice>{getApiError(query.error)}</Notice></CenteredScreen>;
  }
  const due = new Date(bid.deadline).toLocaleString(undefined, {
    timeZone: bid.timezone, month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit", timeZoneName: "short",
  });
  const mine = bid.my_bid;
  return (
    <CenteredScreen>
      <div className="vendor-bid stack">
        <div>
          <h1 className="screen-title">{bid.package_name}</h1>
          <p className="screen-subtitle">{bid.organization_name} · {bid.project_name}</p>
        </div>
        {bid.status === "closed" && <Notice tone="info">The deadline for this bid has passed. Contact {bid.organization_name} with any questions.</Notice>}
        {bid.status === "cancelled" && <Notice tone="info">{bid.organization_name} cancelled this bid. You do not need to do anything.</Notice>}
        {bid.status === "open" && (
          <>
            <dl className="details">
              <Detail label="Invited" value={bid.vendor_name} />
              <Detail label="Bids due" value={due} />
              {bid.trade_name && <Detail label="Trade" value={bid.trade_name} />}
              <Detail label="Scope of work" value={<span className="pre-line">{bid.scope}</span>} />
            </dl>
            <h3>Files</h3>
            {bid.files?.length === 0 && <p className="field-hint">No files.</p>}
            <ul className="team-list">
              {bid.files?.map((f) => (
                <li key={f.id} className="team-row">
                  <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(f.id)}>{f.file_name}</button>
                  <span className="cell-sub">{f.addendum_number && `${f.addendum_number} · `}{Math.max(1, Math.round(f.file_size / 1024))} KB</span>
                </li>
              ))}
            </ul>
            {open.isError && <Notice>{getApiError(open.error)}</Notice>}
            {(bid.addenda?.length ?? 0) > 0 && (
              <>
                <h3>Addenda</h3>
                <Notice tone="info">Take these changes into account in your bid.</Notice>
                <ul className="team-list">
                  {bid.addenda?.map((a) => (
                    <li key={a.id} className="question">
                      <span className="cell-title">{a.number}: {a.title}</span>
                      <span className="cell-sub">Issued {formatDateTime(a.issued_at)}</span>
                      {a.description && <p className="pre-line">{a.description}</p>}
                    </li>
                  ))}
                </ul>
              </>
            )}
            <Questions bid={bid} token={token} onDone={(updated) => queryClient.setQueryData(queryKey, updated)} />
          </>
        )}
        {mine && !editing && (
          <div className="stack bid-section">
            <h3>Your bid</h3>
            <Notice tone="success">Received {formatDateTime(mine.submitted_at)}{mine.version > 1 && ` (version ${mine.version})`}.
              {bid.status === "open" && " It stays sealed until the deadline, and you can replace it until then."}</Notice>
            <dl className="details">
              <Detail label="Total" value={`${formatMoney(mine.total, bid.currency)} ${mine.includes_tax ? "including tax" : "without tax"}`} />
              {mine.files.length > 0 && <Detail label="Files" value={mine.files.map((f) => f.file_name).join(", ")} />}
            </dl>
            {bid.status === "open" && (
              <div className="btn-row"><button type="button" className="btn btn-secondary" onClick={() => setEditing(true)}>Replace your bid</button></div>
            )}
          </div>
        )}
        {bid.status === "open" && (!mine || editing) && (
          <BidForm bid={bid} token={token} onCancel={mine ? () => setEditing(false) : undefined}
            onDone={(updated) => { queryClient.setQueryData(queryKey, updated); setEditing(false); }} />
        )}
      </div>
    </CenteredScreen>
  );
}

function BidForm({ bid, token, onCancel, onDone }: {
  bid: VendorBid; token: string; onCancel?: () => void; onDone: (updated: VendorBid) => void;
}) {
  const mine = bid.my_bid;
  const lines = bid.lines ?? [];
  const [prices, setPrices] = useState<Record<string, string>>(() =>
    Object.fromEntries(Object.entries(mine?.prices ?? {}).map(([id, amount]) => [id, String(amount)])));
  const [tax, setTax] = useState<boolean | null>(mine ? mine.includes_tax : null);
  const [start, setStart] = useState(mine?.start_date ?? "");
  const [exclusions, setExclusions] = useState(mine?.exclusions ?? "");
  const [notes, setNotes] = useState(mine?.notes ?? "");
  const [kept, setKept] = useState<BidFile[]>(mine?.files ?? []);
  const [files, setFiles] = useState<File[]>([]);
  const byLine = bid.pricing === "lines";
  const [lump, setLump] = useState(mine && !byLine ? String(mine.total) : "");
  const filled = byLine ? lines.filter((l) => (prices[l.id] ?? "") !== "") : [];
  const total = byLine ? filled.reduce((sum, l) => sum + Number(prices[l.id]), 0) : Number(lump);
  const submit = useMutation({
    mutationFn: async () => {
      const form = new FormData();
      form.append("token", token);
      form.append("bid", JSON.stringify({
        prices: filled.map((l) => ({ line_id: l.id, amount: prices[l.id] })), total: byLine ? null : lump, includes_tax: tax, start_date: start || null,
        exclusions, notes, keep_file_ids: kept.map((f) => f.id),
      }));
      files.forEach((f) => form.append("files", f));
      return (await api.post<VendorBid>("/vendor-bids/submit", form)).data;
    },
    onSuccess: onDone,
  });
  const send = async () => {
    const unpriced = byLine ? lines.length - filled.length : 0;
    const warning = unpriced ? `${unpriced} line${unpriced === 1 ? " has" : "s have"} no price. ` : "";
    if (await confirmAction(`Submit your bid of ${formatMoney(total, bid.currency)}?`, { detail: warning || undefined, confirm: "Submit bid" })) submit.mutate();
  };

  return (
    <form className="stack bid-section" onSubmit={(event: FormEvent) => { event.preventDefault(); send(); }}>
      <fieldset className="stack" disabled={submit.isPending}>
        <h3>{mine ? "Replace your bid" : "Your bid"}</h3>
        {byLine ? <p className="field-hint">Prices in {bid.currency}. Leave a line empty if you are not pricing it.</p>
          : <>
            <p className="field-hint">Give one total in {bid.currency} for all of this work:</p>
            <ul className="field-hint">{lines.map((l) => <li key={l.id}>{l.label}</li>)}</ul>
            <Field label="Total" type="number" min="0" step="0.01" max="9999999999999" required value={lump} onChange={(e) => setLump(e.target.value)} />
          </>}
        {byLine && lines.map((l) => (
          <label key={l.id} className="vendor-price">
            <span>{l.label}</span>
            <input className="input" type="number" min="0" step="0.01" max="9999999999999" value={prices[l.id] ?? ""}
              onChange={(e) => setPrices({ ...prices, [l.id]: e.target.value })} />
          </label>
        ))}
        {byLine && <p className="field-hint">Total: <strong>{formatMoney(total, bid.currency)}</strong></p>}
        <div className="field" role="radiogroup" aria-label="Do these prices include tax?">
          <span className="field-label">Do these prices include tax?</span>
          <span className="btn-row">
            {([[true, "Yes"], [false, "No"]] as const).map(([value, label]) => (
              <label key={label} className="check-inline">
                <input type="radio" name="tax" required checked={tax === value} onChange={() => setTax(value)} />{label}
              </label>
            ))}
          </span>
        </div>
        <Field label="Earliest start date (optional)" type="date" value={start} onChange={(e) => setStart(e.target.value)} />
        <label className="field">
          <span className="field-label">Exclusions (optional)</span>
          <textarea className="input textarea" rows={3} maxLength={10000} value={exclusions} placeholder="What your prices do not cover"
            onChange={(e) => setExclusions(e.target.value)} />
        </label>
        <label className="field">
          <span className="field-label">Notes (optional)</span>
          <textarea className="input textarea" rows={3} maxLength={10000} value={notes} onChange={(e) => setNotes(e.target.value)} />
        </label>
        <ul className="team-list">
          {kept.map((f) => (
            <li key={f.id} className="team-row"><span>{f.file_name}</span>
              <button type="button" className="btn btn-danger-ghost btn-sm" onClick={() => setKept(kept.filter((x) => x.id !== f.id))}>Remove</button></li>
          ))}
          {files.map((f, n) => (
            <li key={`${f.name}-${n}`} className="team-row"><span>{f.name}</span>
              <button type="button" className="btn btn-danger-ghost btn-sm" onClick={() => setFiles(files.filter((x) => x !== f))}>Remove</button></li>
          ))}
        </ul>
        <Field label="Add files (optional)" type="file" multiple accept=".pdf,.png,.jpg,.jpeg,.xlsx" hint="PDF, PNG, JPEG or Excel, up to 25 MB each, 5 at a time"
          onChange={(e) => { setFiles([...files, ...Array.from(e.target.files ?? [])].slice(0, 5)); e.target.value = ""; }} />
        {submit.isError && <Notice>{getApiError(submit.error)}</Notice>}
        <div className="btn-row">
          {onCancel && <button type="button" className="btn btn-ghost" onClick={onCancel}>Cancel</button>}
          <button type="submit" className="btn btn-primary" disabled={(byLine ? filled.length === 0 : lump === "") || tax === null}>
            {submit.isPending ? <><Spinner />Submitting…</> : mine ? "Submit new bid" : "Submit bid"}
          </button>
        </div>
      </fieldset>
    </form>
  );
}

/** Questions to the team. Answers go to every invited vendor, without the asker's name. */
function Questions({ bid, token, onDone }: { bid: VendorBid; token: string; onDone: (updated: VendorBid) => void }) {
  const [text, setText] = useState("");
  const ask = useMutation({
    mutationFn: async () => (await api.post<VendorBid>("/vendor-bids/questions", { token, question: text.trim() })).data,
    onSuccess: (updated) => { setText(""); onDone(updated); },
  });
  const questions = bid.questions ?? [];
  return (
    <div className="stack bid-section">
      <h3>Questions</h3>
      <p className="field-hint">Ask {bid.organization_name} about this bid. Answers are shared with every invited vendor, without your name.</p>
      {questions.length > 0 && (
        <ul className="team-list">
          {questions.map((q) => (
            <li key={q.id} className="question">
              <p className="pre-line"><strong>Q:</strong> {q.question}</p>
              {q.answer ? <p className="pre-line"><strong>A:</strong> {q.answer}</p>
                : <span className="cell-sub">Your question · waiting for an answer</span>}
            </li>
          ))}
        </ul>
      )}
      <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); ask.mutate(); }}>
        <label className="field">
          <span className="field-label">Your question</span>
          <textarea className="input textarea" rows={3} maxLength={5000} value={text} onChange={(e) => setText(e.target.value)} />
        </label>
        {ask.isError && <Notice>{getApiError(ask.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-secondary" disabled={ask.isPending || !text.trim()}>
            {ask.isPending ? <><Spinner />Sending…</> : "Send question"}
          </button>
        </div>
      </form>
    </div>
  );
}
