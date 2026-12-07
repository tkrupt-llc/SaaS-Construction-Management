-- Phase 9, task 3: invoices against a signed contract's lines. The vendor submits from
-- their contract link; the team can enter one for them (a paper or emailed invoice).
-- Each invoice has the vendor's own number (unique per vendor while not rejected or
-- cancelled) and ours, INV-00001, numbered across the company. Per line, the amount can't
-- go past what is billable (done milestones, or the whole line without them) less what
-- earlier invoices billed. Retention is the contract's rate; payable = billed - retention
-- + tax; the due date is the invoice date plus the contract's payment terms. One invoice
-- per contract can wait for review at a time. Review comes with task 4.
-- The original schema's empty `invoices` table is reused; its rule tying every invoice to
-- the task-based `milestones` table, and the certification check, are dropped.
BEGIN;

ALTER TABLE public.invoices DROP CONSTRAINT chk_invoices_milestone_required;
ALTER TABLE public.invoices
  ADD COLUMN invoice_code      VARCHAR(30),
  ADD COLUMN invoice_file_name VARCHAR(255),
  ADD COLUMN entered_by        UUID REFERENCES public.users(id) ON DELETE RESTRICT,
  ADD COLUMN rejection_reason  TEXT;
CREATE UNIQUE INDEX uq_invoices_code ON public.invoices (organization_id, invoice_code) WHERE invoice_code IS NOT NULL;
-- The team reads invoices through the API.
DROP POLICY IF EXISTS org_read ON public.invoices;

CREATE TABLE public.invoice_lines (
  invoice_id      UUID          NOT NULL REFERENCES public.invoices(id)      ON DELETE CASCADE,
  budget_line_id  UUID          NOT NULL REFERENCES public.budget_lines(id)  ON DELETE RESTRICT,
  organization_id UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  amount          NUMERIC(15,2) NOT NULL CHECK (amount > 0),
  PRIMARY KEY (invoice_id, budget_line_id)
);
COMMENT ON TABLE public.invoice_lines IS 'What an invoice bills on each contract line, before retention and tax.';
CREATE INDEX idx_invoice_lines_line ON public.invoice_lines (budget_line_id);
ALTER TABLE public.invoice_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.invoice_lines FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.invoice_lines TO service_role;

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('invoice-files', 'invoice-files', FALSE, 26214400)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

-- The original checks, without the task-based milestone and certification rules.
CREATE OR REPLACE FUNCTION public.fn_invoice_integrity()
RETURNS TRIGGER AS $$
DECLARE
  v_c        RECORD;
  v_counted  NUMERIC;
  v_withheld NUMERIC;
  v_released NUMERIC;
  v_import   BOOLEAN := COALESCE(current_setting('app.invoice_import', true), '') = 'on';
  v_counts   BOOLEAN := NEW.status NOT IN ('rejected', 'cancelled') AND NEW.deleted_at IS NULL;
