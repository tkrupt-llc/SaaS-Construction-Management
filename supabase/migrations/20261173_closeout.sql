-- Phase 10, task 10.3: contract and project closeout (docs/superpowers/specs/2026-12-07-closeout-design.md).
-- A contract closes once it is fully paid, retention is released and the final lien waiver is on file;
-- it becomes 'completed'. A project closes once every contract is closed or void; it becomes 'completed',
-- read-only, and its final account is stored. A retention release can't be paid without the lien waiver.
BEGIN;

-- The lien waiver and the locked final amount live on the contract's closeout record.
ALTER TABLE public.contract_closeout
  ADD COLUMN lien_waiver_name VARCHAR(255),
  ADD COLUMN lien_waiver_path TEXT,
  ADD COLUMN lien_waiver_at   TIMESTAMPTZ,
  ADD COLUMN lien_waiver_by   UUID REFERENCES public.users(id) ON DELETE RESTRICT,
  ADD COLUMN final_amount     NUMERIC(15,2);

-- The project's final account, locked at close.
CREATE TABLE public.project_final_accounts (
  project_id       UUID         PRIMARY KEY REFERENCES public.projects(id) ON DELETE RESTRICT,
  organization_id  UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  completion_date  DATE         NOT NULL,
  notes            TEXT,
  lines            JSONB        NOT NULL,
  vendors          JSONB        NOT NULL,
  totals           JSONB        NOT NULL,
  closed_at        TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  closed_by        UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT
);
COMMENT ON TABLE public.project_final_accounts IS 'Final account of a closed project: cost by budget line and by contract, frozen at close. Written once by fn_close_project.';
ALTER TABLE public.project_final_accounts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.project_final_accounts FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON public.project_final_accounts TO service_role;
CREATE TRIGGER trg_block_delete BEFORE DELETE ON public.project_final_accounts
  FOR EACH ROW EXECUTE FUNCTION public.fn_block_hard_delete();

-- What still stands in the way of closing a contract (same shape as before, current data model).
CREATE OR REPLACE FUNCTION public.fn_contract_closeout_checks(p_contract_id UUID)
RETURNS TABLE (check_name TEXT, passed BOOLEAN, detail TEXT) AS $$
  WITH c AS (SELECT * FROM public.contracts WHERE id = p_contract_id),
  iv AS (
    SELECT count(*) FILTER (WHERE status IN ('submitted', 'revision_requested', 'on_hold')) AS open_count,
           COALESCE(sum(approved_payable_amount) FILTER (WHERE status IN ('approved_for_payment', 'partially_paid', 'paid')), 0) AS payable,
           COALESCE(sum(approved_retention_amount) FILTER (WHERE invoice_type IN ('progress', 'final')
                      AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0) AS withheld,
           COALESCE(sum(approved_gross_amount) FILTER (WHERE invoice_type = 'retention_release'
                      AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0) AS released
      FROM public.invoices WHERE contract_id = p_contract_id AND deleted_at IS NULL),
  pd AS (SELECT COALESCE(sum(py.amount_paid), 0) AS paid
           FROM public.payments py JOIN public.invoices i ON i.id = py.invoice_id
          WHERE i.contract_id = p_contract_id AND i.deleted_at IS NULL AND py.status = 'confirmed'),
  cho AS (SELECT count(*) AS pending FROM public.change_orders WHERE contract_id = p_contract_id AND status = 'submitted'),
  lw AS (SELECT lien_waiver_path IS NOT NULL AS ok FROM public.contract_closeout WHERE contract_id = p_contract_id)
  SELECT 'signed', (SELECT status IN ('executed', 'completed') FROM c), (SELECT status FROM c)
  UNION ALL SELECT 'invoices_decided', (SELECT open_count = 0 FROM iv), (SELECT open_count::text FROM iv)
  UNION ALL SELECT 'invoices_paid', (SELECT iv.payable - pd.paid <= 0 FROM iv, pd), (SELECT (iv.payable - pd.paid)::text FROM iv, pd)
  UNION ALL SELECT 'retention_released', (SELECT withheld - released <= 0 FROM iv), (SELECT (withheld - released)::text FROM iv)
  UNION ALL SELECT 'change_orders_decided', (SELECT pending = 0 FROM cho), (SELECT pending::text FROM cho)
  UNION ALL SELECT 'lien_waiver', COALESCE((SELECT ok FROM lw), FALSE), NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract's closeout for its page.
CREATE OR REPLACE FUNCTION public.fn_contract_closeout(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'checks', (SELECT jsonb_agg(jsonb_build_object('key', check_name, 'ok', passed, 'detail', detail))
                 FROM public.fn_contract_closeout_checks(p_contract_id)),
    'lien_waiver', CASE WHEN k.lien_waiver_path IS NULL THEN NULL ELSE jsonb_build_object(
                     'name', k.lien_waiver_name, 'added_at', k.lien_waiver_at,
                     'added_by', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = k.lien_waiver_by)) END,
    'closed_at', k.closed_at,
    'closed_by', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = k.closed_by),
    'final_amount', k.final_amount,
    'defect_liability_end_date', k.defect_liability_end_date)
    FROM (SELECT 1) one LEFT JOIN public.contract_closeout k ON k.contract_id = p_contract_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Put the final lien waiver on file (or replace it). Returns the replaced file's path, to remove.
