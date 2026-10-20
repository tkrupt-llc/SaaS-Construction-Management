import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type NumberingFormat, type Organization } from "../lib/api";
import { MONTHS, currencyOptions, normalizeSlugInput, timezoneOptions } from "../lib/format";
import { useNumbering } from "../lib/queries";
import { Badge, Card, Field, Notice, SelectField, Spinner } from "../components/ui";

export function OrganizationPage({ organization, token, isAdmin }: { organization: Organization; token: string; isAdmin: boolean }) {
  return (
    <div className="stack-lg">
      {!isAdmin && <Notice tone="info">Only organization admins can change these settings.</Notice>}
      <ProfileCard organization={organization} token={token} isAdmin={isAdmin} />
      <NumberingCard organization={organization} token={token} isAdmin={isAdmin} />
    </div>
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

function ProfileCard({ organization, token, isAdmin }: { organization: Organization; token: string; isAdmin: boolean }) {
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
        footer={isAdmin && (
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
        <fieldset className="form-grid" disabled={!isAdmin || mutation.isPending}>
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

type FormatDraft = Record<string, { prefix: string; padding: number }>;

function toDraft(formats: NumberingFormat[]): FormatDraft {
  return Object.fromEntries(formats.map((format) => [format.counter_key, { prefix: format.prefix, padding: format.padding }]));
}

function NumberingCard({ organization, token, isAdmin }: { organization: Organization; token: string; isAdmin: boolean }) {
  const queryClient = useQueryClient();
  const formatsQuery = useNumbering(token, organization.id);
  const formats = formatsQuery.data;
  const original = useMemo(() => (formats ? toDraft(formats) : null), [formats]);
  const [draft, setDraft] = useState<FormatDraft | null>(null);
  const [saved, setSaved] = useState(false);
  useEffect(() => setDraft(original), [original]);

  const changedKeys = draft && original
    ? Object.keys(draft).filter((key) => draft[key].prefix !== original[key]?.prefix || draft[key].padding !== original[key]?.padding)
    : [];
  const dirty = changedKeys.length > 0;

  const mutation = useMutation({
    mutationFn: async () => {
      // Only edited document types are saved; the others keep their current format.
      const body = { formats: changedKeys.map((key) => ({ counter_key: key, ...draft![key] })) };
      return (await api.patch<NumberingFormat[]>("/organizations/numbering", body, { headers: authHeaders(token) })).data;
    },
    onSuccess: (data) => {
      queryClient.setQueryData(["numbering", organization.id], data);
      setSaved(true);
    },
  });

  const update = (key: string, patch: Partial<{ prefix: string; padding: number }>) => {
    if (!draft) return;
    setDraft({ ...draft, [key]: { ...draft[key], ...patch } });
    setSaved(false);
  };

  return (
    <form onSubmit={(event) => { event.preventDefault(); if (dirty) mutation.mutate(); }}>
      <Card title="Document numbering"
        description="Prefixes and minimum digit widths for new documents. Existing numbers never change and sequences never reset."
        flush
        footer={isAdmin && draft && (
          <>
            <div className="card-footer-status">
              {mutation.isError && <span className="text-danger">{getApiError(mutation.error)}</span>}
              {saved && !dirty && <span className="text-success">Numbering saved.</span>}
            </div>
            {dirty && <button type="button" className="btn btn-ghost" onClick={() => setDraft(original)} disabled={mutation.isPending}>Discard</button>}
            <button type="submit" className="btn btn-primary" disabled={!dirty || mutation.isPending}>
              {mutation.isPending ? <><Spinner />Saving…</> : "Save numbering"}
            </button>
          </>
        )}>
        {formatsQuery.isLoading && <div className="inline-loading padded"><Spinner />Loading numbering settings…</div>}
        {formatsQuery.isError && (
          <div className="padded">
            <Notice>{getApiError(formatsQuery.error)} <button type="button" className="link-btn" onClick={() => formatsQuery.refetch()}>Try again</button></Notice>
          </div>
        )}
        {formats && draft && (
          <div className="table-wrap">
            <fieldset disabled={!isAdmin || mutation.isPending}>
              <table className="table">
                <thead>
                  <tr><th>Document</th><th className="col-prefix">Prefix</th><th className="col-digits">Digits</th><th>Next number looks like</th></tr>
                </thead>
                <tbody>
                  {formats.map((format) => {
                    const value = draft[format.counter_key];
                    if (!value) return null;
                    return (
                      <tr key={format.counter_key}>
                        <td>
                          <div className="cell-title">
                            {format.label}
                            {!format.in_use && <Badge>Not used yet</Badge>}
                          </div>
                          <div className="cell-meta">{format.description}</div>
                        </td>
                        <td>
                          <input className="input input-sm" aria-label={`${format.label} prefix`} value={value.prefix} maxLength={16}
                            pattern="[A-Za-z0-9]+(-[A-Za-z0-9]+)*" required
                            onChange={(e) => update(format.counter_key, { prefix: e.target.value.toUpperCase() })} />
                        </td>
                        <td>
                          <input className="input input-sm" aria-label={`${format.label} digits`} type="number" min={1} max={12} required
                            value={value.padding} onChange={(e) => update(format.counter_key, { padding: Number(e.target.value) })} />
                        </td>
                        <td><code className="preview">{value.prefix || "—"}-{"1".padStart(value.padding || 1, "0")}</code></td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </fieldset>
          </div>
        )}
      </Card>
    </form>
  );
}
