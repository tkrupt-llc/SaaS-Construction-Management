import type { ChipTone } from "../components/ui";
import type { BidPackage } from "../lib/api";

/** How a bid package's status reads, everywhere it is shown. */
export const BID_STATUS: Record<BidPackage["status"], { label: string; tone: ChipTone }> = {
  draft: { label: "Draft", tone: "grey" },
  open: { label: "Open", tone: "blue" },
  closed: { label: "Closed", tone: "amber" },
  evaluating: { label: "Evaluating", tone: "amber" },
  awarded: { label: "Awarded", tone: "green" },
  cancelled: { label: "Cancelled", tone: "red" },
};
