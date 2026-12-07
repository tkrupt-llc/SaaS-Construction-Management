export const MONTHS = [
  "January", "February", "March", "April", "May", "June",
  "July", "August", "September", "October", "November", "December",
];

/** A plain date ("2026-12-01") is read as noon local time: read as UTC midnight it shows the day before
 *  anywhere west of London. Timestamps are shown in local time as they are. */
export function formatDate(iso: string): string {
  const when = /^\d{4}-\d{2}-\d{2}$/.test(iso) ? `${iso}T12:00:00` : iso;
  return new Date(when).toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
}

export function initials(name: string): string {
  const words = name.replace(/@.*/, "").split(/[\s._-]+/).filter(Boolean);
  const letters = words.length > 1 ? words[0][0] + words[1][0] : (words[0] ?? "?").slice(0, 2);
  return letters.toUpperCase();
}

export function slugify(value: string): string {
  return value.toLowerCase().trim().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
}

/** Live input cleanup for slug fields: lowercase, spaces and symbols become a
 *  single hyphen. Edge hyphens are kept so typing "acme-" still works; strip
 *  them on submit. */
export function normalizeSlugInput(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/-{2,}/g, "-");
}

export function browserTimezone(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  } catch {
    return "UTC";
  }
}

const ALL_TIMEZONES: string[] = (() => {
  try {
    return Intl.supportedValuesOf("timeZone");
  } catch {
    return [];
  }
})();

/** IANA zones for a select, always including UTC and the current value. */
export function timezoneOptions(current: string): string[] {
  return Array.from(new Set(["UTC", ...ALL_TIMEZONES, current].filter(Boolean))).sort();
}

const ALL_CURRENCIES: string[] = (() => {
  try {
    return Intl.supportedValuesOf("currency");
  } catch {
    return ["USD", "EUR", "GBP"];
  }
})();

/** ISO 4217 codes for a select, always including the current value. */
export function currencyOptions(current: string): { code: string; label: string }[] {
  let names: Intl.DisplayNames | null = null;
  try {
    names = new Intl.DisplayNames(undefined, { type: "currency" });
  } catch {
    names = null;
  }
  return Array.from(new Set([...ALL_CURRENCIES, current].filter(Boolean))).sort().map((code) => ({
    code,
    label: names?.of(code) ? `${code} · ${names.of(code)}` : code,
  }));
}

export function formatDateTime(iso: string): string {
  return new Date(iso).toLocaleString(undefined, { month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit" });
}

export function formatMoney(amount: number | null | undefined, currency: string): string {
  if (amount === null || amount === undefined) return "—";
  try {
    return new Intl.NumberFormat(undefined, { style: "currency", currency }).format(amount);
  } catch {
    return amount.toFixed(2);
  }
}
