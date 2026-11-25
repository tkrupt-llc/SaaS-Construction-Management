import { useMutation, useQuery } from "@tanstack/react-query";
import { api, getApiError } from "../lib/api";
import { CenteredScreen, Detail, Notice, Spinner } from "../components/ui";

type VendorBid = {
  organization_name: string; project_name: string; vendor_name: string; package_name: string;
  deadline: string; timezone: string; status: "open" | "closed" | "cancelled";
  scope?: string; trade_name?: string | null; files?: { id: string; file_name: string; file_size: number }[];
};

/** Task 8.4: what an invited vendor sees, without an account. */
export function VendorBidPage({ token }: { token: string }) {
  const query = useQuery({
    queryKey: ["vendor-bid", token],
    queryFn: async () => (await api.post<VendorBid>("/vendor-bids/open", { token })).data,
    retry: false,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.post<{ url: string }>(`/vendor-bids/files/${id}`, { token })).data.url);
    },
  });
  const bid = query.data;
  if (query.isLoading) return <CenteredScreen><div className="inline-loading"><Spinner />Loading…</div></CenteredScreen>;
  if (!bid) {
    return <CenteredScreen><h1 className="screen-title">We couldn’t open this bid</h1><Notice>{getApiError(query.error)}</Notice></CenteredScreen>;
  }
  const due = new Date(bid.deadline).toLocaleString(undefined, {
    timeZone: bid.timezone, month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit", timeZoneName: "short",
  });
  return (
    <CenteredScreen>
      <h1 className="screen-title">{bid.package_name}</h1>
      <p className="screen-subtitle">{bid.organization_name} · {bid.project_name}</p>
      {bid.status === "closed" && <Notice tone="info">The deadline for this bid has passed. Contact {bid.organization_name} with any questions.</Notice>}
      {bid.status === "cancelled" && <Notice tone="info">{bid.organization_name} cancelled this bid. You do not need to do anything.</Notice>}
      {bid.status === "open" && (
        <div className="stack">
          <dl className="details">
            <Detail label="Invited" value={bid.vendor_name} />
            <Detail label="Bids due" value={due} />
            {bid.trade_name && <Detail label="Trade" value={bid.trade_name} />}
            <Detail label="Scope of work" value={<span className="pre-line">{bid.scope}</span>} />
          </dl>
          <h3>Files</h3>
          {bid.files?.length === 0 && <p className="field-hint">No files.</p>}
          <ul className="team-list">
            {bid.files?.map((f) => (
              <li key={f.id} className="team-row">
                <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(f.id)}>{f.file_name}</button>
                <span className="cell-sub">{Math.max(1, Math.round(f.file_size / 1024))} KB</span>
              </li>
            ))}
          </ul>
          {open.isError && <Notice>{getApiError(open.error)}</Notice>}
        </div>
      )}
    </CenteredScreen>
  );
}