CREATE OR REPLACE FUNCTION public.fn_set_lien_waiver(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_name TEXT, p_path TEXT, p_actor UUID)
RETURNS TEXT AS $$
DECLARE
  c      public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_old  TEXT;
BEGIN
  IF c.status <> 'executed' THEN
    RAISE EXCEPTION 'Only a signed contract that is still open takes a lien waiver' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO public.contract_closeout (organization_id, contract_id)
  VALUES (p_organization_id, c.id) ON CONFLICT (contract_id) DO NOTHING;
  SELECT lien_waiver_path INTO v_old FROM public.contract_closeout WHERE contract_id = c.id FOR UPDATE;
  UPDATE public.contract_closeout
     SET lien_waiver_name = left(p_name, 255), lien_waiver_path = p_path, lien_waiver_at = NOW(), lien_waiver_by = p_actor
   WHERE contract_id = c.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.lien_waiver_added', 'contract', c.id,
          jsonb_build_object('contract_number', c.contract_number, 'file_name', p_name));
  RETURN v_old;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The lien waiver's file, for someone who can see the contract.
CREATE OR REPLACE FUNCTION public.fn_lien_waiver_file(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('file_name', k.lien_waiver_name, 'file_path', k.lien_waiver_path)
    FROM public.contract_closeout k JOIN public.contracts c ON c.id = k.contract_id
   WHERE k.contract_id = p_contract_id AND c.project_id = p_project_id AND c.organization_id = p_organization_id
     AND k.lien_waiver_path IS NOT NULL
     AND public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Close a contract: every check passes; the final amount is locked and the defect period starts.
DROP FUNCTION IF EXISTS public.fn_close_contract(UUID, UUID, UUID);
CREATE OR REPLACE FUNCTION public.fn_close_contract(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c        public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_failed TEXT;
  v_billed NUMERIC;
BEGIN
  IF c.status = 'completed' THEN
    RAISE EXCEPTION 'The contract is already closed' USING ERRCODE = 'PT409';
  END IF;
  SELECT string_agg(check_name, ', ') INTO v_failed FROM public.fn_contract_closeout_checks(c.id) WHERE NOT passed;
  IF v_failed IS NOT NULL THEN
    RAISE EXCEPTION 'The contract can''t be closed yet: %', v_failed USING ERRCODE = 'PT422';
  END IF;
  v_billed := (public.fn_contract_invoice_totals(c.id) ->> 'billed')::numeric;

  PERFORM set_config('app.closeout_apply', 'on', true);
  UPDATE public.contract_closeout
     SET status = 'closed', closed_at = NOW(), closed_by = p_actor, final_amount = v_billed,
         defect_liability_end_date = CASE WHEN c.warranty_months IS NULL THEN NULL
                                          ELSE (CURRENT_DATE + make_interval(months => c.warranty_months))::date END
   WHERE contract_id = c.id AND status = 'open';
  UPDATE public.contracts SET status = 'completed' WHERE id = c.id;
  PERFORM set_config('app.closeout_apply', 'off', true);

  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.closed', 'contract', c.id,
          jsonb_build_object('contract_number', c.contract_number, 'final_amount', v_billed));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- What still stands in the way of closing a project.
CREATE OR REPLACE FUNCTION public.fn_project_closeout_checks(p_project_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_array(
    jsonb_build_object('key', 'contracts_closed',
      'count', (SELECT count(*) FROM public.contracts WHERE project_id = p_project_id AND status NOT IN ('completed', 'terminated'))),
    jsonb_build_object('key', 'approvals_finished',
      'count', (SELECT count(*) FROM public.approval_runs WHERE project_id = p_project_id AND status IN ('pending', 'on_hold'))),
    jsonb_build_object('key', 'bidding_finished',
      'count', (SELECT count(*) FROM public.bid_packages WHERE project_id = p_project_id AND status = 'open')));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The final account as it stands now (what close stores).
CREATE OR REPLACE FUNCTION public.fn_project_final_account_now(p_project_id UUID)
RETURNS JSONB AS $$
  WITH lines AS (
    SELECT jsonb_build_object(
             'label', public.fn_budget_line_label(s.budget_line_id) ->> 'label',
             'original_budget', s.original_amount, 'final_budget', s.revised_amount,
             'committed', s.committed_cost, 'final_cost', s.approved_cost, 'paid', s.paid_cost,
             'variance', s.revised_amount - s.approved_cost) AS r,
           s.cost_code AS sort_key, s.original_amount, s.revised_amount, s.committed_cost, s.approved_cost, s.paid_cost
      FROM public.v_budget_line_status s JOIN public.budgets b ON b.id = s.budget_id
     WHERE s.project_id = p_project_id AND b.status = 'approved'),
  vendors AS (
    SELECT jsonb_build_object(
             'vendor', v.company_name, 'contract', c.contract_number, 'title', c.title, 'status', c.status,
             'original_amount', c.original_contract_amount, 'final_amount', c.contract_amount,
             'final_cost', (t ->> 'billed')::numeric, 'paid', (t ->> 'paid')::numeric,
             'over_original', GREATEST((t ->> 'billed')::numeric - c.original_contract_amount, 0)) AS r,
           c.contract_number AS sort_key
      FROM public.contracts c JOIN public.vendors v ON v.id = c.vendor_id
      CROSS JOIN LATERAL (SELECT public.fn_contract_invoice_totals(c.id) AS t) x
     WHERE c.project_id = p_project_id AND c.status IN ('executed', 'completed'))
  SELECT jsonb_build_object(
    'lines', COALESCE((SELECT jsonb_agg(r ORDER BY sort_key) FROM lines), '[]'::jsonb),
    'vendors', COALESCE((SELECT jsonb_agg(r ORDER BY sort_key) FROM vendors), '[]'::jsonb),
    'totals', (SELECT jsonb_build_object(
                 'original_budget', COALESCE(sum(original_amount), 0), 'final_budget', COALESCE(sum(revised_amount), 0),
                 'committed', COALESCE(sum(committed_cost), 0), 'final_cost', COALESCE(sum(approved_cost), 0),
                 'paid', COALESCE(sum(paid_cost), 0), 'variance', COALESCE(sum(revised_amount - approved_cost), 0))
                 FROM lines));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The project's closeout for its tab: the checks while open, the stored final account once closed.
CREATE OR REPLACE FUNCTION public.fn_project_closeout(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  f public.project_final_accounts;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO f FROM public.project_final_accounts WHERE project_id = p_project_id;
  IF FOUND THEN
    RETURN jsonb_build_object(
      'closed', TRUE, 'completion_date', f.completion_date, 'notes', f.notes, 'closed_at', f.closed_at,
      'closed_by', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = f.closed_by),
      'lines', f.lines, 'vendors', f.vendors, 'totals', f.totals);
  END IF;
  RETURN jsonb_build_object(
    'closed', FALSE,
    'can_close', public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor),
    'status', (SELECT status FROM public.projects WHERE id = p_project_id),
    'checks', public.fn_project_closeout_checks(p_project_id))
    || public.fn_project_final_account_now(p_project_id);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Close a project: store its final account and make it read-only.
DROP FUNCTION IF EXISTS public.fn_close_project(UUID, UUID, UUID);
CREATE OR REPLACE FUNCTION public.fn_close_project(
  p_organization_id UUID, p_project_id UUID, p_completion_date DATE, p_notes TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  p        public.projects;
  v_failed TEXT;
  v_fa     JSONB;
BEGIN
  SELECT * INTO p FROM public.projects
   WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Only the project''s managers can close it' USING ERRCODE = 'PT403';
  END IF;
  IF p.status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'The project is already %', p.status USING ERRCODE = 'PT409';
  END IF;
  IF p_completion_date IS NULL OR p_completion_date > CURRENT_DATE THEN
    RAISE EXCEPTION 'The completion date can''t be in the future' USING ERRCODE = 'PT422';
  END IF;
  SELECT string_agg(x ->> 'key', ', ') INTO v_failed
    FROM jsonb_array_elements(public.fn_project_closeout_checks(p.id)) x WHERE (x ->> 'count')::int > 0;
  IF v_failed IS NOT NULL THEN
    RAISE EXCEPTION 'The project can''t be closed yet: %', v_failed USING ERRCODE = 'PT422';
  END IF;

  v_fa := public.fn_project_final_account_now(p.id);
  INSERT INTO public.project_final_accounts (project_id, organization_id, completion_date, notes, lines, vendors, totals, closed_by)
  VALUES (p.id, p_organization_id, p_completion_date, NULLIF(btrim(COALESCE(p_notes, '')), ''),
          v_fa -> 'lines', v_fa -> 'vendors', v_fa -> 'totals', p_actor);
  PERFORM set_config('app.closeout_apply', 'on', true);
  UPDATE public.projects SET status = 'completed' WHERE id = p.id;
  PERFORM set_config('app.closeout_apply', 'off', true);

  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'project.closed', 'project', p.id,
          jsonb_build_object('name', p.name, 'completion_date', p_completion_date, 'totals', v_fa -> 'totals'));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A closed project is read-only. Its status reaches 'completed' only through fn_close_project.
CREATE OR REPLACE FUNCTION public.fn_project_open_guard()
RETURNS TRIGGER AS $$
DECLARE
  v_row     JSONB := to_jsonb(COALESCE(NEW, OLD));
  v_project UUID;
BEGIN
  IF COALESCE(current_setting('app.closeout_apply', true), '') = 'on' THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  v_project := CASE WHEN TG_TABLE_NAME = 'budget_lines'
                    THEN (SELECT b.project_id FROM public.budgets b WHERE b.id = (v_row ->> 'budget_id')::uuid)
                    ELSE (v_row ->> 'project_id')::uuid END;
  IF EXISTS (SELECT 1 FROM public.projects WHERE id = v_project AND status = 'completed') THEN
    RAISE EXCEPTION 'The project is closed, so it can''t change' USING ERRCODE = 'PT409';
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['budgets', 'budget_lines', 'budget_changes', 'budget_snapshots', 'bid_packages', 'contracts',
                           'project_phases', 'project_wbs_items', 'tasks', 'schedule_baselines',
                           'project_folders', 'project_files'] LOOP
    EXECUTE format('CREATE TRIGGER trg_05_project_open BEFORE INSERT OR UPDATE OR DELETE ON public.%I
                    FOR EACH ROW EXECUTE FUNCTION public.fn_project_open_guard()', t);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.fn_project_closed_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF COALESCE(current_setting('app.closeout_apply', true), '') = 'on' THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'completed' AND OLD.status IS DISTINCT FROM 'completed' THEN
    RAISE EXCEPTION 'Close the project from its Closeout tab' USING ERRCODE = 'PT409';
  END IF;
  IF OLD.status = 'completed'
     AND (to_jsonb(NEW) - ARRAY['archived_at', 'archived_by', 'updated_at'])
         IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['archived_at', 'archived_by', 'updated_at']) THEN
    RAISE EXCEPTION 'The project is closed, so it can''t change' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_05_project_closed BEFORE UPDATE ON public.projects
  FOR EACH ROW EXECUTE FUNCTION public.fn_project_closed_guard();

-- A closed contract stays on the vendor's link (read-only: new invoices still need a signed, open contract).
CREATE OR REPLACE FUNCTION public.fn_contract_link_contract(p_token_hash TEXT)
RETURNS public.contracts AS $$
  SELECT c.* FROM public.contract_links l JOIN public.contracts c ON c.id = l.contract_id
   WHERE l.token_hash = p_token_hash AND l.revoked_at IS NULL AND c.status IN ('executed', 'completed');
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- A closed contract keeps counting: billing totals on the list, committed on the package card.
CREATE OR REPLACE FUNCTION public.fn_contracts(p_organization_id uuid, p_project_id uuid, p_actor uuid)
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
             'created_at', c.created_at,
             'invoice_totals', CASE WHEN c.status IN ('executed', 'completed') THEN public.fn_contract_invoice_totals(c.id) END,
             'signature_status', (SELECT e.status FROM public.docusign_envelopes e WHERE e.contract_id = c.id
                                   ORDER BY e.created_at DESC LIMIT 1)) ORDER BY c.created_at DESC)
      FROM public.contracts c
      JOIN public.vendors v ON v.id = c.vendor_id
      JOIN public.awards a ON a.id = c.award_id
     WHERE c.project_id = p_project_id AND c.organization_id = p_organization_id), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_budget_by_package(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_budget public.budgets;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO v_budget FROM public.budgets WHERE project_id = p_project_id AND status = 'approved';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('packages', '[]'::jsonb, 'unpackaged', NULL);
  END IF;

  RETURN jsonb_build_object(
    'packages', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', p.id, 'name', p.name, 'status', p.status, 'lines', x.lines, 'budget', x.budget,
               'award', CASE WHEN a.id IS NULL THEN NULL ELSE jsonb_build_object(
                          'vendor_name', v.company_name, 'amount', a.award_amount) END,
               'contract', CASE WHEN k.id IS NULL THEN NULL ELSE jsonb_build_object(
                             'id', k.id, 'number', k.contract_number, 'status', k.status, 'amount', k.contract_amount,
                             'original_amount', k.original_contract_amount) END,
               'committed', CASE WHEN k.status IN ('executed', 'completed') THEN k.contract_amount ELSE 0 END,
               'approved', x.approved, 'paid', x.paid,
               'pending_changes', COALESCE((SELECT sum(co.amount_change) FROM public.change_orders co
                                             WHERE co.contract_id = k.id AND co.status = 'submitted'), 0),
               'remaining', x.budget - CASE WHEN k.status IN ('executed', 'completed') THEN k.contract_amount ELSE 0 END)
             ORDER BY p.created_at)
        FROM public.bid_packages p
        CROSS JOIN LATERAL (
          SELECT count(*) AS lines, COALESCE(sum(s.revised_amount), 0) AS budget,
                 COALESCE(sum(s.approved_cost), 0) AS approved, COALESCE(sum(s.paid_cost), 0) AS paid
            FROM public.bid_package_lines pl JOIN public.v_budget_line_status s ON s.budget_line_id = pl.budget_line_id
           WHERE pl.bid_package_id = p.id) x
        LEFT JOIN public.awards a ON a.bid_package_id = p.id AND a.status = 'awarded'
        LEFT JOIN public.vendors v ON v.id = a.vendor_id
        LEFT JOIN public.contracts k ON k.award_id = a.id AND k.status <> 'terminated'
       WHERE p.project_id = p_project_id AND p.organization_id = p_organization_id AND p.status <> 'cancelled'), '[]'::jsonb),
    'unpackaged', (
      SELECT jsonb_build_object('lines', count(*), 'budget', COALESCE(sum(s.revised_amount), 0),
                                'committed', COALESCE(sum(s.committed_cost), 0),
                                'approved', COALESCE(sum(s.approved_cost), 0), 'paid', COALESCE(sum(s.paid_cost), 0),
                                'remaining', COALESCE(sum(s.revised_amount - s.committed_cost), 0))
        FROM public.v_budget_line_status s
       WHERE s.budget_id = v_budget.id
         AND NOT EXISTS (SELECT 1 FROM public.bid_package_lines pl JOIN public.bid_packages p ON p.id = pl.bid_package_id
                          WHERE pl.budget_line_id = s.budget_line_id AND p.status <> 'cancelled')));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract page shows its closeout.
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
                               'invoice_totals', public.fn_contract_invoice_totals(p_contract_id),
                               'closeout', public.fn_contract_closeout(p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Retention is paid only once the vendor's final lien waiver is on file.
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
  IF i.invoice_type = 'retention_release' AND NOT EXISTS (
       SELECT 1 FROM public.contract_closeout k WHERE k.contract_id = i.contract_id AND k.lien_waiver_path IS NOT NULL) THEN
    RAISE EXCEPTION 'Add %''s final lien waiver on contract % before paying retention.',
      v.company_name, (SELECT contract_number FROM public.contracts WHERE id = i.contract_id) USING ERRCODE = 'PT409';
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

-- The Payments list says when a retention release still waits for the lien waiver.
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
                 'insurance_expired', v.insurance_expiration_date IS NOT NULL AND v.insurance_expiration_date < CURRENT_DATE,
                 'invoice_type', i.invoice_type,
                 'lien_waiver_missing', i.invoice_type = 'retention_release' AND NOT EXISTS (
                    SELECT 1 FROM public.contract_closeout k WHERE k.contract_id = c.id AND k.lien_waiver_path IS NOT NULL)) x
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

REVOKE ALL ON FUNCTION public.fn_contract_closeout_checks(UUID), public.fn_contract_closeout(UUID),
  public.fn_set_lien_waiver(UUID, UUID, UUID, TEXT, TEXT, UUID), public.fn_lien_waiver_file(UUID, UUID, UUID, UUID),
  public.fn_close_contract(UUID, UUID, UUID, UUID), public.fn_project_closeout_checks(UUID),
  public.fn_project_final_account_now(UUID), public.fn_project_closeout(UUID, UUID, UUID),
  public.fn_close_project(UUID, UUID, DATE, TEXT, UUID), public.fn_project_open_guard(), public.fn_project_closed_guard()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_contract_closeout(UUID),
  public.fn_set_lien_waiver(UUID, UUID, UUID, TEXT, TEXT, UUID), public.fn_lien_waiver_file(UUID, UUID, UUID, UUID),
  public.fn_close_contract(UUID, UUID, UUID, UUID), public.fn_project_closeout(UUID, UUID, UUID),
  public.fn_close_project(UUID, UUID, DATE, TEXT, UUID)
  TO service_role;

COMMIT;
