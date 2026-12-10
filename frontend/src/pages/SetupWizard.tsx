import { useState, type ReactNode } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type CompanyType, type Organization } from "../lib/api";
import { currencyOptions } from "../lib/format";
import { useCostCodes, usePendingInvitations, useProjects, useRoles, useVendors } from "../lib/queries";
import { BrandMark, Field, Icon, Notice, SelectField, Spinner } from "../components/ui";
import { COST_CODE_IMPORT, ImportPanel, VENDOR_IMPORT } from "../components/ImportPanel";
import { InvitePanel } from "./TeamPage";
import { NewProjectPanel } from "./ProjectsPage";

export const COMPANY_TYPES: { value: CompanyType; label: string; hint: string }[] = [
  { value: "developer", label: "Developer", hint: "We find land or buildings and hire contractors to build." },
  { value: "contractor", label: "General contractor", hint: "We build projects for owners and developers." },
  { value: "both", label: "Both", hint: "We develop our own projects and build." },
];

type Step = "company" | "cost_codes" | "vendors" | "team" | "project";

/** First login of whoever runs the organization: five short steps, all optional. */
export function SetupWizard({ organization, token, can }: {
  organization: Organization; token: string; can: (permission: string) => boolean;
}) {
  const queryClient = useQueryClient();
  const steps = (["company", can("cost_codes.manage") && "cost_codes", can("vendors.manage") && "vendors",
    can("members.invite") && "team", can("projects.create") && "project"] as (Step | false)[]).filter((s): s is Step => Boolean(s));
  const [at, setAt] = useState(0);
  const [panel, setPanel] = useState<Step | null>(null);
  const [type, setType] = useState<CompanyType>(organization.company_type);
  const [legalName, setLegalName] = useState(organization.legal_name ?? "");
  const [currency, setCurrency] = useState(organization.currency);
  const step = steps[at];
  const last = at === steps.length - 1;

  const codes = useCostCodes(token, organization.id, step === "cost_codes").data;
  const vendors = useVendors(token, organization.id).data;
  const invitations = usePendingInvitations(token, organization.id, step === "team").data;
  const roles = useRoles(token, organization.id, step === "team").data ?? [];
  const projects = useProjects(token, organization.id, {}, step === "project").data;

  const patch = async (changes: Record<string, unknown>) =>
    (await api.patch<Organization>("/organizations/me", changes, { headers: authHeaders(token) })).data;
  const saveCompany = useMutation({
    mutationFn: () => {
      const changes: Record<string, unknown> = {};
      if (type !== organization.company_type) changes.company_type = type;
      if (legalName.trim() !== (organization.legal_name ?? "")) changes.legal_name = legalName.trim() || null;
      if (currency !== organization.currency) changes.currency = currency;
      return Object.keys(changes).length ? patch(changes) : Promise.resolve(organization);
    },
    onSuccess: (data) => {
      queryClient.setQueriesData({ queryKey: ["organization"] }, data);
      for (const key of ["cost-codes", "project-types"]) queryClient.invalidateQueries({ queryKey: [key, organization.id] });
      setAt(1);
    },
  });
  const finish = useMutation({
    mutationFn: () => patch({ setup_done: true }),
    onSuccess: (data) => queryClient.setQueriesData({ queryKey: ["organization"] }, data),
  });
  const next = () => (last ? finish.mutate() : setAt(at + 1));
  const busy = saveCompany.isPending || finish.isPending;
  const close = () => setPanel(null);

  const add = (target: Step, label: string) => (
    <button type="button" className="btn btn-secondary" onClick={() => setPanel(target)}><Icon name="plus" size={16} />{label}</button>
  );
  const tally = (count: number | undefined, noun: string) => (count
    ? <Notice tone="success">{`${count} ${noun}${count === 1 ? "" : "s"} added.`}</Notice> : null);

  const body: Record<Step, { title: string; text: string; content: ReactNode }> = {
    company: {
      title: `Welcome to ${organization.name}`,
      text: "Let’s set up your workspace. It takes about five minutes, and you can change most of it later.",
      content: (
        <>
          <div>
            <span className="field-label" id="setup-type">What does your company do?</span>
            <div className="setup-types" role="radiogroup" aria-labelledby="setup-type">
              {COMPANY_TYPES.map((t) => (
                <button key={t.value} type="button" role="radio" aria-checked={type === t.value}
                  className={`choice${type === t.value ? " selected" : ""}`} onClick={() => setType(t.value)}>
                  <span className="choice-text"><span className="choice-title">{t.label}</span><span className="choice-meta">{t.hint}</span></span>
                  {type === t.value && <Icon name="check" size={16} />}
                </button>
              ))}
            </div>
          </div>
          <Field label="Legal company name" value={legalName} maxLength={255} placeholder={`${organization.name} LLC`}
            onChange={(e) => setLegalName(e.target.value)} hint="Used on contracts." />
          <SelectField label="Currency" value={currency} onChange={(e) => setCurrency(e.target.value)}
            hint="It can’t change once you have budgets or contracts.">
            {currencyOptions(currency).map((c) => <option key={c.code} value={c.code}>{c.label}</option>)}
          </SelectField>
        </>
      ),
    },
    cost_codes: {
      title: "Cost codes",
      text: "Cost codes sort your spending, so a budget shows where the money goes. We gave you a starter list: keep it, or import your own.",
      content: (
        <>
          <ul className="setup-codes">
            {codes?.map((c) => <li key={c.id}><span className="code-num">{c.code}</span>{c.name}</li>) ?? <li><Spinner />Loading…</li>}
          </ul>
          <div>{add("cost_codes", "Import from a spreadsheet")}</div>
        </>
      ),
    },
    vendors: {
      title: "Vendors",
      text: "Bring in the subcontractors and suppliers you work with, so you can invite them to bid. You can also add them one by one later.",
      content: <>{tally(vendors?.length, "vendor")}<div>{add("vendors", "Import from a spreadsheet")}</div></>,
    },
    team: {
      title: "Your team",
      text: "Invite the people you work with. Each role decides what they can see and do.",
      content: (
        <>
          {invitations && invitations.length > 0 && (
            <ul className="setup-codes">{invitations.map((i) => <li key={i.id}><Icon name="mail" size={14} />{i.email}</li>)}</ul>
          )}
          <div>{add("team", "Invite someone")}</div>
        </>
      ),
    },
    project: {
      title: "Your first project",
      text: "Add a project you are working on. Budgets, bids, contracts and payments all live inside it.",
      content: <>{tally(projects?.length, "project")}<div>{add("project", "Add a project")}</div></>,
    },
  };
  const shown = body[step];
  const error = saveCompany.error ?? finish.error;

  return (
    <div className="centered-screen">
      <div className="centered-container setup">
        <div className="centered-brand"><BrandMark /></div>
        <div className="centered-card">
          <div className="setup-progress" role="img" aria-label={`Step ${at + 1} of ${steps.length}`}>
            {steps.map((s, i) => <span key={s} className={i <= at ? "on" : ""} />)}
          </div>
          <h1 className="screen-title">{shown.title}</h1>
          <p className="screen-subtitle">{shown.text}</p>
          <div className="stack setup-body">
            {shown.content}
            {error && <Notice>{getApiError(error)}</Notice>}
          </div>
          <div className="screen-actions">
            {at > 0 && <button type="button" className="btn btn-ghost" onClick={() => setAt(at - 1)} disabled={busy}>Back</button>}
            <span className="grid-spacer" />
            {!last && <button type="button" className="btn btn-ghost" onClick={() => finish.mutate()} disabled={busy}>Finish later</button>}
            <button type="button" className="btn btn-primary" disabled={busy}
              onClick={() => (step === "company" && steps.length > 1 ? saveCompany.mutate() : next())}>
              {busy ? <><Spinner />Saving…</> : last ? "Go to my workspace" : "Continue"}
            </button>
          </div>
        </div>
      </div>

      {panel === "cost_codes" && <ImportPanel open kind={COST_CODE_IMPORT} organizationId={organization.id} token={token} onClose={close} />}
      {panel === "vendors" && <ImportPanel open kind={VENDOR_IMPORT} organizationId={organization.id} token={token} onClose={close} />}
      {panel === "team" && <InvitePanel open organizationId={organization.id} token={token} roles={roles}
        myPermissions={organization.membership.permissions} onClose={close} />}
      {panel === "project" && <NewProjectPanel open organization={organization} token={token} onClose={close} onCreated={close} />}
    </div>
  );
}
