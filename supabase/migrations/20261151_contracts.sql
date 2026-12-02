-- Tasks 8.10 (small) and 8.11, option A: a contract made from an approved award.
-- Reuses the original contracts and contract_budget_allocations tables. Draft → Signed
-- (status 'executed') → Void (status 'terminated'). Only signed contracts are committed
-- cost; drafts and voided contracts don't count on the budget.
BEGIN;

-- ---------------------------------------------------------------------------
-- Contracts belong to a project and come from a bid package's award
-- ---------------------------------------------------------------------------
ALTER TABLE public.contracts
  ALTER COLUMN task_id DROP NOT NULL,
  ADD COLUMN project_id    UUID REFERENCES public.projects(id) ON DELETE RESTRICT,
  ADD COLUMN contract_type TEXT NOT NULL DEFAULT 'subcontract' CHECK (contract_type IN ('subcontract', 'purchase_order')),
  ADD COLUMN title         TEXT CHECK (length(title) <= 200),
  ADD COLUMN scope         TEXT CHECK (length(scope) <= 20000),
  ADD COLUMN void_reason   TEXT CHECK (length(void_reason) <= 2000),
  ADD COLUMN created_by    UUID REFERENCES public.users(id) ON DELETE RESTRICT,
  ADD CONSTRAINT chk_contracts_dates CHECK (end_date IS NULL OR start_date IS NULL OR end_date >= start_date);
UPDATE public.contracts c SET project_id = t.project_id FROM public.tasks t WHERE t.id = c.task_id AND c.project_id IS NULL;
ALTER TABLE public.contracts ALTER COLUMN project_id SET NOT NULL;
CREATE INDEX idx_contracts_project ON public.contracts (project_id);
COMMENT ON COLUMN public.contracts.status IS 'draft, executed (shown as Signed) or terminated (shown as Void). Only signed contracts are committed cost.';

-- One live contract per award: a voided one can be made again.
ALTER TABLE public.contracts DROP CONSTRAINT contracts_award_id_key;
CREATE UNIQUE INDEX idx_contracts_one_per_award ON public.contracts (award_id) WHERE status <> 'terminated';

CREATE OR REPLACE FUNCTION public.fn_enforce_contract_consistency()
RETURNS TRIGGER AS $$
DECLARE
  a RECORD;
BEGIN
  SELECT aw.vendor_id, aw.task_id, p.project_id INTO a
    FROM public.awards aw LEFT JOIN public.bid_packages p ON p.id = aw.bid_package_id
   WHERE aw.id = NEW.award_id;
  IF NEW.vendor_id IS DISTINCT FROM a.vendor_id THEN
    RAISE EXCEPTION 'The contract''s vendor must be the awarded vendor' USING ERRCODE = 'PT422';
  END IF;
  IF a.task_id IS NOT NULL AND NEW.task_id IS DISTINCT FROM a.task_id THEN
    RAISE EXCEPTION 'The contract''s task must be the award''s task' USING ERRCODE = 'PT422';
  END IF;
  IF a.project_id IS NOT NULL AND NEW.project_id IS DISTINCT FROM a.project_id THEN
    RAISE EXCEPTION 'The contract''s project must be the award''s project' USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
DROP TRIGGER trg_contracts_enforce_consistency ON public.contracts;
CREATE TRIGGER trg_contracts_enforce_consistency BEFORE INSERT OR UPDATE OF vendor_id, task_id, project_id, award_id
  ON public.contracts FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_contract_consistency();
CREATE TRIGGER trg_01_org_same_project_id BEFORE INSERT OR UPDATE OF organization_id, project_id ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');

