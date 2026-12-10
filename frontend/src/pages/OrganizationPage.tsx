import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ContractSigner, type Organization } from "../lib/api";
import { MONTHS, currencyOptions, formatDate, normalizeSlugInput, timezoneOptions } from "../lib/format";
import { useHolidays } from "../lib/queries";
import { Card, Field, Notice, PageHeader, SelectField, Spinner } from "../components/ui";
import { COMPANY_TYPES } from "./SetupWizard";
import { SettingsForm } from "../components/SettingsForm";
import { SECURITY_MODULES } from "./SecurityPage";
import { APPROVAL_MODULES } from "./ApprovalRulesPage";
import { TaxCodesCard } from "./TaxCodesPage";
import { EmailSettingsCard } from "./EmailSettings";
import { usePortfolio } from "../components/Dashboard";

export function OrganizationPage({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  return (
    <>
      <PageHeader title="Organization settings" description="Company details and regional defaults." />
      <div className="stack-lg">
        <ProfileCard organization={organization} token={token} canEdit={canEdit} />
        <ContractDefaultsCard organization={organization} token={token} canEdit={canEdit} />
        <BudgetAlertCard organization={organization} token={token} canEdit={canEdit} />
        <ContractSignersCard organization={organization} token={token} canEdit={canEdit} />
        <TaxCodesCard organization={organization} token={token} />
        <EmailSettingsCard organization={organization} token={token} canEdit={canEdit} />
        {/* Every registered module except those on the Security page; each module's
            settings appear here as it is built, with no new screen code. */}
        <SettingsForm organizationId={organization.id} token={token} excludeModules={[...SECURITY_MODULES, ...APPROVAL_MODULES]} />
        <HolidaysCard organization={organization} token={token} canEdit={canEdit} />
      </div>
    </>
  );
}

type ProfileForm = {
  name: string; legal_name: string; slug: string; timezone: string; fiscal_year_start_month: string; locale: string;
  currency: string; company_type: string;
};

function toForm(organization: Organization): ProfileForm {
  return {
    name: organization.name,
    legal_name: organization.legal_name ?? "",
    slug: organization.slug,
    timezone: organization.timezone,
    fiscal_year_start_month: String(organization.fiscal_year_start_month),
    locale: organization.locale,
    currency: organization.currency,
    company_type: organization.company_type,
  };
}

function ProfileCard({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  const queryClient = useQueryClient();
  const initial = useMemo(() => toForm(organization), [organization]);
  const [form, setForm] = useState(initial);
  const [saved, setSaved] = useState(false);
  useEffect(() => setForm(initial), [initial]);
  const zones = useMemo(() => timezoneOptions(form.timezone), [form.timezone]);
  const currencies = useMemo(() => currencyOptions(form.currency), [form.currency]);

  const mutation = useMutation({
    mutationFn: async () => {
      // Send only edited fields, so an untouched value can never block a save.
      const changes: Record<string, unknown> = {};
      for (const key of Object.keys(form) as (keyof ProfileForm)[]) {
        if (form[key] !== initial[key]) changes[key] = form[key];
      }
      if ("slug" in changes) changes.slug = form.slug.replace(/^-+|-+$/g, "");
      if ("legal_name" in changes) changes.legal_name = form.legal_name.trim() || null;
      if ("fiscal_year_start_month" in changes) changes.fiscal_year_start_month = Number(form.fiscal_year_start_month);
      return (await api.patch<Organization>("/organizations/me", changes, { headers: authHeaders(token) })).data;
    },
    onSuccess: (data) => {
      queryClient.setQueriesData({ queryKey: ["organization"] }, data);
      // The type can change the starter cost codes and project types.
      for (const key of ["cost-codes", "project-types"]) queryClient.invalidateQueries({ queryKey: [key, organization.id] });
      setSaved(true);
    },
  });

  const dirty = (Object.keys(form) as (keyof ProfileForm)[]).some((key) => form[key] !== initial[key]);
  const update = (key: keyof ProfileForm, value: string) => {
    setForm({ ...form, [key]: value });
    setSaved(false);
  };
  function submit(event: FormEvent) {
    event.preventDefault();
    mutation.mutate();
  }

  return (
    <form onSubmit={submit}>
      <Card title="General" description="How your organization appears across the workspace."
        footer={canEdit && (
          <>
            <div className="card-footer-status">
              {mutation.isError && <span className="text-danger">{getApiError(mutation.error)}</span>}
              {saved && !dirty && <span className="text-success">Changes saved.</span>}
            </div>
            {dirty && <button type="button" className="btn btn-ghost" onClick={() => setForm(initial)} disabled={mutation.isPending}>Discard</button>}
            <button type="submit" className="btn btn-primary" disabled={!dirty || mutation.isPending}>
              {mutation.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        <fieldset className="form-grid" disabled={!canEdit || mutation.isPending}>
          <Field label="Display name" value={form.name} onChange={(e) => update("name", e.target.value)} required maxLength={255} />
          <Field label="Legal entity name" value={form.legal_name} placeholder="Registered company name"
            onChange={(e) => update("legal_name", e.target.value)} maxLength={255} />
          <Field label="Workspace URL" value={form.slug} onChange={(e) => update("slug", normalizeSlugInput(e.target.value))}
            required minLength={2} maxLength={63} pattern="-*[a-z0-9]+(-[a-z0-9]+)*-*"
            hint="Lowercase letters, numbers and single hyphens." />
          <Field label="Locale" value={form.locale} placeholder="en-US" onChange={(e) => update("locale", e.target.value)}
            hint="Language and region code, such as en-US." />
          <SelectField label="Timezone" value={form.timezone} onChange={(e) => update("timezone", e.target.value)}
            hint="Defines “today” for due dates and business days.">
            {zones.map((zone) => <option key={zone} value={zone}>{zone}</option>)}
          </SelectField>
          <SelectField label="Fiscal year starts" value={form.fiscal_year_start_month}
            onChange={(e) => update("fiscal_year_start_month", e.target.value)}>
            {MONTHS.map((month, index) => <option key={month} value={String(index + 1)}>{month}</option>)}
          </SelectField>
          <SelectField label="What your company does" value={form.company_type} onChange={(e) => update("company_type", e.target.value)}
            hint="General contractors don’t see Opportunities.">
            {COMPANY_TYPES.map((t) => <option key={t.value} value={t.value}>{t.label}</option>)}
          </SelectField>
          <SelectField label="Currency" value={form.currency} onChange={(e) => update("currency", e.target.value)}
            hint="All amounts use this currency. It can’t change once contracts, budgets or payments exist.">
            {currencies.map((currency) => <option key={currency.code} value={currency.code}>{currency.label}</option>)}
          </SelectField>
        </fieldset>
      </Card>
    </form>
  );
}

/** Task 4.3: the days business-day deadlines skip, besides the weekend. */
function HolidaysCard({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  const queryClient = useQueryClient();
  const holidays = useHolidays(token, organization.id);
  const [day, setDay] = useState("");
  const [name, setName] = useState("");
  const refresh = () => queryClient.invalidateQueries({ queryKey: ["holidays", organization.id] });
  const add = useMutation({
    mutationFn: async () => (await api.post("/organizations/holidays", { holiday_date: day, name },
      { headers: authHeaders(token) })).data,
    onSuccess: () => { setDay(""); setName(""); refresh(); },
  });
  const remove = useMutation({
    mutationFn: async (id: string) => { await api.delete(`/organizations/holidays/${id}`, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });

  return (
    <Card title="Holidays" description="Non-working days. Deadlines counted in business days skip them, as well as the weekend.">
      <div className="stack">
        {holidays.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
        {holidays.isError && <Notice>{getApiError(holidays.error)}</Notice>}
        {holidays.data?.length === 0 && <p className="form-note">No holidays yet.</p>}
        {holidays.data?.map((h) => (
          <div key={h.id} className="setting-row">
            <p className="setting-text"><strong>{formatDate(h.holiday_date)}</strong> · {h.name}</p>
            {canEdit && (
              <div className="setting-actions">
                <button type="button" className="btn btn-danger-ghost" disabled={remove.isPending}
                  onClick={() => remove.mutate(h.id)}>Remove</button>
              </div>
            )}
          </div>
        ))}
        {remove.isError && <Notice>{getApiError(remove.error)}</Notice>}
        {canEdit && (
          <form className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); add.mutate(); }}>
            <fieldset className="form-grid" disabled={add.isPending}>
              <Field label="Date" type="date" required value={day} onChange={(e) => setDay(e.target.value)} />
              <Field label="Name" required maxLength={100} placeholder="e.g. Independence Day" value={name}
                onChange={(e) => setName(e.target.value)} />
            </fieldset>
            {add.isError && <Notice>{getApiError(add.error)}</Notice>}
            <div className="form-actions">
              <button type="submit" className="btn btn-primary" disabled={add.isPending || !day || !name.trim()}>
                {add.isPending ? <><Spinner />Adding…</> : "Add holiday"}
              </button>
            </div>
          </form>
        )}
      </div>
    </Card>
  );
}

type ContractDefaults = {
  retention_rate: number; payment_terms_days: number; reminder_days: number; expire_days: number;
  warranty_months: number; delay_penalty_per_day: number;
};

/** Task 10.1: how far over budget a project's forecast may run before it is flagged and an alert goes out. */
function BudgetAlertCard({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  const queryClient = useQueryClient();
  const portfolio = usePortfolio(organization, token);
  const [value, setValue] = useState<string | null>(null);
  const current = value ?? (portfolio.data ? String(portfolio.data.alert_percent) : null);
  const save = useMutation({
    mutationFn: async () => (await api.put<{ percent: number }>("/organizations/budget-alert", { percent: Number(current) },
      { headers: authHeaders(token) })).data,
    onSuccess: () => { setValue(null); void queryClient.invalidateQueries({ queryKey: ["portfolio", organization.id] });
      void queryClient.invalidateQueries({ queryKey: ["project-dashboard", organization.id] }); },
  });
  function submit(event: FormEvent) {
    event.preventDefault();
    save.mutate();
  }
  return (
    <form onSubmit={submit}>
      <Card title="Budget alerts" description="A project is flagged on Home, and its team and admins are emailed, when its forecast runs this far over budget."
        footer={canEdit && current !== null && (
          <>
            <div className="card-footer-status">
              {save.isError && <span className="text-danger">{getApiError(save.error)}</span>}
              {save.isSuccess && value === null && <span className="text-success">Changes saved.</span>}
            </div>
            <button type="submit" className="btn btn-primary" disabled={value === null || save.isPending}>
              {save.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        {portfolio.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
        {current !== null && (
          <fieldset className="form-grid" disabled={!canEdit || save.isPending}>
            <Field label="Alert when forecast is over budget by (%)" type="number" min={0} max={100} step="0.1" required value={current}
              onChange={(e) => setValue(e.target.value)} hint="0 = any overrun. Often 5." />
          </fieldset>
        )}
      </Card>
    </form>
  );
}

/** Task 8.10 (small): what new contracts start with; each contract can change them while it's a draft. */
function ContractDefaultsCard({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  const queryKey = ["contract-defaults", organization.id];
  const queryClient = useQueryClient();
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<ContractDefaults>("/organizations/contract-defaults", { headers: authHeaders(token) })).data,
  });
  type Form = {
    retention_rate: string; payment_terms_days: string; reminder_days: string; expire_days: string;
    warranty_months: string; delay_penalty_per_day: string;
  };
  const [form, setForm] = useState<Form | null>(null);
  const current: Form | null = form ?? (query.data ? {
    retention_rate: String(query.data.retention_rate), payment_terms_days: String(query.data.payment_terms_days),
    reminder_days: String(query.data.reminder_days), expire_days: String(query.data.expire_days),
    warranty_months: String(query.data.warranty_months), delay_penalty_per_day: String(query.data.delay_penalty_per_day),
  } : null);
  const save = useMutation({
    mutationFn: async () => (await api.put<ContractDefaults>("/organizations/contract-defaults", {
      retention_rate: Number(current?.retention_rate), payment_terms_days: Number(current?.payment_terms_days),
      reminder_days: Number(current?.reminder_days), expire_days: Number(current?.expire_days),
      warranty_months: Number(current?.warranty_months), delay_penalty_per_day: Number(current?.delay_penalty_per_day),
    }, { headers: authHeaders(token) })).data,
    onSuccess: (data) => { queryClient.setQueryData(queryKey, data); setForm(null); },
  });
  function submit(event: FormEvent) {
    event.preventDefault();
    save.mutate();
  }
  return (
    <form onSubmit={submit}>
      <Card title="Contract defaults" description="New contracts start with these. Each contract can change them while it's a draft."
        footer={canEdit && current && (
          <>
            <div className="card-footer-status">
              {save.isError && <span className="text-danger">{getApiError(save.error)}</span>}
              {save.isSuccess && !form && <span className="text-success">Changes saved.</span>}
            </div>
            <button type="submit" className="btn btn-primary" disabled={!form || save.isPending}>
              {save.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
        {query.isError && <Notice>{getApiError(query.error)}</Notice>}
        {current && (
          <fieldset className="form-grid" disabled={!canEdit || save.isPending}>
            <Field label="Retention (%)" type="number" min={0} max={100} step="0.01" required value={current.retention_rate}
              onChange={(e) => setForm({ ...current, retention_rate: e.target.value })}
              hint="Held back from each payment until the work is done. Often 5 or 10%." />
            <Field label="Payment terms (days)" type="number" min={0} max={365} step={1} required value={current.payment_terms_days}
              onChange={(e) => setForm({ ...current, payment_terms_days: e.target.value })}
              hint="Days to pay an approved invoice." />
            <Field label="Warranty (months)" type="number" min={0} max={120} step={1} required value={current.warranty_months}
              onChange={(e) => setForm({ ...current, warranty_months: e.target.value })}
              hint="How long the vendor fixes defects after completion. Often 12." />
            <Field label={`Delay penalty per day (${organization.currency})`} type="number" min={0} step="0.01" required
              value={current.delay_penalty_per_day} onChange={(e) => setForm({ ...current, delay_penalty_per_day: e.target.value })}
              hint="Liquidated damages for each day the work is late. 0 = none." />
            <Field label="E-signature reminders (every N days)" type="number" min={0} max={30} step={1} required value={current.reminder_days}
              onChange={(e) => setForm({ ...current, reminder_days: e.target.value })}
              hint="Whoever hasn't signed yet is reminded this often. 0 = no reminders." />
            <Field label="Signing link expires after (days)" type="number" min={1} max={365} step={1} required value={current.expire_days}
              onChange={(e) => setForm({ ...current, expire_days: e.target.value })}
              hint="An unsigned contract stops being signable after this. DocuSign's usual is 120." />
          </fieldset>
        )}
      </Card>
    </form>
  );
}

/** Who signs contracts for the company; one is chosen when a contract is sent for signature. */
function ContractSignersCard({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  const queryKey = ["contract-signers", organization.id];
  const queryClient = useQueryClient();
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<ContractSigner[]>("/contract-signers", { headers: authHeaders(token) })).data,
  });
  const [form, setForm] = useState({ full_name: "", email: "", title: "" });
  const add = useMutation({
    mutationFn: async () => (await api.post<ContractSigner[]>("/contract-signers", form, { headers: authHeaders(token) })).data,
    onSuccess: (data) => { queryClient.setQueryData(queryKey, data); setForm({ full_name: "", email: "", title: "" }); },
  });
  const toggle = useMutation({
    mutationFn: async (s: ContractSigner) => (await api.put<ContractSigner[]>(`/contract-signers/${s.id}`,
      { full_name: s.full_name, email: s.email, title: s.title, is_active: !s.is_active }, { headers: authHeaders(token) })).data,
    onSuccess: (data) => queryClient.setQueryData(queryKey, data),
  });
  const rows = query.data ?? [];
  return (
    <Card title="Contract signers" description="People who sign contracts for your company. You pick one when you send a contract for signature; the vendor signs first, then them.">
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {rows.length === 0 && query.isSuccess && <p className="field-hint">No signers yet.</p>}
      <ul className="team-list">
        {rows.map((s) => (
          <li key={s.id} className="team-row">
            <div className="person-text">
              <span className="cell-title">{s.full_name}{!s.is_active && " (off)"}</span>
              <span className="cell-sub">{[s.title, s.email].filter(Boolean).join(" · ")}</span>
            </div>
            {canEdit && (
              <button type="button" className="btn btn-secondary btn-sm" disabled={toggle.isPending} onClick={() => toggle.mutate(s)}>
                {s.is_active ? "Turn off" : "Turn on"}
              </button>
            )}
          </li>
        ))}
      </ul>
      {canEdit && (
        <form className="stack" onSubmit={(e) => { e.preventDefault(); add.mutate(); }}>
          <div className="form-grid">
            <Field label="Name" value={form.full_name} onChange={(e) => setForm({ ...form, full_name: e.target.value })} required maxLength={255} />
            <Field label="Email" type="email" value={form.email} onChange={(e) => setForm({ ...form, email: e.target.value })} required maxLength={255} />
            <Field label="Title" value={form.title} onChange={(e) => setForm({ ...form, title: e.target.value })} maxLength={255} placeholder="President" />
          </div>
          {(add.error ?? toggle.error) && <Notice>{getApiError(add.error ?? toggle.error)}</Notice>}
          <div className="btn-row"><button type="submit" className="btn btn-primary" disabled={add.isPending}>Add signer</button></div>
        </form>
      )}
    </Card>
  );
}