BEGIN
  IF TG_OP = 'UPDATE' AND NOT v_import AND OLD.status NOT IN ('submitted', 'revision_requested') THEN
    IF NEW.contract_id <> OLD.contract_id OR NEW.vendor_id <> OLD.vendor_id OR NEW.invoice_type <> OLD.invoice_type
       OR NEW.gross_amount <> OLD.gross_amount OR NEW.retention_amount <> OLD.retention_amount
       OR NEW.tax_amount <> OLD.tax_amount OR NEW.payable_amount <> OLD.payable_amount OR NEW.currency <> OLD.currency THEN
      RAISE EXCEPTION 'An invoice under review cannot be edited' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  SELECT id, vendor_id, status, contract_amount, currency, retention_rate, payment_terms_days
    INTO v_c FROM public.contracts WHERE id = NEW.contract_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_c.vendor_id IS DISTINCT FROM NEW.vendor_id THEN
    RAISE EXCEPTION 'Invoice vendor must match the contract vendor' USING ERRCODE = 'PT422';
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NOT v_import AND (NEW.status <> 'submitted' OR NEW.approved_payable_amount IS NOT NULL OR NEW.paid_at IS NOT NULL) THEN
      RAISE EXCEPTION 'A new invoice must start as submitted' USING ERRCODE = 'PT422';
    END IF;
    IF v_c.status <> 'executed' THEN
      RAISE EXCEPTION 'Only a signed contract can be invoiced' USING ERRCODE = 'PT409';
    END IF;
    NEW.currency := COALESCE(NEW.currency, v_c.currency);
    IF NEW.due_date IS NULL AND v_c.payment_terms_days IS NOT NULL THEN
      NEW.due_date := NEW.invoice_date + v_c.payment_terms_days;
    END IF;
  END IF;
  IF NEW.currency <> v_c.currency THEN
    RAISE EXCEPTION 'Invoice currency must match the contract currency %', v_c.currency USING ERRCODE = 'PT422';
  END IF;
  IF NOT v_counts THEN
    RETURN NEW;
  END IF;
  IF NEW.invoice_type IN ('progress', 'final') THEN
    SELECT COALESCE(sum(gross_amount), 0) INTO v_counted FROM public.invoices
     WHERE contract_id = NEW.contract_id AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL AND id <> NEW.id;
    IF v_counted + NEW.gross_amount > v_c.contract_amount THEN
      RAISE EXCEPTION 'Invoices would add up to more than the contract amount' USING ERRCODE = 'PT422';
    END IF;
    IF v_c.retention_rate IS NOT NULL AND NOT v_import
       AND abs(NEW.retention_amount - round(NEW.gross_amount * v_c.retention_rate / 100, 2)) > 0.01 THEN
      RAISE EXCEPTION 'Retention must be % percent of the amount billed', v_c.retention_rate USING ERRCODE = 'PT422';
    END IF;
  ELSE
    SELECT COALESCE(sum(retention_amount), 0) INTO v_withheld FROM public.invoices
     WHERE contract_id = NEW.contract_id AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL;
    SELECT COALESCE(sum(gross_amount), 0) INTO v_released FROM public.invoices
     WHERE contract_id = NEW.contract_id AND invoice_type = 'retention_release'
       AND status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL AND id <> NEW.id;
    IF v_released + NEW.gross_amount > v_withheld THEN
      RAISE EXCEPTION 'Retention release would be more than the retention held' USING ERRCODE = 'PT422';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Billed so far per line, by invoices that still count.
CREATE OR REPLACE FUNCTION public.fn_contract_line_billed(p_contract_id UUID)
RETURNS TABLE (budget_line_id UUID, billed NUMERIC) AS $$
  SELECT il.budget_line_id, sum(il.amount)
    FROM public.invoice_lines il JOIN public.invoices i ON i.id = il.invoice_id
   WHERE i.contract_id = p_contract_id AND i.invoice_type IN ('progress', 'final')
     AND i.status NOT IN ('rejected', 'cancelled') AND i.deleted_at IS NULL
   GROUP BY il.budget_line_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Per line: the contract amount, what is billable, billed so far and what can still be billed.
CREATE OR REPLACE FUNCTION public.fn_contract_billing_json(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'line_id', b.budget_line_id, 'label', public.fn_budget_line_label(b.budget_line_id) ->> 'label',
           'amount', b.line_amount, 'billable', b.billable, 'has_milestones', b.has_milestones,
           'billed', COALESCE(d.billed, 0), 'can_bill', GREATEST(b.billable - COALESCE(d.billed, 0), 0))
           ORDER BY public.fn_budget_line_label(b.budget_line_id) ->> 'label'), '[]'::jsonb)
    FROM public.fn_contract_line_billable(p_contract_id) b
    LEFT JOIN public.fn_contract_line_billed(p_contract_id) d ON d.budget_line_id = b.budget_line_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- p_data: {invoice_number, invoice_date, tax_amount, notes, lines: [{line_id, amount}]}.
