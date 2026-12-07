import { useSyncExternalStore } from "react";
import * as Dialog from "@radix-ui/react-dialog";

/** A styled "Are you sure?" in place of the browser's confirm box. Call confirmAction() anywhere;
 *  the one <ConfirmHost /> in main.tsx shows it. Resolves true on the confirm button, false otherwise. */

type Ask = { title: string; detail?: string; confirm: string; danger: boolean; resolve: (ok: boolean) => void };

let current: Ask | null = null;
const listeners = new Set<() => void>();
const set = (next: Ask | null) => { current = next; listeners.forEach((l) => l()); };

export function confirmAction(title: string, { detail, confirm = "Confirm", danger = false }:
  { detail?: string; confirm?: string; danger?: boolean } = {}): Promise<boolean> {
  current?.resolve(false);
  return new Promise((resolve) => set({ title, detail, confirm, danger, resolve }));
}

/** For leaving a form with unsaved changes. */
export const confirmDiscard = () =>
  confirmAction("Discard your unsaved changes?", { confirm: "Discard", danger: true });

export function ConfirmHost() {
  const ask = useSyncExternalStore(
    (l) => { listeners.add(l); return () => { listeners.delete(l); }; },
    () => current,
  );
  const answer = (ok: boolean) => { ask?.resolve(ok); set(null); };
  return (
    <Dialog.Root open={!!ask} onOpenChange={(open) => { if (!open) answer(false); }}>
      <Dialog.Portal>
        <Dialog.Overlay className="sheet-overlay confirm-overlay" />
        <Dialog.Content className="sheet sheet-center confirm" role="alertdialog"
          {...(ask?.detail ? {} : { "aria-describedby": undefined })}>
          <div className="sheet-body">
            <Dialog.Title className="sheet-title">{ask?.title}</Dialog.Title>
            {ask?.detail && <Dialog.Description className="sheet-description">{ask.detail}</Dialog.Description>}
          </div>
          <footer className="sheet-footer">
            <button type="button" className="btn btn-secondary" onClick={() => answer(false)}>Cancel</button>
            <button type="button" className={ask?.danger ? "btn btn-danger" : "btn btn-primary"} autoFocus
              onClick={() => answer(true)}>{ask?.confirm}</button>
          </footer>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
