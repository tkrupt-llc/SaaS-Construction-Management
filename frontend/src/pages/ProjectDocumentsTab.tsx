import { useMemo, useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type ProjectDetail } from "../lib/api";
import { formatDateTime } from "../lib/format";
import { Card, EmptyState, Field, Icon, Notice, SelectField, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { confirmAction } from "../components/Confirm";

type Doc = {
  id: string; name: string; version: number; version_id: string; file_name: string; file_size: number;
  note: string | null; updated_at: string; updated_by: string | null;
};
type Folder = { id: string; name: string; documents: Doc[] };
type Listing = { can_edit: boolean; folders: Folder[] };
type Version = { id: string; version: number; file_name: string; file_size: number; note: string | null; created_at: string; uploaded_by: string | null };

const ACCEPT = ".pdf,.png,.jpg,.jpeg,.docx,.xlsx,.dwg";
const size = (bytes: number) => bytes >= 1024 * 1024 ? `${(bytes / 1024 / 1024).toFixed(1)} MB` : `${Math.max(1, Math.round(bytes / 1024))} KB`;

/** The project's documents: folders one level deep, each file with its versions. */
export function ProjectDocumentsTab({ project, organization, token }: { project: ProjectDetail; organization: Organization; token: string }) {
  const base = `/projects/${project.id}/documents`;
  const queryKey = ["project-documents", organization.id, project.id];
  const queryClient = useQueryClient();
  const query = useQuery({ queryKey, queryFn: async () => (await api.get<Listing>(base, { headers: authHeaders(token) })).data });
  const [folderId, setFolderId] = useState<string | null>(null);
  const [search, setSearch] = useState("");
  const [panel, setPanel] = useState<{ kind: "add" } | { kind: "version" | "versions" | "edit"; doc: Doc } | { kind: "folder"; folder: Folder | null } | null>(null);
  const saved = (data: Listing) => queryClient.setQueryData(queryKey, data);
  const open = useMutation({
    mutationFn: async (doc: { id: string; version_id: string }) => {
      window.location.assign((await api.get<{ url: string }>(`${base}/${doc.id}/versions/${doc.version_id}/link`, { headers: authHeaders(token) })).data.url);
    },
  });
  const remove = useMutation({
    mutationFn: async (doc: Doc) => { await api.delete(`${base}/${doc.id}`, { headers: authHeaders(token) }); },
    onSuccess: () => queryClient.invalidateQueries({ queryKey }),
  });
  const removeFolder = useMutation({
    mutationFn: async (f: Folder) => (await api.delete<Listing>(`${base}/folders/${f.id}`, { headers: authHeaders(token) })).data,
    onSuccess: (data) => { setFolderId(null); saved(data); },
  });

  const folders = query.data?.folders ?? [];
  const current = folders.find((f) => f.id === folderId) ?? folders[0] ?? null;
  const term = search.trim().toLowerCase();
  const shown = useMemo(() => term
    ? folders.flatMap((f) => f.documents.filter((d) => `${d.name} ${d.file_name}`.toLowerCase().includes(term)).map((d) => ({ ...d, folder: f.name })))
    : (current?.documents ?? []).map((d) => ({ ...d, folder: current?.name ?? "" })), [folders, current, term]);

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading documents…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const canEdit = query.data.can_edit;
  const error = open.error ?? remove.error ?? removeFolder.error;

  return (
    <div className="documents">
      <Card flush title="Folders">
        <ul className="folder-list">
          {folders.map((f) => (
            <li key={f.id}>
              <button type="button" className={`folder-item${current?.id === f.id && !term ? " active" : ""}`}
                onClick={() => { setSearch(""); setFolderId(f.id); }}>
                <Icon name="folder" size={16} /><span>{f.name}</span><span className="muted">{f.documents.length}</span>
              </button>
            </li>
          ))}
        </ul>
        {canEdit && (
          <div className="padded">
            <button type="button" className="btn btn-secondary btn-sm" onClick={() => setPanel({ kind: "folder", folder: null })}>
              <Icon name="plus" size={14} />New folder
            </button>
          </div>
        )}
      </Card>

      <Card flush title={term ? `Search: "${search.trim()}"` : current?.name ?? "Documents"}
        actions={(
          <div className="btn-row">
            <input className="input input-sm" type="search" placeholder="Search all documents" value={search}
              onChange={(e) => setSearch(e.target.value)} aria-label="Search documents" />
            {canEdit && current && !term && (
              <>
                <button type="button" className="btn btn-ghost btn-sm" onClick={() => setPanel({ kind: "folder", folder: current })}>Rename folder</button>
                {current.documents.length === 0 && (
                  <button type="button" className="btn btn-danger-ghost btn-sm" disabled={removeFolder.isPending}
                    onClick={async () => { if (await confirmAction(`Delete the folder ${current.name}?`, { confirm: "Delete folder", danger: true })) removeFolder.mutate(current); }}>Delete folder</button>
                )}
                <button type="button" className="btn btn-primary btn-sm" onClick={() => setPanel({ kind: "add" })}><Icon name="plus" size={14} />Upload</button>
              </>
            )}
          </div>
        )}>
        {shown.length === 0
          ? <EmptyState title={term ? "Nothing found" : "No documents here yet"}
              description={term ? "Try another word." : canEdit ? "Upload drawings, permits, reports and other files. A new version of a file keeps the old ones." : undefined} />
          : (
            <div className="table-wrap">
              <table className="table">
                <thead><tr><th>Document</th>{term && <th>Folder</th>}<th>Version</th><th>Updated</th><th /></tr></thead>
                <tbody>
                  {shown.map((d) => (
                    <tr key={d.id}>
                      <td>
                        <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(d)}>{d.name}</button>
                        <span className="cell-sub">{d.file_name} · {size(d.file_size)}{d.note ? ` · ${d.note}` : ""}</span>
                      </td>
                      {term && <td>{d.folder}</td>}
                      <td>
                        <button type="button" className="link-btn" onClick={() => setPanel({ kind: "versions", doc: d })}>v{d.version}</button>
                      </td>
                      <td>{formatDateTime(d.updated_at)}{d.updated_by && <span className="cell-sub">{d.updated_by}</span>}</td>
                      <td className="num">
                        {canEdit && (
                          <div className="btn-row">
                            <button type="button" className="btn btn-secondary btn-sm" onClick={() => setPanel({ kind: "version", doc: d })}>New version</button>
                            <button type="button" className="btn btn-ghost btn-sm" onClick={() => setPanel({ kind: "edit", doc: d })}>Rename or move</button>
                            <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
                              onClick={async () => { if (await confirmAction(`Delete ${d.name}?`, { detail: "All its versions are deleted too.", confirm: "Delete", danger: true })) remove.mutate(d); }}>Delete</button>
                          </div>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        {error && <div className="padded"><Notice>{getApiError(error)}</Notice></div>}
      </Card>

      {panel?.kind === "add" && current && (
        <UploadPanel title={`Upload to ${current.name}`} onClose={() => setPanel(null)} withName
          send={async (form) => { form.append("folder_id", current.id); return (await api.post<Listing>(base, form, { headers: authHeaders(token) })).data; }}
          onSaved={(data) => { saved(data); setPanel(null); }} />
      )}
      {panel?.kind === "version" && (
        <UploadPanel title={`New version of ${panel.doc.name}`} onClose={() => setPanel(null)}
          hint={`Now at version ${panel.doc.version}. Everyone sees the newest; earlier versions stay in the history.`}
          send={async (form) => (await api.post<Listing>(`${base}/${panel.doc.id}/versions`, form, { headers: authHeaders(token) })).data}
          onSaved={(data) => { saved(data); setPanel(null); }} />
      )}
      {panel?.kind === "versions" && (
        <VersionsPanel doc={panel.doc} base={base} token={token} onClose={() => setPanel(null)} />
      )}
      {panel?.kind === "edit" && (
        <EditPanel doc={panel.doc} folders={folders} base={base} token={token} onClose={() => setPanel(null)}
          onSaved={(data) => { saved(data); setPanel(null); }} />
      )}
      {panel?.kind === "folder" && (
        <FolderPanel folder={panel.folder} base={base} token={token} onClose={() => setPanel(null)}
          onSaved={(data) => { saved(data); setPanel(null); }} />
      )}
    </div>
  );
}

function UploadPanel({ title, hint, withName, send, onClose, onSaved }: {
  title: string; hint?: string; withName?: boolean; send: (form: FormData) => Promise<Listing>;
  onClose: () => void; onSaved: (data: Listing) => void;
}) {
  const [file, setFile] = useState<File | null>(null);
  const [name, setName] = useState("");
  const [note, setNote] = useState("");
  const upload = useMutation({
    mutationFn: async () => {
      const form = new FormData();
      if (file) form.append("file", file);
      if (withName) form.append("name", name);
      form.append("note", note);
      return send(form);
    },
    onSuccess: onSaved,
  });
  function submit(event: FormEvent) {
    event.preventDefault();
    upload.mutate();
  }
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title={title} description={hint}>
      <form className="stack" onSubmit={submit}>
        <Field label="File" type="file" accept={ACCEPT} required onChange={(e) => setFile(e.target.files?.[0] ?? null)}
          hint="PDF, PNG, JPEG, Word, Excel or AutoCAD drawing (.dwg), up to 50 MB." />
        {withName && <Field label="Name (optional)" value={name} onChange={(e) => setName(e.target.value)} maxLength={200}
          placeholder="The file's name" />}
        <Field label="Note (optional)" value={note} onChange={(e) => setNote(e.target.value)} maxLength={500} placeholder="Issued for construction" />
        {upload.isError && <Notice>{getApiError(upload.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={!file || upload.isPending}>{upload.isPending ? <><Spinner />Uploading…</> : "Upload"}</button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}

function VersionsPanel({ doc, base, token, onClose }: { doc: Doc; base: string; token: string; onClose: () => void }) {
  const query = useQuery({
    queryKey: ["document-versions", doc.id, doc.version],
    queryFn: async () => (await api.get<Version[]>(`${base}/${doc.id}/versions`, { headers: authHeaders(token) })).data,
  });
  const open = useMutation({
    mutationFn: async (v: Version) => {
      window.location.assign((await api.get<{ url: string }>(`${base}/${doc.id}/versions/${v.id}/link`, { headers: authHeaders(token) })).data.url);
    },
  });
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title={`Versions of ${doc.name}`}>
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      <ul className="team-list">
        {(query.data ?? []).map((v) => (
          <li key={v.id} className="team-row">
            <div className="person-text">
              <span className="cell-title">Version {v.version}{v.version === doc.version && " (latest)"}</span>
              <span className="cell-sub">{v.file_name} · {size(v.file_size)}</span>
              <span className="cell-sub">{formatDateTime(v.created_at)}{v.uploaded_by ? ` · ${v.uploaded_by}` : ""}{v.note ? ` · ${v.note}` : ""}</span>
            </div>
            <button type="button" className="btn btn-secondary btn-sm" disabled={open.isPending} onClick={() => open.mutate(v)}>Download</button>
          </li>
        ))}
      </ul>
      {open.isError && <Notice>{getApiError(open.error)}</Notice>}
    </SidePanel>
  );
}

function EditPanel({ doc, folders, base, token, onClose, onSaved }: {
  doc: Doc; folders: Folder[]; base: string; token: string; onClose: () => void; onSaved: (data: Listing) => void;
}) {
  const [name, setName] = useState(doc.name);
  const [folderId, setFolderId] = useState(folders.find((f) => f.documents.some((d) => d.id === doc.id))?.id ?? "");
  const save = useMutation({
    mutationFn: async () => (await api.patch<Listing>(`${base}/${doc.id}`, { name, folder_id: folderId }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title="Rename or move">
      <form className="stack" onSubmit={(e) => { e.preventDefault(); save.mutate(); }}>
        <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={200} required />
        <SelectField label="Folder" value={folderId} onChange={(e) => setFolderId(e.target.value)}>
          {folders.map((f) => <option key={f.id} value={f.id}>{f.name}</option>)}
        </SelectField>
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={save.isPending}>Save</button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}

function FolderPanel({ folder, base, token, onClose, onSaved }: {
  folder: Folder | null; base: string; token: string; onClose: () => void; onSaved: (data: Listing) => void;
}) {
  const [name, setName] = useState(folder?.name ?? "");
  const save = useMutation({
    mutationFn: async () => (folder
      ? await api.patch<Listing>(`${base}/folders/${folder.id}`, { name }, { headers: authHeaders(token) })
      : await api.post<Listing>(`${base}/folders`, { name }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title={folder ? "Rename folder" : "New folder"}>
      <form className="stack" onSubmit={(e) => { e.preventDefault(); save.mutate(); }}>
        <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={100} required placeholder="Surveys" />
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={save.isPending}>Save</button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}
