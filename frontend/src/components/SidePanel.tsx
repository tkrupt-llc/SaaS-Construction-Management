import type { ReactNode } from "react";
import * as Dialog from "@radix-ui/react-dialog";
import { Icon } from "./ui";

/** Record details and forms open beside the list, so people keep their place.
 *  center: a pop-up in the middle of the screen instead, for short forms that once opened inline;
 *  wide: a wider centred pop-up, for forms with a table (an invoice).
 *  Radix Dialog handles focus, Escape and screen-reader labelling. */
export function SidePanel({ open, onOpenChange, title, description, footer, children, center, wide }: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: ReactNode;
  description?: ReactNode;
  footer?: ReactNode;
  children: ReactNode;
  center?: boolean;
  wide?: boolean;
}) {
  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Overlay className="sheet-overlay" />
        <Dialog.Content className={wide ? "sheet sheet-center sheet-wide" : center ? "sheet sheet-center" : "sheet"} {...(description ? {} : { "aria-describedby": undefined })}>
          <header className="sheet-header">
            <div className="sheet-heading">
              <Dialog.Title className="sheet-title">{title}</Dialog.Title>
              {description && <Dialog.Description className="sheet-description">{description}</Dialog.Description>}
            </div>
            <Dialog.Close asChild>
              <button type="button" className="icon-btn" aria-label="Close"><Icon name="x" /></button>
            </Dialog.Close>
          </header>
          <div className="sheet-body">{children}</div>
          {footer && <footer className="sheet-footer">{footer}</footer>}
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
