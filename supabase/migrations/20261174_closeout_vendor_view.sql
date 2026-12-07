-- Task 10.3 follow-up: on the vendor's link, a closed contract shows as closed and offers no new invoice.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_open_contract_link(p_token_hash TEXT)
RETURNS JSONB AS $$
DECLARE
  c public.contracts := public.fn_contract_link_contract(p_token_hash);
  j JSONB;
BEGIN
  IF c.id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.contract_links SET opened_at = COALESCE(opened_at, NOW()) WHERE token_hash = p_token_hash;
  j := public.fn_contract_json(c.id, FALSE);
  RETURN jsonb_build_object(
           'organization_name', o.name, 'project_name', p.name, 'timezone', o.timezone,
           'contract_number', c.contract_number, 'contract_type', c.contract_type, 'title', c.title, 'scope', c.scope,
           'vendor_name', j ->> 'vendor_name', 'currency', c.currency, 'amount', c.contract_amount,
           'original_amount', c.original_contract_amount, 'retention_rate', c.retention_rate,
           'payment_terms_days', c.payment_terms_days, 'warranty_months', c.warranty_months,
           'delay_penalty_per_day', c.delay_penalty_per_day, 'start_date', c.start_date, 'end_date', c.end_date,
           'signed_at', c.signed_at,
           'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_id', x ->> 'line_id', 'label', x ->> 'label',
                                                                  'amount', (x ->> 'amount')::numeric)), '[]'::jsonb)
                       FROM jsonb_array_elements(j -> 'lines') x WHERE (x ->> 'amount')::numeric > 0),
           'milestones', (SELECT COALESCE(jsonb_agg(x - 'done_by'), '[]'::jsonb)
                            FROM jsonb_array_elements(public.fn_contract_milestones(c.id)) x),
           'billing', public.fn_contract_billing_json(c.id),
           'invoices', public.fn_contract_invoices(c.id, FALSE),
           'invoice_totals', public.fn_contract_invoice_totals(c.id),
           'status', c.status,
           'can_invoice', c.status = 'executed' AND NOT EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                                         AND status IN ('submitted', 'on_hold')),
           'files', j -> 'files',
           'package_files', j -> 'package_files',
           'change_orders', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                     'code', co.change_order_code, 'title', co.title, 'description', co.description,
                                     'amount', co.amount_change, 'decided_at', co.decided_at) ORDER BY co.decided_at), '[]'::jsonb)
                               FROM public.change_orders co WHERE co.contract_id = c.id AND co.status = 'approved'))
    FROM public.organizations o, public.projects p
   WHERE o.id = c.organization_id AND p.id = c.project_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