-- Contract lines: the contract's project now comes from the contract. The company's
-- "block" budget control no longer stops them: the award was approved with the budget in view.
CREATE OR REPLACE FUNCTION public.fn_allocation_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_c     RECORD;
  v_b     RECORD;
  v_total NUMERIC;
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.contract_id <> OLD.contract_id OR NEW.budget_line_id <> OLD.budget_line_id) THEN
    RAISE EXCEPTION 'An allocation cannot be moved: set it to zero and create a new one' USING ERRCODE = 'PT409';
  END IF;
  SELECT id, status, contract_amount, currency, project_id INTO v_c
    FROM public.contracts WHERE id = NEW.contract_id FOR UPDATE;
  IF v_c.status IN ('terminated', 'completed') THEN
    RAISE EXCEPTION 'Allocations of a % contract are closed', v_c.status USING ERRCODE = 'PT409';
  END IF;
  SELECT b.project_id, b.status, b.currency INTO v_b
    FROM public.budget_lines l JOIN public.budgets b ON b.id = l.budget_id WHERE l.id = NEW.budget_line_id;
  IF v_b.status <> 'approved' THEN
    RAISE EXCEPTION 'Approve the budget before allocating contracts to it' USING ERRCODE = 'PT409';
  END IF;
  IF v_b.project_id IS DISTINCT FROM v_c.project_id THEN
    RAISE EXCEPTION 'The budget line belongs to a different project than the contract' USING ERRCODE = 'PT422';
  END IF;
  IF v_b.currency IS DISTINCT FROM v_c.currency THEN
    RAISE EXCEPTION 'Contract currency % does not match the budget currency %', v_c.currency, v_b.currency USING ERRCODE = 'PT422';
  END IF;
  SELECT COALESCE(sum(amount), 0) INTO v_total
    FROM public.contract_budget_allocations WHERE contract_id = NEW.contract_id AND id <> NEW.id;
  IF v_total + NEW.amount > v_c.contract_amount THEN
    RAISE EXCEPTION 'The lines (%) would be more than the contract amount (%)', v_total + NEW.amount, v_c.contract_amount
      USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract's own files: the signed copy and anything else that goes with it.
