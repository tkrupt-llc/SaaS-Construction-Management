import { useCallback, useSyncExternalStore } from "react";

/** The signed-in app's address: /section/id/tab/... Each level of the page reads and sets its own
 *  part, so Back, Forward, refresh and shared links all land on the same screen.
 *  e.g. /projects/<project>/contracts/<contract>/invoices, /approvals/<request>, /payments */

const CHANGE = "app:route";
const listeners = new Set<() => void>();
const notify = () => listeners.forEach((l) => l());
window.addEventListener("popstate", notify);
window.addEventListener(CHANGE, notify);

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}

const path = () => location.pathname;

export function segments(): string[] {
  return path().split("/").filter(Boolean).map(decodeURIComponent);
}

/** Go to a path such as "/projects/123/bids". `replace` swaps the current history entry instead of adding one. */
export function navigate(to: string, replace = false) {
  if (to === location.pathname) return;
  history[replace ? "replaceState" : "pushState"]({}, "", to);
  window.dispatchEvent(new Event(CHANGE));
}

export function useSegments(): string[] {
  const current = useSyncExternalStore(subscribe, path);
  return current.split("/").filter(Boolean).map(decodeURIComponent);
}

/** One part of the address and its setter. Setting it keeps the parts before and drops the parts after
 *  (opening another project closes the contract that was open); undefined removes it. */
export function useSegment(index: number): [string | undefined, (value?: string | null, replace?: boolean) => void] {
  const parts = useSegments();
  const set = useCallback((value?: string | null, replace = false) => {
    const before = segments().slice(0, index);
    const next = value ? [...before, value] : before;
    navigate("/" + next.map(encodeURIComponent).join("/"), replace);
  }, [index]);
  return [parts[index], set];
}
