import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ContractType, type Organization } from "../lib/api";
import { formatDate } from "../lib/format";
import { Card, EmptyState, Field, Notice, PageHeader, SelectField, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { CONTRACT_TYPE } from "./ProjectContractsTab";
import { confirmAction } from "../components/Confirm";

export type ContractTemplate = { id: string; contract_type: ContractType; name: string; file_name: string; file_size: number; created_at: string };

export function useContractTemplates(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["contract-templates", organizationId],
    queryFn: async () => (await api.get<ContractTemplate[]>("/contract-templates", { headers: authHeaders(token) })).data,
  });
}

/** Opens a template's file; a link valid for a minute. */
export function useOpenTemplate(token: string) {
  return useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.get<{ url: string }>(`/contract-templates/${id}/link`, { headers: authHeaders(token) })).data.url);
    },
  });
}

type TemplateTab = "contracts";

/** The company's templates, a tab per type. Contracts first; other types join as they are built. */
export function TemplatesPage({ organization, token }: { organization: Organization; token: string }) {
  const [tab, setTab] = useState<TemplateTab>("contracts");
  return (
    <>
      <PageHeader title="Templates" description="Documents and starting points the company reuses." />
      <div className="tabs" role="tablist" aria-label="Templates">
        <button type="button" role="tab" aria-selected={tab === "contracts"} className={`tab${tab === "contracts" ? " active" : ""}`}
          onClick={() => setTab("contracts")}>Contracts</button>
      </div>
      {tab === "contracts" && <ContractTemplates organization={organization} token={token} />}
    </>
  );
}