CREATE TABLE public.contract_files (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  contract_id     UUID         NOT NULL REFERENCES public.contracts(id) ON DELETE RESTRICT,
  file_name       VARCHAR(255) NOT NULL,
  file_path       TEXT         NOT NULL,
  file_size       BIGINT       NOT NULL CHECK (file_size > 0),
  uploaded_by     UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_contract_files_contract ON public.contract_files (contract_id);
ALTER TABLE public.contract_files ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.contract_files
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_contract_id BEFORE INSERT OR UPDATE OF organization_id, contract_id ON public.contract_files
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('contracts', 'contract_id');

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('contract-files', 'contract-files', FALSE, 26214400)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Budget figures: the contract's project, and drafts no longer hold budget back
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.v_contract_financials WITH (security_invoker = true) AS
SELECT c.organization_id,
    c.id AS contract_id,
    c.contract_number,
    c.vendor_id,
    c.task_id,
    c.project_id,
    c.status AS contract_status,
    c.contract_amount AS committed_cost,
    COALESCE(i.invoiced_gross, (0)::numeric) AS invoiced_amount,
    COALESCE(i.approved_gross, (0)::numeric) AS approved_cost,
    COALESCE(i.approved_payable, (0)::numeric) AS approved_payable,
    COALESCE(p.paid, (0)::numeric) AS paid_cost,
    (COALESCE(i.approved_payable, (0)::numeric) - COALESCE(p.paid, (0)::numeric)) AS outstanding_payable,
    (COALESCE(i.retention_withheld, (0)::numeric) - COALESCE(i.retention_released, (0)::numeric)) AS retention_held,
    (c.contract_amount - COALESCE(i.approved_gross, (0)::numeric)) AS remaining_contract_value,
    c.original_contract_amount,
    COALESCE(co.change_total, (0)::numeric) AS change_order_total,
    COALESCE(ms.certified, (0)::numeric) AS certified_amount,
    c.currency
   FROM ((((contracts c
     LEFT JOIN LATERAL ( SELECT sum(invoices.gross_amount) FILTER (WHERE ((invoices.invoice_type)::text = ANY ((ARRAY['progress'::character varying, 'final'::character varying])::text[]))) AS invoiced_gross,
            sum(invoices.approved_gross_amount) FILTER (WHERE (((invoices.invoice_type)::text = ANY ((ARRAY['progress'::character varying, 'final'::character varying])::text[])) AND ((invoices.status)::text = ANY ((ARRAY['approved_for_payment'::character varying, 'partially_paid'::character varying, 'paid'::character varying])::text[])))) AS approved_gross,
            sum(invoices.approved_payable_amount) FILTER (WHERE ((invoices.status)::text = ANY ((ARRAY['approved_for_payment'::character varying, 'partially_paid'::character varying, 'paid'::character varying])::text[]))) AS approved_payable,
            sum(invoices.approved_retention_amount) FILTER (WHERE (((invoices.invoice_type)::text = ANY ((ARRAY['progress'::character varying, 'final'::character varying])::text[])) AND ((invoices.status)::text = ANY ((ARRAY['approved_for_payment'::character varying, 'partially_paid'::character varying, 'paid'::character varying])::text[])))) AS retention_withheld,
            sum(invoices.approved_gross_amount) FILTER (WHERE (((invoices.invoice_type)::text = 'retention_release'::text) AND ((invoices.status)::text = ANY ((ARRAY['approved_for_payment'::character varying, 'partially_paid'::character varying, 'paid'::character varying])::text[])))) AS retention_released
           FROM invoices
          WHERE ((invoices.contract_id = c.id) AND (invoices.deleted_at IS NULL) AND ((invoices.status)::text <> ALL ((ARRAY['rejected'::character varying, 'cancelled'::character varying])::text[])))) i ON (true))
     LEFT JOIN LATERAL ( SELECT sum(py.amount_paid) AS paid
           FROM (payments py
             JOIN invoices inv ON ((inv.id = py.invoice_id)))
          WHERE ((inv.contract_id = c.id) AND ((py.status)::text = 'confirmed'::text))) p ON (true))
     LEFT JOIN LATERAL ( SELECT sum(change_orders.amount_change) AS change_total
           FROM change_orders
          WHERE ((change_orders.contract_id = c.id) AND ((change_orders.status)::text = 'approved'::text))) co ON (true))
     LEFT JOIN LATERAL ( SELECT sum(milestones.certified_amount) AS certified
           FROM milestones
          WHERE ((milestones.contract_id = c.id) AND ((milestones.status)::text <> 'cancelled'::text))) ms ON (true))
  WHERE ((c.status)::text = ANY ((ARRAY['executed'::character varying, 'active'::character varying, 'completed'::character varying, 'terminated'::character varying])::text[]));

CREATE OR REPLACE VIEW public.v_budget_line_status WITH (security_invoker = true) AS
SELECT bl.organization_id,
    b.project_id,
    b.id AS budget_id,
    bl.id AS budget_line_id,
    cc.code AS cost_code,
    cc.name AS cost_code_name,
    bl.original_amount,
    COALESCE(adj.total, (0)::numeric) AS adjustments_total,
    (bl.original_amount + COALESCE(adj.total, (0)::numeric)) AS revised_amount,
    COALESCE(al.committed, (0)::numeric) AS committed_cost,
    COALESCE(al.reserved, (0)::numeric) AS reserved_budget,
    COALESCE(al.approved_cost, (0)::numeric) AS approved_cost,
    COALESCE(al.paid_cost, (0)::numeric) AS paid_cost,
    (((bl.original_amount + COALESCE(adj.total, (0)::numeric)) - COALESCE(al.committed, (0)::numeric)) - COALESCE(al.reserved, (0)::numeric)) AS uncommitted_budget,
    ((COALESCE(al.committed, (0)::numeric) + COALESCE(al.reserved, (0)::numeric)) + COALESCE(bl.forecast_uncommitted, GREATEST((((bl.original_amount + COALESCE(adj.total, (0)::numeric)) - COALESCE(al.committed, (0)::numeric)) - COALESCE(al.reserved, (0)::numeric)), (0)::numeric))) AS forecast_at_completion,
    ((bl.original_amount + COALESCE(adj.total, (0)::numeric)) - ((COALESCE(al.committed, (0)::numeric) + COALESCE(al.reserved, (0)::numeric)) + COALESCE(bl.forecast_uncommitted, GREATEST((((bl.original_amount + COALESCE(adj.total, (0)::numeric)) - COALESCE(al.committed, (0)::numeric)) - COALESCE(al.reserved, (0)::numeric)), (0)::numeric)))) AS forecast_variance
   FROM ((((budget_lines bl
     JOIN budgets b ON ((b.id = bl.budget_id)))
     JOIN cost_codes cc ON ((cc.id = bl.cost_code_id)))
     LEFT JOIN LATERAL ( SELECT sum(budget_adjustments.amount) AS total
           FROM budget_adjustments
          WHERE (budget_adjustments.budget_line_id = bl.id)) adj ON (true))
     LEFT JOIN LATERAL ( SELECT sum(a.amount) FILTER (WHERE ((c.status)::text = ANY ((ARRAY['executed'::character varying, 'active'::character varying, 'completed'::character varying])::text[]))) AS committed,
            sum(a.amount) FILTER (WHERE ((c.status)::text = 'sent_for_signature'::text)) AS reserved,
            round(sum(((a.amount / NULLIF(c.contract_amount, (0)::numeric)) * cf.approved_cost)) FILTER (WHERE ((c.status)::text = ANY ((ARRAY['executed'::character varying, 'active'::character varying, 'completed'::character varying])::text[]))), 2) AS approved_cost,
            round(sum(((a.amount / NULLIF(c.contract_amount, (0)::numeric)) * cf.paid_cost)) FILTER (WHERE ((c.status)::text = ANY ((ARRAY['executed'::character varying, 'active'::character varying, 'completed'::character varying])::text[]))), 2) AS paid_cost
           FROM ((contract_budget_allocations a
             JOIN contracts c ON ((c.id = a.contract_id)))
             LEFT JOIN v_contract_financials cf ON ((cf.contract_id = c.id)))
          WHERE (a.budget_line_id = bl.id)) al ON (true));

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_contract_json(p_contract_id UUID, p_can_edit BOOLEAN)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'id', c.id, 'contract_number', c.contract_number, 'contract_type', c.contract_type, 'status', c.status,
           'title', c.title, 'scope', c.scope, 'amount', c.contract_amount, 'currency', c.currency,
           'retention_rate', c.retention_rate, 'payment_terms_days', c.payment_terms_days,
           'start_date', c.start_date, 'end_date', c.end_date, 'signed_at', c.signed_at, 'void_reason', c.void_reason,
           'created_at', c.created_at, 'vendor_id', c.vendor_id, 'vendor_name', v.company_name,
           'award_id', c.award_id, 'package_id', a.bid_package_id, 'package_name', p.name, 'pricing', p.pricing,
           'can_edit', p_can_edit,
           'lines', COALESCE((
             SELECT jsonb_agg(jsonb_build_object(
                      'line_id', x.line_id, 'label', public.fn_budget_line_label(x.line_id) ->> 'label',
                      'budget', s.revised_amount, 'remaining', s.uncommitted_budget,
                      'amount', COALESCE(al.amount, 0), 'bid', bi.line_total)
                      ORDER BY public.fn_budget_line_label(x.line_id) ->> 'label')
               FROM (SELECT budget_line_id AS line_id FROM public.bid_package_lines WHERE bid_package_id = a.bid_package_id
                     UNION
                     SELECT budget_line_id FROM public.contract_budget_allocations WHERE contract_id = c.id) x
               LEFT JOIN public.contract_budget_allocations al ON al.contract_id = c.id AND al.budget_line_id = x.line_id
               LEFT JOIN public.v_budget_line_status s ON s.budget_line_id = x.line_id
               LEFT JOIN public.bid_line_items bi ON bi.bid_submission_id = a.bid_submission_id AND bi.budget_line_id = x.line_id),
             '[]'::jsonb),
           'files', COALESCE((
             SELECT jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size,
                                                 'created_at', f.created_at) ORDER BY f.created_at)
               FROM public.contract_files f WHERE f.contract_id = c.id), '[]'::jsonb),
           'package_files', COALESCE((
             SELECT jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size)
                              ORDER BY f.created_at)
               FROM public.bid_package_files f WHERE f.bid_package_id = a.bid_package_id), '[]'::jsonb))
    FROM public.contracts c
    JOIN public.vendors v ON v.id = c.vendor_id
    JOIN public.awards a ON a.id = c.award_id
    LEFT JOIN public.bid_packages p ON p.id = a.bid_package_id
   WHERE c.id = p_contract_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contracts(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
             'id', c.id, 'contract_number', c.contract_number, 'contract_type', c.contract_type, 'status', c.status,
             'title', c.title, 'amount', c.contract_amount, 'currency', c.currency, 'vendor_id', c.vendor_id,
             'vendor_name', v.company_name, 'package_id', a.bid_package_id, 'signed_at', c.signed_at,
             'created_at', c.created_at) ORDER BY c.created_at DESC)
      FROM public.contracts c
      JOIN public.vendors v ON v.id = c.vendor_id
      JOIN public.awards a ON a.id = c.award_id
     WHERE c.project_id = p_project_id AND c.organization_id = p_organization_id), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_json JSONB;
