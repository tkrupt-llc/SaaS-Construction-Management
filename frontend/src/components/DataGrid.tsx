import { useMemo, useState, type ReactNode } from "react";
import {
  flexRender, getCoreRowModel, getFilteredRowModel, getSortedRowModel, useReactTable,
  type ColumnDef, type SortingState, type VisibilityState,
} from "@tanstack/react-table";
import * as Menu from "@radix-ui/react-dropdown-menu";
import { EmptyState, Icon, Notice, Spinner } from "./ui";

type CellValue = string | number | null | undefined;

/** One column of a grid. `value` feeds sorting, search and CSV export; `cell`
 *  renders it (defaults to the value). A column without `value` is display only. */
export type GridColumn<T> = {
  id: string;
  header: string;
  value?: (row: T) => CellValue;
  /** What the CSV shows, when it differs from `value` (e.g. a formatted date). */
  exportValue?: (row: T) => CellValue;
  cell?: (row: T) => ReactNode;
  align?: "right";
  width?: string;
  /** Columns that can be sorted, hidden and searched default to yes when they have a value. */
  sortable?: boolean;
  hideable?: boolean;
  searchable?: boolean;
};

/** The one table every list screen uses: search, sort, column choice, a frozen
 *  first column and a CSV export of exactly what is on screen. */
