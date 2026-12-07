-- Phase 9, task 5: payments against approved invoices.
-- The payments table, its overpayment check and the invoice status sync (Approved → Partly paid → Paid)
-- come from the original schema. This adds the Manage payments permission, recording and undoing a
-- payment, the expired-insurance block, the Payments list and the vendor's payment email.
-- Money moves outside the app; a payment here is the record of it.
BEGIN;

INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('payments.manage', 'Finance', 'Manage payments',
   'See invoices approved for payment and record or undo payments, on every project.', 115);
INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
SELECT r.id, r.organization_id, 'payments.manage' FROM public.roles r WHERE r.key IN ('admin', 'finance_manager')
ON CONFLICT DO NOTHING;

ALTER TABLE public.payments ADD COLUMN payment_proof_name VARCHAR(255);

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('payment-files', 'payment-files', FALSE, 26214400)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

-- 20261152's function plus Manage payments for the Finance Manager.
CREATE OR REPLACE FUNCTION public.fn_seed_starter_roles(p_organization_id UUID)
RETURNS VOID AS $$
  WITH starter(key, name, description, sort_order) AS (
    VALUES ('executive', 'Executive', 'Oversees every project; read-only by default.', 1),
           ('development_manager', 'Development Manager', 'Starts and develops projects.', 2),
           ('procurement_manager', 'Procurement Manager', 'Runs bidding and vendor selection.', 3),
           ('cost_controller', 'Cost Controller/QS', 'Owns the cost structure and cost control.', 4),
           ('finance_manager', 'Finance Manager', 'Reviews invoices and payments.', 5),
           ('site_engineer', 'Site Engineer', 'Works on the projects they are assigned to.', 6),
           ('auditor', 'Auditor', 'Read-only access, including audit history.', 7)
  ), grants(role_key, permission_key) AS (
    VALUES ('executive', 'members.view'), ('executive', 'projects.view_all'), ('executive', 'audit.view'),
           ('development_manager', 'members.view'), ('development_manager', 'projects.view_all'),
           ('development_manager', 'projects.create'),
           ('procurement_manager', 'members.view'), ('procurement_manager', 'projects.view_all'),
           ('procurement_manager', 'vendors.manage'), ('procurement_manager', 'templates.manage'),
           ('cost_controller', 'members.view'), ('cost_controller', 'projects.view_all'),
           ('cost_controller', 'cost_codes.manage'),
           ('finance_manager', 'members.view'), ('finance_manager', 'projects.view_all'),
           ('finance_manager', 'cost_codes.manage'), ('finance_manager', 'payments.manage'),
           ('site_engineer', 'members.view'),
           ('auditor', 'members.view'), ('auditor', 'projects.view_all'), ('auditor', 'audit.view')
  ), added AS (
    INSERT INTO public.roles (organization_id, key, name, description, is_system)
    SELECT p_organization_id, s.key, s.name, s.description, FALSE
      FROM starter s
     WHERE NOT EXISTS (SELECT 1 FROM public.roles r
                        WHERE r.organization_id = p_organization_id
                          AND (r.key = s.key OR lower(r.name) = lower(s.name)))
     ORDER BY s.sort_order
    RETURNING id, organization_id, key
  )
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT a.id, a.organization_id, g.permission_key
    FROM added a JOIN grants g ON g.role_key = a.key
    JOIN public.permissions p ON p.key = g.permission_key
  ON CONFLICT DO NOTHING;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- What is owed on an invoice: the approved amount less confirmed payments.
