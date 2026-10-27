import type { ReactNode } from "react";
import * as Dialog from "@radix-ui/react-dialog";
import { Command } from "cmdk";
import { Icon } from "./ui";

export type CommandItem = {
  id: string;
  group: string;
  label: string;
  meta?: string;
  /** Extra words that should find this item, such as an email address. */
  keywords?: string[];
  icon: ReactNode;
  run: () => void;
};

/** Search-everything: pages and records by name. Each module adds its own
 *  records (projects, vendors, contracts, invoices) as it is built. */
export function CommandBar({ open, onOpenChange, items }: {
  open: boolean; onOpenChange: (open: boolean) => void; items: CommandItem[];
}) {
  const groups = [...new Set(items.map((item) => item.group))];
  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Overlay className="cmd-overlay" />
        <Dialog.Content className="cmd" aria-describedby={undefined}>
          <Dialog.Title className="sr-only">Search or jump to</Dialog.Title>
          <Command label="Search or jump to" loop>
            <div className="cmd-input-row">
              <Icon name="search" size={18} />
              <Command.Input className="cmd-input" placeholder="Search pages, members and roles…" />
              <kbd className="kbd">Esc</kbd>
            </div>
            <Command.List className="cmd-list">
              <Command.Empty className="cmd-empty">
                Nothing matches. Projects, vendors, contracts and invoices appear here as each phase adds them.
              </Command.Empty>
              {groups.map((group) => (
                <Command.Group key={group} heading={group} className="cmd-group">
                  {items.filter((item) => item.group === group).map((item) => (
                    <Command.Item key={item.id} value={item.id} keywords={[item.label, ...(item.meta ? [item.meta] : []), ...(item.keywords ?? [])]}
                      className="cmd-item" onSelect={() => { onOpenChange(false); item.run(); }}>
                      <span className="cmd-item-icon" aria-hidden="true">{item.icon}</span>
                      <span className="cmd-item-label">{item.label}</span>
                      {item.meta && <span className="cmd-item-meta">{item.meta}</span>}
                    </Command.Item>
                  ))}
                </Command.Group>
              ))}
            </Command.List>
          </Command>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
