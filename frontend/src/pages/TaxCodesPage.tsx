import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type TaxCodeRow } from "../lib/api";
import { useTaxCodes } from "../lib/queries";
import { Badge, Card, Field, Icon, Notice, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

/** The company's tax codes (Task 7.3), on the Organization page. */
export function TaxCodesCard({ organization, token }: { organization: Organization; token: string }) {
  const codes = useTaxCodes(token, organization.id);
  const [panel, setPanel] = useState<{ id: string | null } | null>(null);
  const code = codes.data?.find((c) => c.id === panel?.id) ?? null;

  return (
    <>
      <Card title="Tax codes" flush description="The tax rates your company uses. A project uses the company default unless it picks another code."
        actions={(
          <button type="button" className="btn btn-secondary" onClick={() => setPanel({ id: null })}>
            <Icon name="plus" size={16} />Add code
          </button>
        )}>
        {codes.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
        {codes.isError && <div className="padded"><Notice>{getApiError(codes.error)}</Notice></div>}
        <ul className="team-list">
          {codes.data?.map((c) => (
            <li key={c.id} className="team-row">
              <div className="person-text">
                <span className="cell-title">
                  <button type="button" className="row-link" onClick={() => setPanel({ id: c.id })}>{c.name}</button>
                  {c.is_default && <Badge tone="primary">Default</Badge>}
                  {!c.is_active && <Badge>Off</Badge>}
                  {c.in_use && <Badge>In use</Badge>}
                </span>
              </div>
              <span className="team-roles">{formatRate(c.rate)}</span>
            </li>
          ))}
        </ul>
      </Card>
      <CodePanel key={panel?.id ?? "new"} open={panel !== null} code={code} organizationId={organization.id} token={token}
        onClose={() => setPanel(null)} />
    </>
  );
}

/** 8.25 as "8.25%", 8.875 as "8.875%". */
export function formatRate(rate: number) {
  return `${rate}%`;
}

function CodePanel({ open, code, organizationId, token, onClose }: {
  open: boolean; code: TaxCodeRow | null; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [name, setName] = useState(code?.name ?? "");
  const [rate, setRate] = useState(code ? String(code.rate) : "");
  const [active, setActive] = useState(code?.is_active ?? true);
  const [isDefault, setIsDefault] = useState(code?.is_default ?? false);
  const done = () => { queryClient.invalidateQueries({ queryKey: ["tax-codes", organizationId] }); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { name: name.trim(), rate: Number(rate), is_active: active, is_default: isDefault };
      if (code) await api.patch(`/tax-codes/${code.id}`, body, { headers: authHeaders(token) });
      else await api.post("/tax-codes", body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/tax-codes/${code!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;
  const locked = code?.is_default ? "This is the company default" : code?.in_use ? "A project uses this code" : undefined;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={code ? code.name : "New tax code"}
      footer={(
        <>
          {code && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || !!locked} title={locked}
              onClick={() => remove.mutate()}>
              {remove.isPending ? "Deleting…" : "Delete code"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="tax-code-form" className="btn btn-primary" disabled={busy || !name.trim() || rate === ""}>
            {save.isPending ? <><Spinner />Saving…</> : code ? "Save code" : "Add code"}
          </button>
        </>
      )}>
      <form id="tax-code-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <div className="form-grid">
            <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={100} required
              autoFocus={!code} placeholder="Austin" />
            <Field label="Rate (%)" type="number" inputMode="decimal" min={0} max={100} step={0.001} value={rate}
              onChange={(e) => setRate(e.target.value)} required placeholder="8.25" />
          </div>
          <label className="check-inline">
            <input type="checkbox" checked={active} disabled={!!locked} title={locked}
              onChange={(e) => { setActive(e.target.checked); if (!e.target.checked) setIsDefault(false); }} />
            Active (can be chosen on new records)
          </label>
          <label className="check-inline">
            <input type="checkbox" checked={isDefault} disabled={code?.is_default || !active}
              onChange={(e) => setIsDefault(e.target.checked)} />
            Company default
          </label>
          {code?.is_default && <p className="field-hint">To change the default, open another code and tick Company default.</p>}
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}