CREATE OR REPLACE FUNCTION public.fn_invoice_paid(p_invoice_id UUID)
RETURNS NUMERIC AS $$
  SELECT COALESCE(sum(amount_paid), 0) FROM public.payments WHERE invoice_id = p_invoice_id AND status = 'confirmed';
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The Payments list: invoices to pay (oldest due first) and the payments made (newest first).
CREATE OR REPLACE FUNCTION public.fn_payments_overview(p_organization_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'currency', (SELECT currency FROM public.organization_settings WHERE organization_id = p_organization_id),
    'to_pay', (
      SELECT COALESCE(jsonb_agg(x ORDER BY x ->> 'due_date' NULLS LAST, x ->> 'code'), '[]'::jsonb) FROM (
        SELECT jsonb_build_object(
                 'invoice_id', i.id, 'code', i.invoice_code, 'invoice_number', i.invoice_number, 'status', i.status,
                 'invoice_date', i.invoice_date, 'due_date', i.due_date, 'currency', i.currency,
                 'payable', COALESCE(i.approved_payable_amount, i.payable_amount),
                 'paid', public.fn_invoice_paid(i.id),
                 'remaining', COALESCE(i.approved_payable_amount, i.payable_amount) - public.fn_invoice_paid(i.id),
                 'overdue', i.due_date IS NOT NULL AND i.due_date < CURRENT_DATE,
                 'file_name', i.invoice_file_name,
                 'project_id', c.project_id, 'project_name', p.name,
                 'contract_id', c.id, 'contract_number', c.contract_number,
                 'vendor_id', v.id, 'vendor_name', v.company_name,
                 'insurance_expires_on', v.insurance_expiration_date,
                 'insurance_expired', v.insurance_expiration_date IS NOT NULL AND v.insurance_expiration_date < CURRENT_DATE) x
          FROM public.invoices i
          JOIN public.contracts c ON c.id = i.contract_id
          JOIN public.projects p ON p.id = c.project_id
          JOIN public.vendors v ON v.id = i.vendor_id
         WHERE i.organization_id = p_organization_id AND i.deleted_at IS NULL
           AND i.status IN ('approved_for_payment', 'partially_paid')) q),
    'payments', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'id', pm.id, 'invoice_id', i.id, 'code', i.invoice_code, 'invoice_number', i.invoice_number,
               'payment_date', pm.payment_date, 'amount', pm.amount_paid, 'currency', pm.currency,
               'method', pm.payment_method, 'reference', pm.transaction_reference, 'notes', pm.notes,
               'status', pm.status, 'reversal_reason', pm.reversal_reason, 'file_name', pm.payment_proof_name,
               'recorded_by', COALESCE(NULLIF(u.full_name, ''), u.email), 'recorded_at', pm.created_at,
               'project_name', p.name, 'contract_number', c.contract_number, 'vendor_name', v.company_name)
             ORDER BY pm.payment_date DESC, pm.created_at DESC), '[]'::jsonb)
        FROM public.payments pm
        JOIN public.invoices i ON i.id = pm.invoice_id
        JOIN public.contracts c ON c.id = i.contract_id
        JOIN public.projects p ON p.id = c.project_id
        JOIN public.vendors v ON v.id = i.vendor_id
        LEFT JOIN public.users u ON u.id = pm.recorded_by
       WHERE pm.organization_id = p_organization_id));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Record a payment made outside the app. p_data: payment_date, amount, method, reference, notes.
