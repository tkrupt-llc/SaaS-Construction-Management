import { useState, type ChangeEvent, type ReactNode } from "react";
import axios from "axios";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ImportResult, type ImportRow } from "../lib/api";
import { Icon, Notice, Spinner } from "./ui";
import { SidePanel } from "./SidePanel";

const ACTION_LABEL = { add: "Add", update: "Update", skip: "Skip" } as const;
const plural = (n: number, noun: string) => `${n} ${noun}${n === 1 ? "" : "s"}`;

type ImportKind = { title: string; noun: string; path: string; description: string; columns: [string, (row: ImportRow) => ReactNode][]; refresh: string[] };

export const COST_CODE_IMPORT: ImportKind = {
  title: "Import cost codes", noun: "code", path: "/cost-codes/import", refresh: ["cost-codes", "project-cost-codes"],
  description: "Columns: Code, Name, Parent code (blank for a top-level code) and Active (yes or no). Codes are matched by code: a match is updated, a new code is added. Nothing is deleted.",
  columns: [["Code", (r) => <span className="code-num">{r.code}</span>], ["Name", (r) => r.name]],
};

export const VENDOR_IMPORT: ImportKind = {
  title: "Import vendors", noun: "vendor", path: "/vendors/import", refresh: ["vendors", "trades"],
  description: "Only Company name is required. Put several trades in one cell with commas. Vendors already on your list are skipped, and rows with the same company become one vendor with several contacts.",
  columns: [["Company", (r) => r.name], ["Contact", (r) => r.contact]],
};

/** Choose a spreadsheet, see what it would do row by row, then import it: all of it, or nothing. */
export function ImportPanel({ kind, open, organizationId, token, onClose }: {
  kind: ImportKind; open: boolean; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [file, setFile] = useState<File | null>(null);
  const [preview, setPreview] = useState<ImportResult | null>(null);
  const send = async (path: string, chosen: File) => {
    const form = new FormData();
    form.append("file", chosen);
    return (await api.post<ImportResult>(path, form, {
      headers: { ...authHeaders(token), "Content-Type": "multipart/form-data" },
    })).data;
  };
  const check = useMutation({
    mutationFn: (chosen: File) => send(`${kind.path}/preview`, chosen),
    onSuccess: setPreview,
  });
  const apply = useMutation({
    mutationFn: () => send(kind.path, file!),
    onSuccess: () => {
      for (const key of kind.refresh) queryClient.invalidateQueries({ queryKey: [key, organizationId] });
      onClose();
    },
    onError: (error) => {   // rows changed since the preview: show the new results
      if (axios.isAxiosError(error) && error.response?.status === 422 && typeof error.response.data?.detail === "object") {
        setPreview(error.response.data.detail as ImportResult);
      }
    },
  });
  const template = useMutation({
    mutationFn: async () => {
      const response = await api.get<Blob>(`${kind.path}/template`, { headers: authHeaders(token), responseType: "blob" });
      const url = URL.createObjectURL(response.data);
      const link = document.createElement("a");
      link.href = url;
      link.download = `${kind.noun === "vendor" ? "vendors" : "cost-codes"}-template.xlsx`;
      link.click();
      URL.revokeObjectURL(url);
    },
  });
  const choose = (event: ChangeEvent<HTMLInputElement>) => {
    const chosen = event.target.files?.[0] ?? null;
    setFile(chosen);
    setPreview(null);
    if (chosen) check.mutate(chosen);
  };
  const changes = preview ? preview.added + (preview.updated ?? 0) : 0;

  return (
    <SidePanel wide open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={kind.title} description={kind.description}
      footer={(
        <>
          <button type="button" className="btn btn-ghost" onClick={() => template.mutate()} disabled={template.isPending}>
            <Icon name="download" size={16} />Download template
          </button>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={apply.isPending}>Cancel</button>
          <button type="button" className="btn btn-primary" disabled={!preview || preview.errors > 0 || changes === 0 || apply.isPending}
            onClick={() => apply.mutate()}>
            {apply.isPending ? <><Spinner />Importing…</> : `Import ${plural(changes, kind.noun)}`}
          </button>
        </>
      )}>
      <div className="stack">
        <label className="field">
          <span className="field-label">Spreadsheet (.xlsx or .csv, up to 2,000 rows)</span>
          <input type="file" accept=".xlsx,.csv" onChange={choose} />
        </label>
        {check.isPending && <div className="inline-loading"><Spinner />Checking the file…</div>}
        {check.isError && <Notice>{getApiError(check.error)}</Notice>}
        {template.isError && <Notice>{getApiError(template.error)}</Notice>}
        {apply.isError && !(axios.isAxiosError(apply.error) && typeof apply.error.response?.data?.detail === "object")
          && <Notice>{getApiError(apply.error)}</Notice>}
        {preview && (
          <>
            <Notice tone={preview.errors ? "error" : "info"}>
              {preview.errors
                ? `${plural(preview.errors, "row")} ${preview.errors === 1 ? "has an error" : "have errors"}. Fix the file and choose it again: nothing is imported while any row has an error.`
                : [`${preview.added} to add`, preview.updated && `${preview.updated} to update`,
                    preview.skipped && `${plural(preview.skipped, "row")} already on your list`].filter(Boolean).join(", ") + "."}
            </Notice>
            <div className="table-wrap">
              <table className="table">
                <thead><tr><th>Row</th>{kind.columns.map(([title]) => <th key={title}>{title}</th>)}<th>Action</th></tr></thead>
                <tbody>
                  {preview.rows.map((r) => (
                    <tr key={r.row_number}>
                      <td>{r.row_number}</td>
                      {kind.columns.map(([title, cell]) => <td key={title}>{cell(r)}</td>)}
                      <td>
                        {r.action === "error" ? <span className="text-danger">{r.error}</span> : ACTION_LABEL[r.action]}
                        {r.note && <span className="cell-sub">{r.note}</span>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
      </div>
    </SidePanel>
  );
}
