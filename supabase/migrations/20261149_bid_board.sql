-- Bids and vendors pages (option B, agreed 2026-11-27): the Bids page lists the packages on
-- every project the person can see, and a vendor's page lists the packages they were invited
-- to. Prices stay sealed: only an approved award's amount is shown.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_bid_board(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(x.row ORDER BY x.deadline NULLS LAST, x.created_at DESC), '[]'::jsonb)
    FROM (SELECT p.deadline, p.created_at, jsonb_build_object(
                   'id', p.id, 'project_id', p.project_id, 'project_name', pr.name, 'name', p.name, 'trade_name', t.name,
                   'status', CASE WHEN p.status = 'open' AND p.deadline <= NOW() THEN 'closed' ELSE p.status END,
                   'deadline', p.deadline, 'opened_at', p.opened_at, 'pricing', p.pricing,
                   'invited', (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = p.id),
                   'bids_received', (SELECT count(*) FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                                      WHERE i.bid_package_id = p.id AND NOT s.is_superseded AND NOT s.is_draft),
                   'budget', (SELECT COALESCE(sum(s.revised_amount), 0) FROM public.bid_package_lines l
                                JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id WHERE l.bid_package_id = p.id),
                   'award', public.fn_bid_award(p.id)) AS row
            FROM public.bid_packages p
            JOIN public.projects pr ON pr.id = p.project_id AND pr.deleted_at IS NULL
            LEFT JOIN public.trades t ON t.id = p.trade_id
           WHERE p.organization_id = p_organization_id
             AND public.fn_user_can_see_project(p_organization_id, p.project_id, p_actor)) x;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_vendor_bids(p_organization_id UUID, p_vendor_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'invitation_id', i.id, 'package_id', p.id, 'package_name', p.name, 'project_id', p.project_id, 'project_name', pr.name,
           'status', CASE WHEN p.status = 'open' AND p.deadline <= NOW() THEN 'closed' ELSE p.status END,
           'deadline', p.deadline, 'sent_at', i.sent_at, 'opened_at', i.opened_at,
           'submitted_at', (SELECT s.submitted_at FROM public.bid_submissions s
                             WHERE s.bid_invitation_id = i.id AND NOT s.is_superseded AND NOT s.is_draft),
           'won', a.id IS NOT NULL, 'award_amount', a.award_amount)
           ORDER BY i.sent_at DESC NULLS LAST, p.created_at DESC), '[]'::jsonb)
    FROM public.bid_invitations i
    JOIN public.bid_packages p ON p.id = i.bid_package_id
    JOIN public.projects pr ON pr.id = p.project_id AND pr.deleted_at IS NULL
    LEFT JOIN public.awards a ON a.bid_package_id = p.id AND a.vendor_id = i.vendor_id AND a.status = 'awarded'
   WHERE i.organization_id = p_organization_id AND i.vendor_id = p_vendor_id
     AND public.fn_user_can_see_project(p_organization_id, p.project_id, p_actor);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_bid_board(UUID, UUID), public.fn_vendor_bids(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_bid_board(UUID, UUID), public.fn_vendor_bids(UUID, UUID, UUID) TO service_role;

COMMIT;
