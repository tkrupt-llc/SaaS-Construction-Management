import type { InputHTMLAttributes, ReactNode, SelectHTMLAttributes } from "react";
import { initials } from "../lib/format";

export type IconName =
  | "home" | "building" | "users" | "check" | "copy" | "logout"
  | "chevrons" | "info" | "alert" | "arrowRight" | "mail" | "file" | "layers" | "shield" | "plus" | "minus" | "lock"
  | "search" | "x" | "columns" | "download" | "inbox" | "bell" | "folder" | "card";

const iconPaths: Record<IconName, ReactNode> = {
  home: <><path d="M3 10.5 12 3l9 7.5" /><path d="M5 9.5V21h14V9.5" /><path d="M10 21v-6h4v6" /></>,
  building: <><rect x="4" y="3" width="16" height="18" rx="1.5" /><path d="M9 7h1m4 0h1M9 11h1m4 0h1M9 15h1m4 0h1M10 21v-3h4v3" /></>,
  users: <><path d="M16 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2" /><circle cx="10" cy="7" r="4" /><path d="M20 21v-2a4 4 0 0 0-3-3.87M16 3.13a4 4 0 0 1 0 7.75" /></>,
  check: <path d="m5 12 4.5 4.5L19 7" />,
  copy: <><rect x="8" y="8" width="12" height="12" rx="2" /><path d="M16 8V5a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v9a2 2 0 0 0 2 2h3" /></>,
  logout: <><path d="M15 17l5-5-5-5M20 12H9" /><path d="M12 3H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h7" /></>,
  chevrons: <path d="m8 9 4-4 4 4M8 15l4 4 4-4" />,
  info: <><circle cx="12" cy="12" r="9" /><path d="M12 11v5M12 8h.01" /></>,
  alert: <><circle cx="12" cy="12" r="9" /><path d="M12 8v5M12 16h.01" /></>,
  arrowRight: <path d="M5 12h14M13 6l6 6-6 6" />,
  mail: <><rect x="3" y="5" width="18" height="14" rx="2" /><path d="m3 7 9 6 9-6" /></>,
  file: <><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z" /><path d="M14 3v5h5M9 13h6M9 17h4" /></>,
  layers: <><path d="m12 3 9 5-9 5-9-5 9-5Z" /><path d="m3 13 9 5 9-5" /></>,
  shield: <><path d="M12 3 5 6v5c0 4.5 3 8.5 7 10 4-1.5 7-5.5 7-10V6z" /><path d="m9 12 2 2 4-4" /></>,
  plus: <path d="M12 5v14M5 12h14" />,
  minus: <path d="M6 12h12" />,
  lock: <><rect x="4" y="11" width="16" height="10" rx="2" /><path d="M8 11V7a4 4 0 0 1 8 0v4" /></>,
  search: <><circle cx="11" cy="11" r="7" /><path d="m20 20-3.5-3.5" /></>,
  x: <path d="M6 6l12 12M18 6 6 18" />,
  columns: <path d="M4 5h16M4 12h16M4 19h16" />,
  download: <path d="M12 4v11M7 10l5 5 5-5M5 20h14" />,
  folder: <path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z" />,
  bell: <><path d="M6 8a6 6 0 0 1 12 0c0 7 3 9 3 9H3s3-2 3-9" /><path d="M10.3 21a1.94 1.94 0 0 0 3.4 0" /></>,
  card: <><rect x="3" y="5" width="18" height="14" rx="2" /><path d="M3 10h18M7 15h3" /></>,
  inbox: <><path d="M3 13h5l1.5 3h5L16 13h5" /><path d="M5.5 5h13L21 13v5a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-5z" /></>,
};

export function Icon({ name, size = 16 }: { name: IconName; size?: number }) {
  return (
    <svg aria-hidden="true" width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor"
      strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" className="icon">
      {iconPaths[name]}
    </svg>
  );
}

export function BrandMark({ inverse }: { inverse?: boolean }) {
  return (
    <span className={inverse ? "brand brand-inverse" : "brand"}>
      <span className="brand-mark" aria-hidden="true">BV</span>
      <span className="brand-name">Bid &amp; Vendor Management</span>
    </span>
  );
}

