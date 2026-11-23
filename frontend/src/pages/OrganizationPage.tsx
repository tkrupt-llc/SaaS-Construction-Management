import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization } from "../lib/api";
import { MONTHS, currencyOptions, formatDate, normalizeSlugInput, timezoneOptions } from "../lib/format";
import { useHolidays } from "../lib/queries";
import { Card, Field, Notice, PageHeader, SelectField, Spinner } from "../components/ui";
import { SettingsForm } from "../components/SettingsForm";
import { SECURITY_MODULES } from "./SecurityPage";
import { APPROVAL_MODULES } from "./ApprovalRulesPage";
import { TaxCodesCard } from "./TaxCodesPage";
import { EmailSettingsCard } from "./EmailSettings";

export function OrganizationPage({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  return (
    <>
      <PageHeader title="Organization settings" description="Company details and regional defaults." />
      <div className="stack-lg">
        <ProfileCard organization={organization} token={token} canEdit={canEdit} />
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
  currency: string;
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
