import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type TradeRow } from "../lib/api";
import { useTrades } from "../lib/queries";
import { Badge, Card, Field, Icon, Notice, PageHeader, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

/** Task 8.1: the trades vendors and bids are grouped by. */
export function TradesPage({ organization, token }: { organization: Organization; token: string }) {
  const trades = useTrades(token, organization.id);
  const [panel, setPanel] = useState<{ id: string | null } | null>(null);
  const [search, setSearch] = useState("");
  const trade = trades.data?.find((t) => t.id === panel?.id) ?? null;
  const shown = (trades.data ?? []).filter((t) => t.name.toLowerCase().includes(search.trim().toLowerCase()));

  return (
    <>
      <PageHeader title="Trades" description="What vendors do. Turn off starter trades you don't use, and add your own." />
      <Card flush title="Trades"
        actions={(
          <button type="button" className="btn btn-secondary" onClick={() => setPanel({ id: null })}>
            <Icon name="plus" size={16} />Add trade
          </button>
        )}>
        <div className="padded"><Field label="Find a trade" value={search} onChange={(e) => setSearch(e.target.value)} /></div>
        {trades.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
        {trades.isError && <div className="padded"><Notice>{getApiError(trades.error)}</Notice></div>}
        <ul className="team-list">
          {shown.map((t) => (
            <li key={t.id} className="team-row">
              <div className="person-text">
                <span className="cell-title">
                  <button type="button" className="row-link" onClick={() => setPanel({ id: t.id })}>{t.name}</button>
                  {t.is_own && <Badge tone="primary">Yours</Badge>}
                  {!t.is_active && <Badge>Off</Badge>}
                  {t.in_use && <Badge>In use</Badge>}
                </span>
              </div>
            </li>
          ))}
        </ul>
      </Card>
      <TradePanel key={panel?.id ?? (panel ? "new" : "closed")} open={panel !== null} trade={trade} organizationId={organization.id}
        token={token} onClose={() => setPanel(null)} />
    </>
  );
}

function TradePanel({ open, trade, organizationId, token, onClose }: {
  open: boolean; trade: TradeRow | null; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [name, setName] = useState(trade?.name ?? "");
  const [active, setActive] = useState(trade?.is_active ?? true);
  const done = () => { queryClient.invalidateQueries({ queryKey: ["trades", organizationId] }); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { name: name.trim(), is_active: active };
      if (trade) await api.patch(`/trades/${trade.id}`, body, { headers: authHeaders(token) });
      else await api.post("/trades", body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/trades/${trade!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;
  const starter = !!trade && !trade.is_own;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={trade ? trade.name : "New trade"}
      footer={(
        <>
          {trade?.is_own && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || trade.in_use}
              title={trade.in_use ? "A record uses this trade; turn it off instead" : undefined} onClick={() => remove.mutate()}>
              {remove.isPending ? "Deleting…" : "Delete trade"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="trade-form" className="btn btn-primary" disabled={busy || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : trade ? "Save trade" : "Add trade"}
          </button>
        </>
      )}>
      <form id="trade-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <Field label="Name" value={name} maxLength={100} required disabled={starter} autoFocus={!trade}
            onChange={(e) => setName(e.target.value)} />
          {starter && <p className="field-hint">A starter trade can't be renamed. To use another name, turn it off and add your own.</p>}
          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Active (can be chosen on vendors and bids)
          </label>
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}