-- p_file: optional {name, path} of the proof. The table's triggers stop overpaying and move the invoice on.
CREATE OR REPLACE FUNCTION public.fn_record_payment(
  p_organization_id UUID, p_invoice_id UUID, p_data JSONB, p_file JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  i      public.invoices;
  v      public.vendors;
  v_date DATE := (p_data ->> 'payment_date')::date;
  v_id   UUID;
  v_email TEXT;
  v_name  TEXT;
BEGIN
  SELECT * INTO i FROM public.invoices
   WHERE id = p_invoice_id AND organization_id = p_organization_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice not found' USING ERRCODE = 'PT404';
  END IF;
  IF i.status NOT IN ('approved_for_payment', 'partially_paid') THEN
    RAISE EXCEPTION 'Only invoices approved for payment can be paid' USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO v FROM public.vendors WHERE id = i.vendor_id;
  IF v.insurance_expiration_date IS NOT NULL AND v.insurance_expiration_date < CURRENT_DATE THEN
    RAISE EXCEPTION '%''s insurance expired on %. Update it in Vendors before paying.',
      v.company_name, to_char(v.insurance_expiration_date, 'Mon FMDD, YYYY') USING ERRCODE = 'PT409';
  END IF;
  IF v_date IS NULL OR v_date > CURRENT_DATE THEN
    RAISE EXCEPTION 'The payment date cannot be in the future' USING ERRCODE = 'PT422';
  END IF;
  IF v_date < i.invoice_date THEN
    RAISE EXCEPTION 'The payment date cannot be before the invoice date' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.payments (organization_id, invoice_id, payment_date, amount_paid, payment_method,
                               transaction_reference, notes, payment_proof_path, payment_proof_name, recorded_by)
  VALUES (p_organization_id, i.id, v_date, (p_data ->> 'amount')::numeric, p_data ->> 'method',
          btrim(p_data ->> 'reference'), NULLIF(btrim(COALESCE(p_data ->> 'notes', '')), ''),
          p_file ->> 'path', p_file ->> 'name', p_actor)
  RETURNING id INTO v_id;

  -- Tell the vendor: whoever sent the invoice, else the contact on the contract's link.
  SELECT vc.email, vc.full_name INTO v_email, v_name FROM public.vendor_contacts vc
   WHERE vc.id = COALESCE(i.submitted_by_contact_id,
                          (SELECT l.vendor_contact_id FROM public.contract_links l
                            WHERE l.contract_id = i.contract_id AND l.revoked_at IS NULL LIMIT 1));
  IF v_email IS NOT NULL THEN
    PERFORM public.fn_queue_email(i.organization_id, v_email, 'vendor_contact', 'general', 'payment_made',
              jsonb_build_object('organization_name', o.name, 'contact_name', v_name, 'project_name', p.name,
                                 'contract_number', c.contract_number, 'invoice_number', i.invoice_number,
                                 'code', i.invoice_code, 'amount', (p_data ->> 'amount')::numeric, 'currency', i.currency,
                                 'payment_date', v_date, 'reference', btrim(p_data ->> 'reference'),
                                 'remaining', COALESCE(i.approved_payable_amount, i.payable_amount)
                                              - public.fn_invoice_paid(i.id)),
              'payments', v_id)
       FROM public.contracts c, public.organizations o, public.projects p
      WHERE c.id = i.contract_id AND o.id = c.organization_id AND p.id = c.project_id;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Undo a payment recorded by mistake. It stays on record as reversed; the invoice goes back to what is owed.
CREATE OR REPLACE FUNCTION public.fn_reverse_payment(
  p_organization_id UUID, p_payment_id UUID, p_reason TEXT, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  IF btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason for undoing the payment' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.payments SET status = 'reversed', reversed_at = NOW(), reversal_reason = btrim(p_reason)
   WHERE id = p_payment_id AND organization_id = p_organization_id AND status = 'confirmed';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment not found or already undone' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_payment_file(p_organization_id UUID, p_payment_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('file_path', payment_proof_path, 'file_name', payment_proof_name)
    FROM public.payments
   WHERE id = p_payment_id AND organization_id = p_organization_id AND payment_proof_path IS NOT NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The team opens an approved invoice's PDF from the Payments list.
CREATE OR REPLACE FUNCTION public.fn_payable_invoice_file(p_organization_id UUID, p_invoice_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('file_path', invoice_file_path, 'file_name', invoice_file_name)
    FROM public.invoices
   WHERE id = p_invoice_id AND organization_id = p_organization_id AND invoice_file_path IS NOT NULL
     AND deleted_at IS NULL AND status IN ('approved_for_payment', 'partially_paid', 'paid');
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_invoice_paid(UUID),
  public.fn_payments_overview(UUID),
  public.fn_record_payment(UUID, UUID, JSONB, JSONB, UUID),
  public.fn_reverse_payment(UUID, UUID, TEXT, UUID),
  public.fn_payment_file(UUID, UUID),
  public.fn_payable_invoice_file(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_payments_overview(UUID),
  public.fn_record_payment(UUID, UUID, JSONB, JSONB, UUID),
  public.fn_reverse_payment(UUID, UUID, TEXT, UUID),
  public.fn_payment_file(UUID, UUID),
  public.fn_payable_invoice_file(UUID, UUID)
  TO service_role;

COMMIT;