BEGIN
  PERFORM public.fn_contracts(p_organization_id, p_project_id, p_actor);  -- the project check
  IF NOT EXISTS (SELECT 1 FROM public.contracts WHERE id = p_contract_id AND project_id = p_project_id
                    AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  v_json := public.fn_contract_json(p_contract_id, public.fn_user_can_bid(p_organization_id, p_project_id, p_actor));
  RETURN v_json;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Changing
-- ---------------------------------------------------------------------------
-- The contract, locked, for someone who runs bidding on the project.
CREATE OR REPLACE FUNCTION public.fn_contract_for_edit(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS public.contracts AS $$
DECLARE
  c public.contracts;
BEGIN
  PERFORM public.fn_bid_package_for_edit(p_organization_id, p_project_id, NULL, p_actor);
  SELECT * INTO c FROM public.contracts
   WHERE id = p_contract_id AND project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN c;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Sets the contract's lines to the amounts given; lines left out go to zero.
CREATE OR REPLACE FUNCTION public.fn_set_contract_lines(p_contract_id UUID, p_lines JSONB)
RETURNS VOID AS $$
DECLARE
  x RECORD;
BEGIN
  IF (SELECT count(*) <> count(DISTINCT e ->> 'line_id') FROM jsonb_array_elements(p_lines) e) THEN
    RAISE EXCEPTION 'Each budget line can be on the contract once' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.contract_budget_allocations SET amount = 0 WHERE contract_id = p_contract_id AND amount <> 0;
  FOR x IN SELECT (e ->> 'line_id')::uuid AS line_id, (e ->> 'amount')::numeric AS amount FROM jsonb_array_elements(p_lines) e LOOP
    IF x.amount IS NULL OR x.amount < 0 THEN
      RAISE EXCEPTION 'Line amounts must be zero or more' USING ERRCODE = 'PT422';
    END IF;
    INSERT INTO public.contract_budget_allocations (organization_id, contract_id, budget_line_id, amount)
    SELECT c.organization_id, c.id, x.line_id, x.amount FROM public.contracts c WHERE c.id = p_contract_id
    ON CONFLICT (contract_id, budget_line_id) DO UPDATE SET amount = EXCLUDED.amount;
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_create_contract(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_contract_type TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  p        public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  a        public.awards;
  s        RECORD;
  v_budget public.budgets;
  v_id     UUID;
  v_lines  JSONB;
BEGIN
  SELECT * INTO a FROM public.awards WHERE bid_package_id = p.id AND status = 'awarded';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The package needs an approved award first' USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.contracts WHERE award_id = a.id AND status <> 'terminated') THEN
    RAISE EXCEPTION 'This award already has a contract' USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO v_budget FROM public.budgets WHERE project_id = p_project_id AND status = 'approved';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Approve the project budget first' USING ERRCODE = 'PT409';
  END IF;
  SELECT default_retention_rate, payment_terms_days INTO s
    FROM public.organization_settings WHERE organization_id = p_organization_id;

  INSERT INTO public.contracts (organization_id, award_id, vendor_id, project_id, contract_type, title, scope,
                                contract_amount, currency, retention_rate, payment_terms_days, status, created_by)
  VALUES (p_organization_id, a.id, a.vendor_id, p_project_id, COALESCE(p_contract_type, 'subcontract'), p.name, p.scope,
          a.award_amount, v_budget.currency, s.default_retention_rate, s.payment_terms_days, 'draft', p_actor)
  RETURNING id INTO v_id;

  IF p.pricing = 'total' THEN
    -- One total: split by each line's revised budget (evenly if none has a budget); the last takes the rounding.
    WITH l AS (
      SELECT pl.budget_line_id AS line_id, GREATEST(st.revised_amount, 0) AS budget,
             row_number() OVER (ORDER BY st.revised_amount DESC, pl.budget_line_id) AS n, count(*) OVER () AS lines,
             sum(GREATEST(st.revised_amount, 0)) OVER () AS total
        FROM public.bid_package_lines pl JOIN public.v_budget_line_status st ON st.budget_line_id = pl.budget_line_id
       WHERE pl.bid_package_id = p.id
    ), shares AS (
      SELECT line_id, n, lines,
             round(a.award_amount * CASE WHEN total > 0 THEN budget / total ELSE 1.0 / lines END, 2) AS share
        FROM l
    ), split AS (
      SELECT line_id, CASE WHEN n = lines THEN a.award_amount - (sum(share) OVER () - share) ELSE share END AS amount
        FROM shares
    )
    SELECT jsonb_agg(jsonb_build_object('line_id', line_id, 'amount', amount)) INTO v_lines FROM split;
  ELSE
    SELECT jsonb_agg(jsonb_build_object('line_id', budget_line_id, 'amount', line_total))
      INTO v_lines
      FROM public.bid_line_items WHERE bid_submission_id = a.bid_submission_id AND budget_line_id IS NOT NULL;
  END IF;
  PERFORM public.fn_set_contract_lines(v_id, COALESCE(v_lines, '[]'::jsonb));

  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.created', 'contract', v_id,
          jsonb_build_object('award_id', a.id, 'package_id', p.id, 'amount', a.award_amount, 'contract_type', p_contract_type));
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Only the fields sent change. A draft only.
CREATE OR REPLACE FUNCTION public.fn_save_contract(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_data JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
BEGIN
  IF c.status <> 'draft' THEN
    RAISE EXCEPTION 'Only a draft contract can change' USING ERRCODE = 'PT409';
  END IF;
  IF p_data ? 'title' AND NULLIF(btrim(p_data ->> 'title'), '') IS NULL THEN
    RAISE EXCEPTION 'Give the contract a title' USING ERRCODE = 'PT422';
  END IF;
  IF p_data ? 'retention_rate' AND p_data -> 'retention_rate' = 'null'::jsonb
     OR p_data ? 'payment_terms_days' AND p_data -> 'payment_terms_days' = 'null'::jsonb THEN
    RAISE EXCEPTION 'Retention and payment terms are needed' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.contracts SET
    contract_type      = CASE WHEN p_data ? 'contract_type' THEN p_data ->> 'contract_type' ELSE contract_type END,
    title              = CASE WHEN p_data ? 'title' THEN btrim(p_data ->> 'title') ELSE title END,
    scope              = CASE WHEN p_data ? 'scope' THEN NULLIF(btrim(p_data ->> 'scope'), '') ELSE scope END,
    start_date         = CASE WHEN p_data ? 'start_date' THEN (p_data ->> 'start_date')::date ELSE start_date END,
    end_date           = CASE WHEN p_data ? 'end_date' THEN (p_data ->> 'end_date')::date ELSE end_date END,
    retention_rate     = CASE WHEN p_data ? 'retention_rate' THEN (p_data ->> 'retention_rate')::numeric ELSE retention_rate END,
    payment_terms_days = CASE WHEN p_data ? 'payment_terms_days' THEN (p_data ->> 'payment_terms_days')::int ELSE payment_terms_days END
   WHERE id = c.id;
  IF p_data ? 'lines' THEN
    PERFORM public.fn_set_contract_lines(c.id, p_data -> 'lines');
  END IF;
EXCEPTION
  WHEN check_violation THEN
    RAISE EXCEPTION 'Check the dates, retention (0 to 100) and payment terms (0 to 365 days)' USING ERRCODE = 'PT422';
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_sign_contract(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_signed_on DATE, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_lines NUMERIC;
BEGIN
  IF c.status <> 'draft' THEN
    RAISE EXCEPTION 'Only a draft contract can be signed' USING ERRCODE = 'PT409';
  END IF;
  IF p_signed_on IS NULL OR p_signed_on > (now() AT TIME ZONE 'UTC')::date + 1 THEN
    RAISE EXCEPTION 'Give the date it was signed; it can''t be in the future' USING ERRCODE = 'PT422';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.contract_files WHERE contract_id = c.id) THEN
    RAISE EXCEPTION 'Add the signed copy on the Files tab first' USING ERRCODE = 'PT422';
  END IF;
  SELECT COALESCE(sum(amount), 0) INTO v_lines FROM public.contract_budget_allocations WHERE contract_id = c.id;
  IF v_lines <> c.contract_amount THEN
    RAISE EXCEPTION 'The lines add up to %, not the contract amount %', v_lines, c.contract_amount USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.contracts SET status = 'executed', signed_at = p_signed_on::timestamp AT TIME ZONE 'UTC' WHERE id = c.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.signed', 'contract', c.id,
          jsonb_build_object('signed_on', p_signed_on, 'amount', c.contract_amount));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_void_contract(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_reason TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
BEGIN
  IF c.status NOT IN ('draft', 'executed') THEN
    RAISE EXCEPTION 'This contract can''t be voided' USING ERRCODE = 'PT409';
  END IF;
  IF NULLIF(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION 'Say why it is void' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                AND status NOT IN ('rejected', 'cancelled')) THEN
    RAISE EXCEPTION 'The contract has invoices, so it can''t be voided' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.contracts SET status = 'terminated', void_reason = btrim(p_reason) WHERE id = c.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.voided', 'contract', c.id, jsonb_build_object('reason', btrim(p_reason)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_add_contract_file(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_file_name TEXT, p_file_path TEXT, p_file_size BIGINT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c    public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_id UUID;
BEGIN
  IF c.status = 'terminated' THEN
    RAISE EXCEPTION 'The contract is void' USING ERRCODE = 'PT409';
  END IF;
  IF (SELECT count(*) FROM public.contract_files WHERE contract_id = c.id) >= 20 THEN
    RAISE EXCEPTION 'A contract can have 20 files' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.contract_files (organization_id, contract_id, file_name, file_path, file_size, uploaded_by)
  VALUES (p_organization_id, c.id, p_file_name, p_file_path, p_file_size, p_actor) RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Files can be removed while the contract is a draft; a signed contract keeps them.
CREATE OR REPLACE FUNCTION public.fn_delete_contract_file(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_file_id UUID, p_actor UUID)
RETURNS TEXT AS $$
DECLARE
  c      public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_path TEXT;
BEGIN
  IF c.status <> 'draft' THEN
    RAISE EXCEPTION 'Files stay with a signed or void contract' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.contract_files WHERE id = p_file_id AND contract_id = c.id RETURNING file_path INTO v_path;
  IF v_path IS NULL THEN
    RAISE EXCEPTION 'File not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_path;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Company defaults for new contracts.
CREATE OR REPLACE FUNCTION public.fn_save_contract_defaults(
  p_organization_id UUID, p_retention_rate NUMERIC, p_payment_terms_days INTEGER, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  UPDATE public.organization_settings
     SET default_retention_rate = p_retention_rate, payment_terms_days = p_payment_terms_days, updated_by = p_actor
   WHERE organization_id = p_organization_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_contract_json(UUID, BOOLEAN), public.fn_contracts(UUID, UUID, UUID),
  public.fn_contract(UUID, UUID, UUID, UUID), public.fn_contract_for_edit(UUID, UUID, UUID, UUID),
  public.fn_set_contract_lines(UUID, JSONB), public.fn_create_contract(UUID, UUID, UUID, TEXT, UUID),
  public.fn_save_contract(UUID, UUID, UUID, JSONB, UUID), public.fn_sign_contract(UUID, UUID, UUID, DATE, UUID),
  public.fn_void_contract(UUID, UUID, UUID, TEXT, UUID),
  public.fn_add_contract_file(UUID, UUID, UUID, TEXT, TEXT, BIGINT, UUID),
  public.fn_delete_contract_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_contracts(UUID, UUID, UUID), public.fn_contract(UUID, UUID, UUID, UUID),
  public.fn_create_contract(UUID, UUID, UUID, TEXT, UUID), public.fn_save_contract(UUID, UUID, UUID, JSONB, UUID),
  public.fn_sign_contract(UUID, UUID, UUID, DATE, UUID), public.fn_void_contract(UUID, UUID, UUID, TEXT, UUID),
  public.fn_add_contract_file(UUID, UUID, UUID, TEXT, TEXT, BIGINT, UUID),
  public.fn_delete_contract_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, UUID)
  TO service_role;

COMMIT;