export function Field({ label, hint, ...props }: { label: string; hint?: ReactNode } & InputHTMLAttributes<HTMLInputElement>) {
  return (
    <label className="field">
      <span className="field-label">{label}</span>
      <input className="input" {...props} />
      {hint && <span className="field-hint">{hint}</span>}
    </label>
  );
}

export function SelectField({ label, hint, children, ...props }: { label: string; hint?: ReactNode; children: ReactNode } & SelectHTMLAttributes<HTMLSelectElement>) {
  return (
    <label className="field">
      <span className="field-label">{label}</span>
      <select className="input select" {...props}>{children}</select>
      {hint && <span className="field-hint">{hint}</span>}
    </label>
  );
}

export function Notice({ children, tone = "error" }: { children: ReactNode; tone?: "error" | "success" | "info" }) {
  const icon: IconName = tone === "success" ? "check" : tone === "info" ? "info" : "alert";
  return (
    <div className={`notice notice-${tone}`} role={tone === "error" ? "alert" : "status"}>
      <Icon name={icon} />
      <div>{children}</div>
    </div>
  );
}

export function Card({ title, description, actions, footer, flush, children }: {
  title?: ReactNode; description?: ReactNode; actions?: ReactNode; footer?: ReactNode; flush?: boolean; children: ReactNode;
}) {
  return (
    <section className="card">
      {(title || actions) && (
        <header className="card-header">
          <div>
            {title && <h2 className="card-title">{title}</h2>}
            {description && <p className="card-description">{description}</p>}
          </div>
          {actions && <div className="card-actions">{actions}</div>}
        </header>
      )}
      <div className={flush ? "card-body card-body-flush" : "card-body"}>{children}</div>
      {footer && <footer className="card-footer">{footer}</footer>}
    </section>
  );
}

export function Badge({ children, tone = "neutral" }: { children: ReactNode; tone?: "neutral" | "primary" | "success" }) {
  return <span className={`badge badge-${tone}`}>{children}</span>;
}

/** One colour meaning everywhere: grey draft, blue in review, amber needs action,
 *  green done, red rejected. */
export type ChipTone = "grey" | "blue" | "amber" | "green" | "red";

export function StatusChip({ tone, children }: { tone: ChipTone; children: ReactNode }) {
  return <span className={`chip chip-${tone}`}><span className="chip-dot" aria-hidden="true" />{children}</span>;
}

/** Title row of a page, with its primary action on the right. */
export function PageHeader({ title, description, actions }: { title: string; description?: ReactNode; actions?: ReactNode }) {
  return (
    <header className="page-header">
      <div>
        <h1>{title}</h1>
        {description && <p>{description}</p>}
      </div>
      {actions && <div className="page-actions">{actions}</div>}
    </header>
  );
}

export function RoleBadge({ role, name }: { role: string; name: string }) {
  return <Badge tone={role === "admin" ? "primary" : "neutral"}>{name}</Badge>;
}

export function Avatar({ name, square, size = "md" }: { name: string; square?: boolean; size?: "sm" | "md" | "lg" }) {
  return <span className={`avatar avatar-${size}${square ? " avatar-square" : ""}`} aria-hidden="true">{initials(name)}</span>;
}

export function Spinner() {
  return <span className="spinner" aria-hidden="true" />;
}

export function EmptyState({ title, description }: { title: string; description?: string }) {
  return (
    <div className="empty-state">
      <p className="empty-title">{title}</p>
      {description && <p className="empty-description">{description}</p>}
    </div>
  );
}

/** A centered single-card page used for auth-adjacent and status screens. */
export function CenteredScreen({ children }: { children: ReactNode }) {
  return (
    <div className="centered-screen">
      <div className="centered-container">
        <div className="centered-brand"><BrandMark /></div>
        <div className="centered-card">{children}</div>
      </div>
    </div>
  );
}

/** One row of a read-only details list (<dl className="details">); empty values show "Not set". */
export function Detail({ label, value, mono }: { label: string; value: ReactNode; mono?: boolean }) {
  return (
    <div className="details-row">
      <dt>{label}</dt>
      <dd className={mono ? "mono" : ""}>{value || <span className="muted">Not set</span>}</dd>
    </div>
  );
}