export function DataGrid<T>({
  data, columns, getRowId, searchText, title, description, filters, actions, searchPlaceholder = "Search",
  itemLabel = "rows", exportName, loading, error, emptyTitle, emptyDescription, selectedId, initialSort,
}: {
  data: T[];
  columns: GridColumn<T>[];
  getRowId: (row: T) => string;
  /** What the search box matches against; defaults to the searchable columns' values. */
  searchText?: (row: T) => string;
  title?: ReactNode;
  description?: ReactNode;
  /** Extra filter controls shown beside the search box. */
  filters?: ReactNode;
  /** Buttons at the right end of the toolbar. */
  actions?: ReactNode;
  searchPlaceholder?: string;
  itemLabel?: string;
  /** File name for the CSV export; no export button without it. */
  exportName?: string;
  loading?: boolean;
  error?: ReactNode;
  emptyTitle: string;
  emptyDescription?: string;
  selectedId?: string | null;
  initialSort?: { id: string; desc?: boolean };
}) {
  const [sorting, setSorting] = useState<SortingState>(initialSort ? [{ id: initialSort.id, desc: !!initialSort.desc }] : []);
  const [visibility, setVisibility] = useState<VisibilityState>({});
  const [search, setSearch] = useState("");

  const defs = useMemo<ColumnDef<T, CellValue>[]>(() => columns.map((column, index) => ({
    id: column.id,
    header: column.header,
    accessorFn: (row: T) => column.value?.(row) ?? null,
    cell: (info) => (column.cell ? column.cell(info.row.original) : (info.getValue() ?? "")),
    enableSorting: column.sortable ?? !!column.value,
    // The first column names the row, so it always stays.
    enableHiding: index > 0 && (column.hideable ?? !!column.value),
    enableGlobalFilter: column.searchable ?? !!column.value,
    sortUndefined: "last",
  })), [columns]);

  const table = useReactTable({
    data,
    columns: defs,
    getRowId,
    state: { sorting, columnVisibility: visibility, globalFilter: search },
    onSortingChange: setSorting,
    onColumnVisibilityChange: setVisibility,
    onGlobalFilterChange: setSearch,
    globalFilterFn: searchText
      ? (row, _columnId, query: string) => searchText(row.original).toLowerCase().includes(query.trim().toLowerCase())
      : "includesString",
    getCoreRowModel: getCoreRowModel(),
    getSortedRowModel: getSortedRowModel(),
    getFilteredRowModel: getFilteredRowModel(),
  });

  const byId = useMemo(() => new Map(columns.map((column) => [column.id, column])), [columns]);
  const rows = table.getRowModel().rows;
  const visibleColumns = table.getVisibleLeafColumns();
  const hideable = table.getAllLeafColumns().filter((column) => column.getCanHide());

  function exportCsv() {
    const exported = visibleColumns.map((column) => byId.get(column.id)!).filter((column) => column.value);
    const quote = (value: CellValue) => {
      const text = value === null || value === undefined ? "" : String(value);
      return /[",\n\r]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
    };
    const lines = [
      exported.map((column) => quote(column.header)).join(","),
      ...rows.map((row) => exported.map((column) => quote((column.exportValue ?? column.value)!(row.original))).join(",")),
    ];
    const url = URL.createObjectURL(new Blob([lines.join("\r\n")], { type: "text/csv;charset=utf-8" }));
    const link = document.createElement("a");
    link.href = url;
    link.download = `${exportName}.csv`;
    link.click();
    URL.revokeObjectURL(url);
  }

  return (
    <section className="card grid-card">
      {(title || description) && (
        <header className="card-header">
          <div>
            {title && <h2 className="card-title">{title}</h2>}
            {description && <p className="card-description">{description}</p>}
          </div>
        </header>
      )}
      <div className="grid-toolbar">
        <label className="grid-search">
          <Icon name="search" size={15} />
          <span className="sr-only">{searchPlaceholder}</span>
          <input className="input input-sm" type="search" value={search} placeholder={searchPlaceholder}
            onChange={(e) => setSearch(e.target.value)} />
        </label>
        {filters}
        <span className="grid-spacer" />
        {hideable.length > 0 && (
          <Menu.Root>
            <Menu.Trigger asChild>
              <button type="button" className="btn btn-secondary btn-sm"><Icon name="columns" size={14} />Columns</button>
            </Menu.Trigger>
            <Menu.Portal>
              <Menu.Content className="dropdown" align="end" sideOffset={6}>
                <Menu.Label className="dropdown-label">Show columns</Menu.Label>
                {hideable.map((column) => (
                  <Menu.CheckboxItem key={column.id} className="dropdown-item" checked={column.getIsVisible()}
                    onCheckedChange={(checked) => column.toggleVisibility(!!checked)}
                    onSelect={(event) => event.preventDefault()}>
                    <span className="dropdown-check" aria-hidden="true">
                      <Menu.ItemIndicator><Icon name="check" size={12} /></Menu.ItemIndicator>
                    </span>
                    {byId.get(column.id)!.header}
                  </Menu.CheckboxItem>
                ))}
              </Menu.Content>
            </Menu.Portal>
          </Menu.Root>
        )}
        {exportName && (
          <button type="button" className="btn btn-secondary btn-sm" onClick={exportCsv} disabled={!rows.length}>
            <Icon name="download" size={14} />Export CSV
          </button>
        )}
        {actions}
      </div>

      {loading && <div className="inline-loading padded"><Spinner />Loading…</div>}
      {!loading && error && <div className="padded"><Notice>{error}</Notice></div>}
      {!loading && !error && data.length === 0 && <EmptyState title={emptyTitle} description={emptyDescription} />}
      {!loading && !error && data.length > 0 && (
        <div className="table-wrap">
          <table className="table grid-table">
            <thead>
              {table.getHeaderGroups().map((group) => (
                <tr key={group.id}>
                  {group.headers.map((header, index) => {
                    const column = byId.get(header.column.id)!;
                    const sorted = header.column.getIsSorted();
                    return (
                      <th key={header.id} scope="col" style={column.width ? { width: column.width } : undefined}
                        className={[index === 0 ? "grid-sticky" : "", column.align === "right" ? "align-right" : ""].join(" ")}
                        aria-sort={sorted === "asc" ? "ascending" : sorted === "desc" ? "descending" : undefined}>
                        {header.column.getCanSort()
                          ? <button type="button" className="grid-sort" onClick={header.column.getToggleSortingHandler()}>
                              {column.header}
                              <span className="grid-sort-mark" aria-hidden="true">{sorted === "asc" ? "↑" : sorted === "desc" ? "↓" : ""}</span>
                            </button>
                          : column.header && <span>{column.header}</span>}
                      </th>
                    );
                  })}
                </tr>
              ))}
            </thead>
            <tbody>
              {rows.map((row) => (
                <tr key={row.id} className={row.id === selectedId ? "selected" : undefined}>
                  {row.getVisibleCells().map((cell, index) => (
                    <td key={cell.id}
                      className={[index === 0 ? "grid-sticky" : "", byId.get(cell.column.id)!.align === "right" ? "align-right" : ""].join(" ")}>
                      {flexRender(cell.column.columnDef.cell, cell.getContext())}
                    </td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
          {rows.length === 0 && <EmptyState title="Nothing matches" description="Try a different search or filter." />}
        </div>
      )}
      {!loading && !error && data.length > 0 && (
        <footer className="grid-footer">{rows.length === data.length ? `${data.length} ${itemLabel}` : `${rows.length} of ${data.length} ${itemLabel}`}</footer>
      )}
    </section>
  );
}
