import { useEffect, useMemo, useState, type FormEvent, type ReactNode } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type SettingView } from "../lib/api";
import { useSettings } from "../lib/queries";
import { Card, Notice, Spinner } from "./ui";

/** Per-setting adjustments a page can make, e.g. a note or a locked control. */
export type SettingAdjust = (setting: SettingView, draft: unknown) => { note?: ReactNode; disabled?: boolean } | undefined;

/** Settings screens generated from the registry: one card per module, each
 *  setting rendered from its definition, showing where its value comes from.
 *  A newly registered setting appears here with no new screen code. */
export function SettingsForm({ organizationId, token, modules, excludeModules = [], adjust, projectId }: {
  organizationId: string; token: string;
  /** Only these modules; all modules when omitted. */
  modules?: string[];
  excludeModules?: string[];
  adjust?: SettingAdjust;
  /** A project's values instead of the organization's; only settings a project may set are shown. */
  projectId?: string;
}) {
  const query = useSettings(token, organizationId, { projectId });
  const settings = (query.data ?? []).filter((s) =>
    (!modules || modules.includes(s.module)) && !excludeModules.includes(s.module)
    && (!projectId || s.allowed_levels.includes("project")));
  const groups = useMemo(() => {
    const byModule = new Map<string, SettingView[]>();
    for (const s of settings) byModule.set(s.module, [...(byModule.get(s.module) ?? []), s]);
    // Keep the caller's module order when one is given.
    return [...byModule.entries()].sort(([a], [b]) => (modules ? modules.indexOf(a) - modules.indexOf(b) : a.localeCompare(b)));
  }, [settings, modules]);

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading settings…</div>;
  if (query.isError) return <Notice>{getApiError(query.error)}</Notice>;
  return (
    <>
      {groups.map(([module, items]) => (
        <ModuleCard key={module} module={module} settings={items} organizationId={organizationId} token={token} adjust={adjust}
          projectId={projectId} />
      ))}
    </>
  );
}

const SOURCE_LABELS: Record<SettingView["source"], string> = {
  platform: "Default", plan: "From your plan", organization: "Organization", project: "Project", contract: "Contract",
};

function ModuleCard({ module, settings, organizationId, token, adjust, projectId }: {
  module: string; settings: SettingView[]; organizationId: string; token: string; adjust?: SettingAdjust; projectId?: string;
}) {
  const scope = projectId ? { level: "project", project_id: projectId } : {};
  const queryClient = useQueryClient();
  // Keyed on the values themselves: the settings array is new on every render.
  const signature = JSON.stringify(settings.map((s) => [s.key, s.value]));
  const initial = useMemo<Record<string, unknown>>(() => Object.fromEntries(JSON.parse(signature)), [signature]);
  const [draft, setDraft] = useState<Record<string, unknown>>(initial);
  const [saved, setSaved] = useState(false);
  useEffect(() => setDraft(initial), [initial]);

  const changed = settings.filter((s) => JSON.stringify(draft[s.key]) !== JSON.stringify(s.value));
  const editable = settings.some((s) => s.can_edit);
  const refresh = () => {
    queryClient.invalidateQueries({ queryKey: ["settings", organizationId] });
    queryClient.invalidateQueries({ queryKey: ["security", organizationId] });
  };

  const save = useMutation({
    mutationFn: async () => {
      // One request per changed setting; stops at the first refusal.
      for (const s of changed) {
        await api.put(`/settings/${s.key}`, { value: draft[s.key] ?? null, ...scope }, { headers: authHeaders(token) });
      }
    },
    onSuccess: () => setSaved(true),
    onSettled: refresh,
  });
  const reset = useMutation({
    mutationFn: async (key: string) => { await api.delete(`/settings/${key}`, { headers: authHeaders(token), params: scope }); },
    onSettled: refresh,
  });

  function submit(event: FormEvent) {
    event.preventDefault();
    setSaved(false);
    save.mutate();
  }

  return (
    <form onSubmit={submit}>
      <Card title={module}
        footer={editable && (
          <>
            <div className="card-footer-status">
              {(save.error ?? reset.error) && <span className="text-danger">{getApiError(save.error ?? reset.error)}</span>}
              {saved && !changed.length && !save.isError && <span className="text-success">Changes saved.</span>}
            </div>
            {changed.length > 0 && (
              <button type="button" className="btn btn-ghost" disabled={save.isPending} onClick={() => setDraft(initial)}>Discard</button>
            )}
            <button type="submit" className="btn btn-primary" disabled={!changed.length || save.isPending}>
              {save.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        <div className="settings-list">
          {settings.map((s) => {
            const extra = adjust?.(s, draft[s.key]);
            const disabled = !s.can_edit || save.isPending || !!extra?.disabled;
            const setHere = s.source === s.level;
            return (
              <div className="setting-item" key={s.key}>
                <div className="setting-head">
                  <label className="setting-label" htmlFor={`setting-${s.key}`}>{s.label}</label>
                  <span className={`setting-source${setHere ? " here" : ""}`}>{SOURCE_LABELS[s.source]}</span>
                  {setHere && s.can_edit && (
                    <button type="button" className="link-btn setting-reset" disabled={reset.isPending}
                      onClick={() => reset.mutate(s.key)} title="Use the default again">Reset</button>
                  )}
                </div>
                <p className="setting-description">{s.description}</p>
                <SettingEditor setting={s} value={draft[s.key]} disabled={disabled}
                  onChange={(value) => { setDraft({ ...draft, [s.key]: value }); setSaved(false); }} />
                {extra?.note && <p className="field-hint">{extra.note}</p>}
              </div>
            );
          })}
        </div>
      </Card>
    </form>
  );
}

function SettingEditor({ setting, value, disabled, onChange }: {
  setting: SettingView; value: unknown; disabled: boolean; onChange: (value: unknown) => void;
}) {
  const id = `setting-${setting.key}`;
  if (setting.value_type === "boolean") {
    return (
      <label className="switch-row">
        <input id={id} type="checkbox" className="switch" checked={value === true} disabled={disabled}
          onChange={(e) => onChange(e.target.checked)} />
        <span>{value === true ? "On" : "Off"}</span>
      </label>
    );
  }
  if (setting.choices?.length) {
    // Options are JSON-encoded so null ("No limit") and numbers survive the round trip.
    const options = setting.choices.some((c) => JSON.stringify(c.value) === JSON.stringify(value ?? null))
      ? setting.choices
      : [...setting.choices, { value, label: String(value) }];
    return (
      <select id={id} className="input select setting-input" disabled={disabled} value={JSON.stringify(value ?? null)}
        onChange={(e) => onChange(JSON.parse(e.target.value))}>
        {options.map((c) => <option key={JSON.stringify(c.value)} value={JSON.stringify(c.value)}>{c.label}</option>)}
      </select>
    );
  }
  if (setting.value_type === "integer" || setting.value_type === "number") {
    return (
      <input id={id} className="input setting-input" type="number" disabled={disabled}
        min={setting.min_value ?? undefined} max={setting.max_value ?? undefined}
        step={setting.value_type === "integer" ? 1 : "any"} value={value === null || value === undefined ? "" : String(value)}
        placeholder={setting.nullable ? "None" : undefined}
        onChange={(e) => onChange(e.target.value === "" ? null : Number(e.target.value))} />
    );
  }
  return (
    <input id={id} className="input setting-input" disabled={disabled} maxLength={500}
      value={typeof value === "string" ? value : ""} onChange={(e) => onChange(e.target.value)} />
  );
}
