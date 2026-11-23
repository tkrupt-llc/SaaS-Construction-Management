import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization } from "../lib/api";
import { Card, Field, Notice, SelectField, Spinner } from "../components/ui";

type Sender = { sender_name: string; reply_to_email: string | null };
type Template = {
  key: string; label: string; fields: string[];
  custom: null | { subject_template: string; text_template: string };
  built_in: { subject_template: string; text_template: string };
};
type NotificationPreference = {
  key: string; label: string; description: string; email_available: boolean; in_app_available: boolean;
  email_default: boolean; in_app_default: boolean; email_enabled: boolean | null; in_app_enabled: boolean | null;
};

/** Block B: the name and reply-to address on the company's emails, and its wording
 *  for the built-in emails. Emails always come from the platform address. */
export function EmailSettingsCard({ organization, token, canEdit }: { organization: Organization; token: string; canEdit: boolean }) {
  const query = useQuery({
    queryKey: ["email-settings", organization.id],
    queryFn: async () => (await api.get<{ sender: Sender | null }>("/email-settings", { headers: authHeaders(token) })).data,
  });
  return (
    <Card title="Emails" description="Emails come from the platform's address and show your company's name. Replies go to your reply-to address.">
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {query.data && (
        <div className="stack-lg">
          <SenderForm key={JSON.stringify(query.data.sender)} organization={organization} token={token} canEdit={canEdit}
            sender={query.data.sender} />
          {canEdit && <EmailTemplates organizationId={organization.id} token={token} />}
        </div>
      )}
    </Card>
  );
}

function SenderForm({ organization, token, canEdit, sender }: {
  organization: Organization; token: string; canEdit: boolean; sender: Sender | null;
}) {
  const queryClient = useQueryClient();
  const [name, setName] = useState(sender?.sender_name ?? organization.name);
  const [replyTo, setReplyTo] = useState(sender?.reply_to_email ?? "");
  const [saved, setSaved] = useState(false);
  const save = useMutation({
    mutationFn: async () => {
      await api.put("/email-settings/sender", { sender_name: name, reply_to_email: replyTo || null }, { headers: authHeaders(token) });
    },
    onSuccess: () => { setSaved(true); queryClient.invalidateQueries({ queryKey: ["email-settings", organization.id] }); },
  });
  const dirty = name !== (sender?.sender_name ?? organization.name) || replyTo !== (sender?.reply_to_email ?? "");
  return (
    <form className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); setSaved(false); save.mutate(); }}>
      <fieldset className="form-grid" disabled={!canEdit || save.isPending}>
        <Field label="Sender name" value={name} maxLength={120} required onChange={(e) => setName(e.target.value)} />
        <Field label="Reply-to email (optional)" type="email" value={replyTo} maxLength={255} placeholder="office@yourcompany.com"
          onChange={(e) => setReplyTo(e.target.value)} />
      </fieldset>
      <p className="field-hint">Recipients see "{name || organization.name} via the app".</p>
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      {saved && !dirty && <p className="text-success">Saved.</p>}
      {canEdit && (
        <div className="form-actions">
          <button type="submit" className="btn btn-primary" disabled={!dirty || !name.trim() || save.isPending}>
            {save.isPending ? <><Spinner />Saving…</> : "Save"}
          </button>
        </div>
      )}
    </form>
  );
}

function EmailTemplates({ organizationId, token }: { organizationId: string; token: string }) {
  const query = useQuery({
    queryKey: ["email-templates", organizationId],
    queryFn: async () => (await api.get<Template[]>("/email-settings/templates", { headers: authHeaders(token) })).data,
  });
  const [key, setKey] = useState("");
  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading templates…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const selected = query.data.find((t) => t.key === key) ?? query.data[0];
  return (
    <div className="stack">
      <h3>Email wording</h3>
      <SelectField label="Email" value={selected.key} onChange={(e) => setKey(e.target.value)}>
        {query.data.map((t) => <option key={t.key} value={t.key}>{t.label}{t.custom ? " (customized)" : ""}</option>)}
      </SelectField>
      <TemplateForm key={`${selected.key}-${selected.custom?.subject_template ?? ""}`} template={selected}
        organizationId={organizationId} token={token} />
    </div>
  );
}