-- p_file: {name, path}. Exactly one of p_contact (the vendor) and p_actor (the team) is set.
CREATE OR REPLACE FUNCTION public.fn_create_invoice(
  p_contract_id UUID, p_data JSONB, p_file JSONB, p_contact UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c        public.contracts;
  e        JSONB;
  v_line   UUID;
  v_amt    NUMERIC;
  v_can    NUMERIC;
  v_gross  NUMERIC := 0;
  v_ret    NUMERIC;
  v_tax    NUMERIC := COALESCE((p_data ->> 'tax_amount')::numeric, 0);
  v_number TEXT := btrim(COALESCE(p_data ->> 'invoice_number', ''));
  v_date   DATE := (p_data ->> 'invoice_date')::date;
  v_id     UUID := gen_random_uuid();
BEGIN
  SELECT * INTO c FROM public.contracts WHERE id = p_contract_id FOR UPDATE;
  IF c.status <> 'executed' THEN
    RAISE EXCEPTION 'Only a signed contract can be invoiced' USING ERRCODE = 'PT409';
  END IF;
  IF v_number = '' OR length(v_number) > 100 THEN
    RAISE EXCEPTION 'Enter your invoice number' USING ERRCODE = 'PT422';
  END IF;
  IF v_date IS NULL OR v_date > CURRENT_DATE + 1 THEN
    RAISE EXCEPTION 'Enter the invoice date; it can''t be in the future' USING ERRCODE = 'PT422';
  END IF;
  IF v_tax < 0 THEN
    RAISE EXCEPTION 'Tax can''t be negative' USING ERRCODE = 'PT422';
  END IF;
  IF p_file IS NULL OR (p_file ->> 'path') IS NULL THEN
    RAISE EXCEPTION 'Attach the invoice as a PDF' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                AND status IN ('submitted', 'revision_requested', 'on_hold')) THEN
    RAISE EXCEPTION 'An invoice on this contract is still waiting for review' USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices WHERE organization_id = c.organization_id AND vendor_id = c.vendor_id
                AND lower(invoice_number) = lower(v_number) AND status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Invoice number % was already used', v_number USING ERRCODE = 'PT409';
  END IF;
  IF jsonb_array_length(COALESCE(p_data -> 'lines', '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'Bill at least one line' USING ERRCODE = 'PT422';
  END IF;
  FOR e IN SELECT value FROM jsonb_array_elements(p_data -> 'lines') LOOP
    v_line := (e ->> 'line_id')::uuid;
    v_amt := (e ->> 'amount')::numeric;
    IF v_amt IS NULL OR v_amt <= 0 THEN
      RAISE EXCEPTION 'Each billed line needs an amount above zero' USING ERRCODE = 'PT422';
    END IF;
    SELECT (x ->> 'can_bill')::numeric INTO v_can
      FROM jsonb_array_elements(public.fn_contract_billing_json(c.id)) x WHERE (x ->> 'line_id')::uuid = v_line;
    IF v_can IS NULL THEN
      RAISE EXCEPTION 'Bill only this contract''s lines' USING ERRCODE = 'PT422';
    END IF;
    IF v_amt > v_can THEN
      RAISE EXCEPTION '% can be billed up to % now', public.fn_budget_line_label(v_line) ->> 'label',
        to_char(v_can, 'FM999,999,999,990.00') USING ERRCODE = 'PT422';
    END IF;
    v_gross := v_gross + v_amt;
  END LOOP;
  v_ret := round(v_gross * COALESCE(c.retention_rate, 0) / 100, 2);

  INSERT INTO public.invoices (id, organization_id, contract_id, vendor_id, submitted_by_contact_id, entered_by, invoice_type,
                               invoice_number, invoice_date, gross_amount, retention_amount, tax_amount, payable_amount,
                               status, invoice_file_path, invoice_file_name, notes, currency, invoice_code)
  VALUES (v_id, c.organization_id, c.id, c.vendor_id, p_contact, p_actor, 'progress', v_number, v_date, v_gross, v_ret, v_tax,
          v_gross - v_ret + v_tax, 'submitted', p_file ->> 'path', left(p_file ->> 'name', 255),
          NULLIF(btrim(COALESCE(p_data ->> 'notes', '')), ''), c.currency,
          public.fn_format_document_number(c.organization_id, 'invoice',
            public.fn_next_document_number(c.organization_id, 'invoice', c.organization_id)));
  INSERT INTO public.invoice_lines (invoice_id, budget_line_id, organization_id, amount)
  SELECT v_id, (x ->> 'line_id')::uuid, c.organization_id, sum((x ->> 'amount')::numeric)
    FROM jsonb_array_elements(p_data -> 'lines') x GROUP BY (x ->> 'line_id')::uuid;

  -- Tell whoever made the contract.
  PERFORM public.fn_queue_email(c.organization_id, u.email, 'user', 'general', 'invoice_received',
            jsonb_build_object('organization_name', o.name, 'project_name', p.name, 'vendor_name', v.company_name,
                               'contract_number', c.contract_number, 'invoice_number', v_number,
                               'amount', v_gross, 'currency', c.currency),
            'invoices', v_id)
     FROM public.users u, public.organizations o, public.projects p, public.vendors v
    WHERE u.id = c.created_by AND o.id = c.organization_id AND p.id = c.project_id AND v.id = c.vendor_id
      AND u.id IS DISTINCT FROM p_actor;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_submit_vendor_invoice(p_token_hash TEXT, p_data JSONB, p_file JSONB)
RETURNS UUID AS $$
DECLARE
  c public.contracts := public.fn_contract_link_contract(p_token_hash);
BEGIN
  IF c.id IS NULL THEN
    RAISE EXCEPTION 'This link is not valid. Use the link in your most recent email.' USING ERRCODE = 'PT404';
  END IF;
  RETURN public.fn_create_invoice(c.id, p_data, p_file,
           (SELECT vendor_contact_id FROM public.contract_links WHERE token_hash = p_token_hash), NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_enter_invoice(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_data JSONB, p_file JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
BEGIN
  RETURN public.fn_create_invoice(c.id, p_data, p_file, NULL, p_actor);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A contract's invoices, newest first. p_team adds who entered them.
CREATE OR REPLACE FUNCTION public.fn_contract_invoices(p_contract_id UUID, p_team BOOLEAN)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', i.id, 'code', i.invoice_code, 'invoice_number', i.invoice_number, 'invoice_type', i.invoice_type,
           'invoice_date', i.invoice_date, 'due_date', i.due_date, 'status', i.status, 'submitted_at', i.submitted_at,
           'gross', i.gross_amount, 'retention', i.retention_amount, 'tax', i.tax_amount, 'payable', i.payable_amount,
           'paid', COALESCE((SELECT sum(amount_paid) FROM public.payments p WHERE p.invoice_id = i.id AND p.status = 'confirmed'), 0),
           'file_name', i.invoice_file_name, 'notes', i.notes, 'rejection_reason', i.rejection_reason,
           'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_id', il.budget_line_id, 'amount', il.amount,
                                     'label', public.fn_budget_line_label(il.budget_line_id) ->> 'label')), '[]'::jsonb)
                       FROM public.invoice_lines il WHERE il.invoice_id = i.id))
           || CASE WHEN p_team THEN jsonb_build_object('entered_by', COALESCE(NULLIF(u.full_name, ''), u.email),
                                                       'submitted_by', vc.full_name) ELSE '{}'::jsonb END
           ORDER BY i.submitted_at DESC), '[]'::jsonb)
    FROM public.invoices i
    LEFT JOIN public.users u ON u.id = i.entered_by
    LEFT JOIN public.vendor_contacts vc ON vc.id = i.submitted_by_contact_id
   WHERE i.contract_id = p_contract_id AND i.deleted_at IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Totals: billed, retention held, paid; only invoices that still count.
