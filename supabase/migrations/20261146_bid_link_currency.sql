-- The vendor page's currency is the approved budget's; organizations have no currency column.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_open_bid_link(p_token_hash TEXT)
RETURNS JSONB AS $$
DECLARE
  i      public.bid_invitations := public.fn_bid_link_invitation(p_token_hash);
  p      public.bid_packages;
  v_open BOOLEAN;
BEGIN
  IF i.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO p FROM public.bid_packages WHERE id = i.bid_package_id;
  v_open := p.status = 'open' AND p.deadline > NOW();
  IF v_open AND i.status = 'sent' THEN
    UPDATE public.bid_invitations SET status = 'opened', opened_at = NOW() WHERE id = i.id AND status = 'sent';
  END IF;
  RETURN (SELECT jsonb_build_object(
            'organization_name', o.name, 'project_name', pr.name, 'vendor_name', v.company_name, 'package_name', p.name,
            'deadline', p.deadline, 'timezone', o.timezone,
            'status', CASE WHEN v_open THEN 'open' WHEN p.status = 'cancelled' THEN 'cancelled' ELSE 'closed' END,
            'currency', (SELECT b.currency FROM public.budgets b WHERE b.project_id = p.project_id AND b.status = 'approved'), 'my_bid', public.fn_vendor_bid(i.id))
          || CASE WHEN NOT v_open THEN '{}'::jsonb ELSE jsonb_build_object(
               'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id) ORDER BY k.code), '[]'::jsonb)
                           FROM public.bid_package_lines l JOIN public.budget_lines b ON b.id = l.budget_line_id
                           JOIN public.cost_codes k ON k.id = b.cost_code_id WHERE l.bid_package_id = p.id),
               'scope', p.scope, 'trade_name', t.name,
               'files', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size)
                                                   ORDER BY f.created_at), '[]'::jsonb)
                           FROM public.bid_package_files f WHERE f.bid_package_id = p.id)) END
            FROM public.organizations o
            JOIN public.projects pr ON pr.id = p.project_id
            JOIN public.vendors v ON v.id = i.vendor_id
            LEFT JOIN public.trades t ON t.id = p.trade_id
           WHERE o.id = i.organization_id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
