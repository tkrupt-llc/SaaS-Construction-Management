-- Phase 9 review fix: recording and undoing a payment write an audit entry naming who did it
-- (the table's row audit has no actor, because the API calls the database as the service role).
BEGIN;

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
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'invoice.payment_recorded', 'invoice', i.id,
          jsonb_build_object('payment_id', v_id, 'code', i.invoice_code, 'amount', (p_data ->> 'amount')::numeric,
                             'payment_date', v_date, 'method', p_data ->> 'method', 'reference', btrim(p_data ->> 'reference')));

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

CREATE OR REPLACE FUNCTION public.fn_reverse_payment(
  p_organization_id UUID, p_payment_id UUID, p_reason TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  pm public.payments;
BEGIN
  IF btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason for undoing the payment' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.payments SET status = 'reversed', reversed_at = NOW(), reversal_reason = btrim(p_reason)
   WHERE id = p_payment_id AND organization_id = p_organization_id AND status = 'confirmed'
  RETURNING * INTO pm;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment not found or already undone' USING ERRCODE = 'PT404';
  END IF;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'invoice.payment_undone', 'invoice', pm.invoice_id,
          jsonb_build_object('payment_id', pm.id, 'amount', pm.amount_paid, 'reference', pm.transaction_reference,
                             'reason', btrim(p_reason)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