function ContractTemplates({ organization, token }: { organization: Organization; token: string }) {
  const query = useContractTemplates(token, organization.id);
  const queryClient = useQueryClient();
  const refresh = () => queryClient.invalidateQueries({ queryKey: ["contract-templates", organization.id] });
  const [name, setName] = useState("");
  const [kind, setKind] = useState<ContractType>("subcontract");
  const [file, setFile] = useState<File | null>(null);
  const [inputKey, setInputKey] = useState(0);
  const [help, setHelp] = useState(false);
  const add = useMutation({
    mutationFn: async () => {
      const form = new FormData();
      form.append("name", name);
      form.append("contract_type", kind);
      if (file) form.append("file", file);
      await api.post("/contract-templates", form, { headers: authHeaders(token) });
    },
    onSuccess: () => { setName(""); setFile(null); setInputKey((k) => k + 1); void refresh(); },
  });
  const remove = useMutation({
    mutationFn: async (id: string) => { await api.delete(`/contract-templates/${id}`, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const open = useOpenTemplate(token);
  function submit(event: FormEvent) {
    event.preventDefault();
    add.mutate();
  }
  const rows = query.data ?? [];
  const error = remove.error ?? open.error;

  return (
    <div className="stack-lg">
      <Card flush title="Contract templates"
        description="Your own subcontract and purchase order documents. A contract offers the templates of its type to download, fill in and sign.">
        {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
        {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
        {query.isSuccess && rows.length === 0 && <EmptyState title="No templates yet" description="Add your subcontract or purchase order document below." />}
        {rows.length > 0 && (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Template</th><th>Type</th><th>Added</th><th /></tr></thead>
              <tbody>
                {rows.map((t) => (
                  <tr key={t.id}>
                    <td>
                      <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(t.id)}>{t.name}</button>
                      <span className="cell-sub">{t.file_name} · {Math.max(1, Math.round(t.file_size / 1024))} KB</span>
                    </td>
                    <td>{CONTRACT_TYPE[t.contract_type]}</td>
                    <td>{formatDate(t.created_at)}</td>
                    <td className="num">
                      <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
                        onClick={async () => { if (await confirmAction(`Remove ${t.name}?`, { confirm: "Remove", danger: true })) remove.mutate(t.id); }}>Remove</button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {error && <div className="padded"><Notice>{getApiError(error)}</Notice></div>}
      </Card>
      <Starters organization={organization} token={token} have={rows} />
      <Placeholders token={token} open={help} onOpenChange={setHelp} />
      <form onSubmit={submit}>
        <Card title="Add a template" footer={(
          <>
            <div className="card-footer-status">
              {add.isError
                ? <span className="text-danger">{getApiError(add.error)}</span>
                : <button type="button" className="row-link" onClick={() => setHelp(true)}>How to fill in your own Word template</button>}
            </div>
            <button type="submit" className="btn btn-primary" disabled={!file || !name.trim() || add.isPending}>
              {add.isPending ? <><Spinner />Uploading…</> : "Add template"}
            </button>
          </>
        )}>
          <div className="form-grid">
            <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={200} required
              placeholder="Standard subcontract" />
            <SelectField label="For" value={kind} onChange={(e) => setKind(e.target.value as ContractType)}>
              <option value="subcontract">Subcontracts</option>
              <option value="purchase_order">Purchase orders</option>
            </SelectField>
            <Field key={inputKey} label="File" type="file" accept=".docx,.pdf" required
              hint="Word (.docx) or PDF, up to 25 MB." onChange={(e) => setFile(e.target.files?.[0] ?? null)} />
          </div>
        </Card>
      </form>
    </div>
  );
}

/** What a Word template can contain; each is filled in from the contract. */
function Placeholders({ token, open, onOpenChange }: { token: string; open: boolean; onOpenChange: (open: boolean) => void }) {
  const query = useQuery({
    queryKey: ["contract-placeholders"],
    queryFn: async () => (await api.get<{ name: string; description: string }[]>("/contract-templates/placeholders",
      { headers: authHeaders(token) })).data,
    staleTime: Infinity,
    enabled: open,
  });
  return (
    <SidePanel open={open} onOpenChange={onOpenChange} title="Filling in Word templates"
      description="Type these in your Word document, with the double braces. On a contract, Download filled in puts the contract's details in their place. The starter templates already have them. PDF templates download as they are.">
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {query.data && (
        <dl className="details">
          {query.data.map((p) => <div key={p.name} className="details-row"><dt className="mono">{`{{${p.name}}}`}</dt><dd>{p.description}</dd></div>)}
        </dl>
      )}
    </SidePanel>
  );
}

/** Plain starter documents with the blanks in place, like Autodesk's sample per type. */
function Starters({ organization, token, have }: { organization: Organization; token: string; have: ContractTemplate[] }) {
  const queryClient = useQueryClient();
  const query = useQuery({
    queryKey: ["contract-starters"],
    queryFn: async () => (await api.get<{ contract_type: ContractType; name: string }[]>("/contract-templates/starters",
      { headers: authHeaders(token) })).data,
    staleTime: Infinity,
  });
  const add = useMutation({
    mutationFn: async (kind: ContractType) => { await api.post(`/contract-templates/starters/${kind}`, null, { headers: authHeaders(token) }); },
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ["contract-templates", organization.id] }),
  });
  const download = useMutation({
    mutationFn: async (s: { contract_type: ContractType; name: string }) => {
      const response = await api.get<Blob>(`/contract-templates/starters/${s.contract_type}`, { headers: authHeaders(token), responseType: "blob" });
      const url = URL.createObjectURL(response.data);
      const link = document.createElement("a");
      link.href = url;
      link.download = `${s.name}.docx`;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 10_000);
    },
  });
  const error = add.error ?? download.error;
  return (
    <Card title="Starter templates"
      description="Plain Word documents with the blanks already in place. Have your lawyer review and adapt one before you use it: it's a starting point, not legal advice.">
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      <ul className="team-list">
        {(query.data ?? []).map((s) => {
          const added = have.some((t) => t.contract_type === s.contract_type && t.name.toLowerCase() === s.name.toLowerCase());
          return (
            <li key={s.contract_type} className="team-row">
              <div className="person-text">
                <span className="cell-title">{s.name}</span>
                <span className="cell-sub">For {CONTRACT_TYPE[s.contract_type].toLowerCase()}s</span>
              </div>
              <div className="btn-row">
                <button type="button" className="btn btn-secondary btn-sm" disabled={download.isPending} onClick={() => download.mutate(s)}>Download</button>
                <button type="button" className="btn btn-primary btn-sm" disabled={added || add.isPending} onClick={() => add.mutate(s.contract_type)}>
                  {added ? "Added" : "Add to my templates"}
                </button>
              </div>
            </li>
          );
        })}
      </ul>
      {error && <Notice>{getApiError(error)}</Notice>}
    </Card>
  );
}