function TemplateForm({ template, organizationId, token }: { template: Template; organizationId: string; token: string }) {
  const queryClient = useQueryClient();
  const start = template.custom ?? template.built_in;
  const [subject, setSubject] = useState(start.subject_template);
  const [text, setText] = useState(start.text_template);
  const changed = subject !== start.subject_template || text !== start.text_template;
  const done = () => queryClient.invalidateQueries({ queryKey: ["email-templates", organizationId] });
  const save = useMutation({
    mutationFn: async () => {
      await api.put(`/email-settings/templates/${template.key}`, { subject_template: subject, text_template: text },
        { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const reset = useMutation({
    mutationFn: async () => { await api.delete(`/email-settings/templates/${template.key}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  return (
    <form className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
      <p className="field-hint">
        {template.custom ? "Your wording is in use." : "This is the built-in wording. Edit it and save to use your own."}
        {" "}You can use: {template.fields.map((f) => `{{${f}}}`).join(", ")}. A blank line starts a new paragraph,
        and a link button is added at the end.
      </p>
      <Field label="Subject" value={subject} maxLength={500} onChange={(e) => setSubject(e.target.value)} />
      <label className="field">
        <span className="field-label">Text</span>
        <textarea className="input" rows={6} maxLength={10000} value={text} onChange={(e) => setText(e.target.value)} />
      </label>
      {(save.error ?? reset.error) && <Notice>{getApiError(save.error ?? reset.error)}</Notice>}
      <div className="form-actions">
        {template.custom && (
          <button type="button" className="btn btn-ghost" disabled={reset.isPending} onClick={() => reset.mutate()}>Use built-in wording</button>
        )}
        <button type="submit" className="btn btn-primary" disabled={save.isPending || !changed || !subject.trim() || !text.trim()}>
          {save.isPending ? <><Spinner />Saving…</> : "Save wording"}
        </button>
      </div>
    </form>
  );
}

/** Each member's own choice of email and in-app delivery per notification kind. */
export function NotificationPreferencesCard({ organizationId, token }: { organizationId: string; token: string }) {
  const queryClient = useQueryClient();
  const query = useQuery({
    queryKey: ["notification-preferences", organizationId],
    queryFn: async () => (await api.get<NotificationPreference[]>("/email-settings/notifications", { headers: authHeaders(token) })).data,
  });
  const save = useMutation({
    mutationFn: async (body: { key: string; email_enabled: boolean; in_app_enabled: boolean }) => {
      await api.put(`/email-settings/notifications/${body.key}`, { email_enabled: body.email_enabled, in_app_enabled: body.in_app_enabled },
        { headers: authHeaders(token) });
    },
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ["notification-preferences", organizationId] }),
  });
  return (
    <Card flush title="Notifications" description="Choose how each kind of update reaches you. In app means the bell at the top of the page.">
      {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {save.isError && <div className="padded"><Notice>{getApiError(save.error)}</Notice></div>}
      {query.data && (
        <div className="table-wrap">
          <table className="table notification-table">
            <thead>
              <tr><th>Notification</th><th className="notification-channel">Email</th><th className="notification-channel">In app</th></tr>
            </thead>
            <tbody>
              {query.data.map((item) => {
                const email = item.email_enabled ?? item.email_default;
                const inApp = item.in_app_enabled ?? item.in_app_default;
                const busy = save.isPending && save.variables?.key === item.key;
                return (
                  <tr key={item.key}>
                    <td>
                      <span className="cell-title">{item.label}{busy && <Spinner />}</span>
                      <span className="cell-sub">{item.description}</span>
                    </td>
                    <td className="notification-channel">
                      {item.email_available
                        ? <input type="checkbox" checked={email} disabled={save.isPending} aria-label={`Email: ${item.label}`}
                            onChange={(e) => save.mutate({ key: item.key, email_enabled: e.target.checked, in_app_enabled: inApp })} />
                        : <span className="cell-sub">—</span>}
                    </td>
                    <td className="notification-channel">
                      {item.in_app_available
                        ? <input type="checkbox" checked={inApp} disabled={save.isPending} aria-label={`In app: ${item.label}`}
                            onChange={(e) => save.mutate({ key: item.key, email_enabled: email, in_app_enabled: e.target.checked })} />
                        : <span className="cell-sub">—</span>}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}
