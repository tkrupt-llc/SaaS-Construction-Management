import { useEffect, useRef, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type AppNotification, type Organization } from "../lib/api";
import { useNotifications, useUnreadCount } from "../lib/queries";
import { formatDateTime } from "../lib/format";
import { Icon, Spinner } from "./ui";
import { navigate } from "../lib/route";

/** The bell in the top bar: unread count, the latest notifications, and a link
 *  to what each one is about. */
export function NotificationsBell({ organization, token, onOpenRequest }: {
  organization: Organization; token: string; onOpenRequest: (requestId: string) => void;
}) {
  const queryClient = useQueryClient();
  const [open, setOpen] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  const unread = useUnreadCount(token, organization.id).data ?? 0;
  const list = useNotifications(token, organization.id, open);

  useEffect(() => {
    if (!open) return;
    const onPointer = (event: MouseEvent) => { if (!ref.current?.contains(event.target as Node)) setOpen(false); };
    const onKey = (event: KeyboardEvent) => { if (event.key === "Escape") setOpen(false); };
    document.addEventListener("mousedown", onPointer);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("mousedown", onPointer);
      document.removeEventListener("keydown", onKey);
    };
  }, [open]);

  const refresh = () => {
    queryClient.invalidateQueries({ queryKey: ["notifications", organization.id] });
    queryClient.invalidateQueries({ queryKey: ["notifications-unread", organization.id] });
  };
  const markRead = useMutation({
    mutationFn: async (id: string) => { await api.post(`/notifications/${id}/read`, {}, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const markAll = useMutation({
    mutationFn: async () => { await api.post("/notifications/read-all", {}, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });

  const choose = (item: AppNotification) => {
    if (!item.is_read) markRead.mutate(item.id);
    if (item.reference_type === "approval_run" && item.reference_id) onOpenRequest(item.reference_id);
    if (item.reference_type === "project" && item.reference_id) navigate(`/projects/${item.reference_id}`);
    setOpen(false);
  };

  return (
    <div className="bell" ref={ref}>
      <button type="button" className="icon-btn" aria-haspopup="menu" aria-expanded={open}
        aria-label={unread ? `Notifications, ${unread} unread` : "Notifications"} title="Notifications"
        onClick={() => setOpen(!open)}>
        <Icon name="bell" />
        {unread > 0 && <span className="bell-badge" aria-hidden="true">{unread > 99 ? "99+" : unread}</span>}
      </button>
      {open && (
        <div className="menu" role="menu">
          <div className="menu-label bell-head">
            <span>Notifications</span>
            {unread > 0 && (
              <button type="button" className="link-btn" disabled={markAll.isPending} onClick={() => markAll.mutate()}>
                Mark all read
              </button>
            )}
          </div>
          {list.isLoading && <div className="bell-empty"><Spinner />Loading…</div>}
          {list.isError && <div className="menu-error">{getApiError(list.error)}</div>}
          {list.data?.length === 0 && <div className="bell-empty">Nothing yet. Approval reminders appear here.</div>}
          {list.data?.map((item) => (
            <button key={item.id} type="button" role="menuitem" className={`menu-item${item.is_read ? "" : " unread"}`}
              onClick={() => choose(item)}>
              <span className="menu-item-text">
                <span>{item.title}</span>
                <small>{formatDateTime(item.created_at)}</small>
              </span>
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