CREATE OR REPLACE FUNCTION public.fn_contract_invoice_totals(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'billed', COALESCE(sum(gross_amount) FILTER (WHERE invoice_type <> 'retention_release'), 0),
           'retention_held', COALESCE(sum(retention_amount), 0)
                             - COALESCE(sum(gross_amount) FILTER (WHERE invoice_type = 'retention_release'), 0),
           'paid', COALESCE((SELECT sum(p.amount_paid) FROM public.payments p JOIN public.invoices x ON x.id = p.invoice_id
                              WHERE x.contract_id = p_contract_id AND p.status = 'confirmed'), 0))
    FROM public.invoices
   WHERE contract_id = p_contract_id AND status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The invoice file, for the team (p_contract_id checked by the caller) or a vendor link.
CREATE OR REPLACE FUNCTION public.fn_invoice_file(p_contract_id UUID, p_invoice_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('file_path', invoice_file_path, 'file_name', invoice_file_name)
    FROM public.invoices WHERE id = p_invoice_id AND contract_id = p_contract_id AND invoice_file_path IS NOT NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract_link_invoice_file(p_token_hash TEXT, p_invoice_id UUID)
RETURNS JSONB AS $$
  SELECT public.fn_invoice_file((public.fn_contract_link_contract(p_token_hash)).id, p_invoice_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_team_invoice_file(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_invoice_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_contract(p_organization_id, p_project_id, p_contract_id, p_actor);  -- may they see it
  RETURN public.fn_invoice_file(p_contract_id, p_invoice_id);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract detail and the vendor's view gain billing and invoices.
CREATE OR REPLACE FUNCTION public.fn_contract(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_contracts(p_organization_id, p_project_id, p_actor);  -- the project check
  IF NOT EXISTS (SELECT 1 FROM public.contracts WHERE id = p_contract_id AND project_id = p_project_id
                    AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN public.fn_contract_json(p_contract_id, public.fn_user_can_bid(p_organization_id, p_project_id, p_actor))
         || jsonb_build_object('signature', public.fn_contract_signature(p_contract_id),
                               'original_amount', (SELECT original_contract_amount FROM public.contracts WHERE id = p_contract_id),
                               'change_orders', public.fn_contract_change_orders(p_contract_id),
                               'warranty_months', (SELECT warranty_months FROM public.contracts WHERE id = p_contract_id),
                               'delay_penalty_per_day', (SELECT delay_penalty_per_day FROM public.contracts WHERE id = p_contract_id),
                               'vendor_link', public.fn_contract_link_status(p_contract_id),
                               'milestones', public.fn_contract_milestones(p_contract_id),
                               'billable', public.fn_contract_billable_json(p_contract_id),
                               'billing', public.fn_contract_billing_json(p_contract_id),
                               'invoices', public.fn_contract_invoices(p_contract_id, TRUE),
                               'invoice_totals', public.fn_contract_invoice_totals(p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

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
           'can_invoice', NOT EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                                         AND status IN ('submitted', 'revision_requested', 'on_hold')),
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

-- A milestone that has been invoiced can't be marked not done.
CREATE OR REPLACE FUNCTION public.fn_set_contract_milestone_done(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_done BOOLEAN, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m public.contract_milestones;
BEGIN
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_done = (m.done_at IS NOT NULL) THEN
    RETURN;
  END IF;
  UPDATE public.contract_milestones
     SET done_at = CASE WHEN p_done THEN NOW() END, done_by = CASE WHEN p_done THEN p_actor END
   WHERE id = m.id;
  -- Undoing must not leave the line billed past its done milestones.
  IF NOT p_done AND EXISTS (SELECT 1 FROM public.fn_contract_line_billable(c.id) b
                              JOIN public.fn_contract_line_billed(c.id) d ON d.budget_line_id = b.budget_line_id
                             WHERE b.budget_line_id = m.budget_line_id AND d.billed > b.billable) THEN
    RAISE EXCEPTION 'This milestone has been invoiced, so it stays done' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, CASE WHEN p_done THEN 'contract.milestone_done' ELSE 'contract.milestone_undone' END,
          'contract', c.id, jsonb_build_object('milestone_id', m.id, 'name', m.name, 'amount', m.amount));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_contract_line_billed(UUID),
  public.fn_contract_billing_json(UUID),
  public.fn_create_invoice(UUID, JSONB, JSONB, UUID, UUID),
  public.fn_submit_vendor_invoice(TEXT, JSONB, JSONB),
  public.fn_enter_invoice(UUID, UUID, UUID, JSONB, JSONB, UUID),
  public.fn_contract_invoices(UUID, BOOLEAN),
  public.fn_contract_invoice_totals(UUID),
  public.fn_invoice_file(UUID, UUID),
  public.fn_contract_link_invoice_file(TEXT, UUID),
  public.fn_team_invoice_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_contract(UUID, UUID, UUID, UUID),
  public.fn_open_contract_link(TEXT),
  public.fn_set_contract_milestone_done(UUID, UUID, UUID, UUID, BOOLEAN, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_submit_vendor_invoice(TEXT, JSONB, JSONB),
  public.fn_enter_invoice(UUID, UUID, UUID, JSONB, JSONB, UUID),
  public.fn_contract_link_invoice_file(TEXT, UUID),
  public.fn_team_invoice_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_contract(UUID, UUID, UUID, UUID),
  public.fn_open_contract_link(TEXT),
  public.fn_set_contract_milestone_done(UUID, UUID, UUID, UUID, BOOLEAN, UUID)
  TO service_role;

COMMIT;
