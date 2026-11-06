-- Task 7.10, first part: change requests to an approved budget. One request adds an
-- amount to a line, funded from another line, a contingency line or additional
-- funding. It goes through the approval engine (process 'budget_change'); approval
-- writes budget_adjustments, so the figures and the history follow.
BEGIN;

ALTER TABLE public.budget_lines ADD COLUMN is_contingency BOOLEAN NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN public.budget_lines.is_contingency IS 'A contingency line: a change request can draw on it, and the budget shows what is left.';

CREATE TABLE public.budget_changes (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL REFERENCES public.projects(id)      ON DELETE RESTRICT,
  budget_id        UUID          NOT NULL REFERENCES public.budgets(id)       ON DELETE RESTRICT,
  change_number    INTEGER       NOT NULL CHECK (change_number > 0),
  title            VARCHAR(200)  NOT NULL CHECK (btrim(title) <> ''),
  reason           TEXT          NOT NULL CHECK (btrim(reason) <> ''),
  source           VARCHAR(20)   NOT NULL CHECK (source IN ('client_instruction', 'variation', 'site_change')),
  amount           DECIMAL(15,2) NOT NULL CHECK (amount > 0),
  schedule_days    INTEGER       NOT NULL DEFAULT 0 CHECK (schedule_days >= 0),
  funding          VARCHAR(12)   NOT NULL CHECK (funding IN ('line', 'contingency', 'additional')),
  to_line_id       UUID          NOT NULL REFERENCES public.budget_lines(id)  ON DELETE RESTRICT,
  from_line_id     UUID          REFERENCES public.budget_lines(id)           ON DELETE RESTRICT,
  status           VARCHAR(12)   NOT NULL DEFAULT 'in_review'
                                 CHECK (status IN ('in_review', 'approved', 'rejected', 'withdrawn')),
  run_id           UUID          REFERENCES public.approval_runs(id)          ON DELETE RESTRICT,
  requested_by     UUID          NOT NULL REFERENCES public.users(id)         ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_budget_changes_number UNIQUE (budget_id, change_number),
  CONSTRAINT chk_budget_changes_source_line CHECK ((funding = 'additional') = (from_line_id IS NULL)),
  CONSTRAINT chk_budget_changes_two_lines CHECK (from_line_id IS DISTINCT FROM to_line_id)
);
COMMENT ON TABLE public.budget_changes IS 'A requested change to an approved budget. Approval applies it through budget_adjustments; rejected or withdrawn requests change nothing.';
COMMENT ON COLUMN public.budget_changes.schedule_days IS 'Expected schedule impact in days. Recorded only.';
CREATE INDEX idx_budget_changes_project ON public.budget_changes (project_id);
CREATE INDEX idx_budget_changes_to_line ON public.budget_changes (to_line_id);
CREATE INDEX idx_budget_changes_from_line ON public.budget_changes (from_line_id) WHERE from_line_id IS NOT NULL;

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.budget_changes
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_budget_changes_updated_at BEFORE UPDATE ON public.budget_changes
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();

ALTER TABLE public.budget_changes ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_read ON public.budget_changes FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
REVOKE ALL ON public.budget_changes FROM anon, authenticated;
GRANT SELECT ON public.budget_changes TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.budget_changes TO service_role;

CREATE OR REPLACE FUNCTION public.fn_budget_detail(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_edit   BOOLEAN := public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor);
  v_budget public.budgets;
  v_run    UUID;
  v_lines  JSONB;
BEGIN
  SELECT * INTO v_budget FROM public.budgets
   WHERE project_id = p_project_id AND organization_id = p_organization_id;
  IF NOT FOUND OR (v_budget.status = 'draft' AND NOT v_edit) THEN
    RETURN jsonb_build_object('budget', NULL, 'lines', '[]'::jsonb, 'totals', NULL, 'can_edit', v_edit);
  END IF;

  SELECT id INTO v_run FROM public.approval_runs
   WHERE process_key = 'budget' AND subject_id = v_budget.id AND status IN ('pending', 'on_hold');

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', s.budget_line_id, 'cost_code_id', l.cost_code_id, 'cost_code', s.cost_code,
           'cost_code_name', s.cost_code_name, 'top_code', top.code, 'top_name', top.name,
           'phase_id', l.phase_id, 'phase_name', ph.name,
           'wbs_item_id', l.wbs_item_id, 'wbs_name', w.name,
           'cost_type_id', l.cost_type_id, 'cost_type_name', t.name,
           'description', l.description, 'original_amount', s.original_amount,
           'adjustments_total', s.adjustments_total, 'revised_amount', s.revised_amount,
           'committed_cost', s.committed_cost, 'reserved_budget', s.reserved_budget,
           'approved_cost', s.approved_cost, 'paid_cost', s.paid_cost,
           'uncommitted_budget', s.uncommitted_budget, 'forecast_at_completion', s.forecast_at_completion,
           'forecast_variance', s.forecast_variance, 'forecast_uncommitted', l.forecast_uncommitted,
           'forecast_note', l.forecast_note, 'forecast_updated_at', l.forecast_updated_at,
           'forecast_updated_by_name', COALESCE(NULLIF(u.full_name, ''), u.email),
           'is_contingency', l.is_contingency)
           ORDER BY s.cost_code, ph.position NULLS FIRST, w.name NULLS FIRST, t.sort_order NULLS FIRST), '[]'::jsonb)
    INTO v_lines
    FROM public.v_budget_line_status s
    JOIN public.budget_lines l ON l.id = s.budget_line_id
    LEFT JOIN public.project_phases ph ON ph.id = l.phase_id
    LEFT JOIN public.project_wbs_items w ON w.id = l.wbs_item_id
    LEFT JOIN public.cost_types t ON t.id = l.cost_type_id
    LEFT JOIN public.users u ON u.id = l.forecast_updated_by
    CROSS JOIN LATERAL (
      WITH RECURSIVE up AS (
        SELECT id, parent_id, code, name FROM public.cost_codes WHERE id = l.cost_code_id
        UNION ALL
        SELECT c.id, c.parent_id, c.code, c.name FROM public.cost_codes c JOIN up ON c.id = up.parent_id
      )
      SELECT code, name FROM up WHERE parent_id IS NULL LIMIT 1
    ) top
   WHERE s.budget_id = v_budget.id;

  RETURN jsonb_build_object(
    'budget', jsonb_build_object('id', v_budget.id, 'status', v_budget.status, 'in_review', v_run IS NOT NULL,
                                 'run_id', v_run, 'approved_by', v_budget.approved_by,
                                 'approved_at', v_budget.approved_at, 'currency', v_budget.currency),
    'lines', v_lines,
    'totals', (SELECT jsonb_build_object(
                        'budget', COALESCE(sum(revised_amount), 0), 'committed', COALESCE(sum(committed_cost), 0),
                        'paid', COALESCE(sum(paid_cost), 0), 'forecast', COALESCE(sum(forecast_at_completion), 0),
                        'remaining', COALESCE(sum(uncommitted_budget), 0), 'variance', COALESCE(sum(forecast_variance), 0),
                        'contingency_left', COALESCE(sum(uncommitted_budget) FILTER (
                          WHERE budget_line_id IN (SELECT id FROM public.budget_lines
                                                    WHERE budget_id = v_budget.id AND is_contingency)), 0))
                 FROM public.v_budget_line_status WHERE budget_id = v_budget.id),
    'can_edit', v_edit);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The name shown for a line in a change request.
CREATE OR REPLACE FUNCTION public.fn_budget_line_label(p_line_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('id', l.id, 'label',
           c.code || ' ' || c.name || COALESCE(' · ' || NULLIF(concat_ws(' · ', ph.name, w.name, t.name), ''), ''))
    FROM public.budget_lines l
    JOIN public.cost_codes c ON c.id = l.cost_code_id
    LEFT JOIN public.project_phases ph ON ph.id = l.phase_id
    LEFT JOIN public.project_wbs_items w ON w.id = l.wbs_item_id
    LEFT JOIN public.cost_types t ON t.id = l.cost_type_id
   WHERE l.id = p_line_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_budget_changes(p_organization_id UUID, p_project_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', b.id, 'number', b.change_number, 'title', b.title, 'reason', b.reason, 'source', b.source,
           'amount', b.amount, 'schedule_days', b.schedule_days, 'funding', b.funding, 'status', b.status,
           'run_id', b.run_id, 'requested_by', b.requested_by,
           'requested_by_name', COALESCE(NULLIF(u.full_name, ''), u.email), 'created_at', b.created_at,
           'to_line', public.fn_budget_line_label(b.to_line_id),
           'from_line', CASE WHEN b.from_line_id IS NULL THEN NULL ELSE public.fn_budget_line_label(b.from_line_id) END)
           ORDER BY b.change_number DESC), '[]'::jsonb)
    FROM public.budget_changes b
    JOIN public.users u ON u.id = b.requested_by
   WHERE b.organization_id = p_organization_id AND b.project_id = p_project_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_set_budget_line_contingency(
  p_organization_id UUID, p_project_id UUID, p_line_id UUID, p_is_contingency BOOLEAN, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  UPDATE public.budget_lines l SET is_contingency = p_is_contingency
    FROM public.budgets b
   WHERE l.id = p_line_id AND b.id = l.budget_id
     AND b.project_id = p_project_id AND b.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_request_budget_change(
  p_organization_id UUID, p_project_id UUID, p_to_line_id UUID, p_funding TEXT, p_from_line_id UUID,
  p_amount NUMERIC, p_title TEXT, p_reason TEXT, p_source TEXT, p_schedule_days INTEGER, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_budget  public.budgets;
  v_number  INTEGER;
  v_id      UUID;
  v_run     UUID;
  v_held    NUMERIC;
  v_marked  BOOLEAN;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  SELECT * INTO v_budget FROM public.budgets
   WHERE project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND OR v_budget.status <> 'approved' THEN
    RAISE EXCEPTION 'Changes open once the budget is approved' USING ERRCODE = 'PT409';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.budget_lines WHERE id = p_to_line_id AND budget_id = v_budget.id) THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
  IF btrim(COALESCE(p_title, '')) = '' OR btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Add a title and a reason' USING ERRCODE = 'PT422';
  END IF;

  IF p_funding = 'additional' THEN
    IF p_from_line_id IS NOT NULL THEN
      RAISE EXCEPTION 'Additional funding does not come from a line' USING ERRCODE = 'PT422';
    END IF;
  ELSE
    IF p_from_line_id IS NULL THEN
      RAISE EXCEPTION 'Choose the line the money comes from' USING ERRCODE = 'PT422';
    END IF;
    IF p_from_line_id = p_to_line_id THEN
      RAISE EXCEPTION 'Choose two different lines' USING ERRCODE = 'PT422';
    END IF;
    SELECT s.revised_amount, l.is_contingency INTO v_held, v_marked
      FROM public.v_budget_line_status s JOIN public.budget_lines l ON l.id = s.budget_line_id
     WHERE s.budget_line_id = p_from_line_id AND s.budget_id = v_budget.id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
    END IF;
    IF p_funding = 'contingency' AND NOT v_marked THEN
      RAISE EXCEPTION 'That line is not marked as contingency' USING ERRCODE = 'PT422';
    END IF;
    IF p_amount > v_held THEN
      RAISE EXCEPTION 'That line holds %, which is less than the amount', v_held USING ERRCODE = 'PT422';
    END IF;
  END IF;

  SELECT COALESCE(max(change_number), 0) + 1 INTO v_number FROM public.budget_changes WHERE budget_id = v_budget.id;
  INSERT INTO public.budget_changes (organization_id, project_id, budget_id, change_number, title, reason, source,
                                     amount, schedule_days, funding, to_line_id, from_line_id, requested_by)
  VALUES (p_organization_id, p_project_id, v_budget.id, v_number, btrim(p_title), btrim(p_reason), p_source,
          p_amount, COALESCE(p_schedule_days, 0), p_funding, p_to_line_id, p_from_line_id, p_actor)
  RETURNING id INTO v_id;

  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'budget_change', v_id, p_project_id,
    left('Budget change ' || v_number || ': ' || btrim(p_title), 200), p_amount, p_actor);
  UPDATE public.budget_changes SET run_id = v_run WHERE id = v_id;
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of the budget_change process.
CREATE OR REPLACE FUNCTION public.fn_budget_change_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  v_run    public.approval_runs;
  v_change public.budget_changes;
  v_reason TEXT;
  v_kind   TEXT;
  v_pair   UUID := gen_random_uuid();
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO v_change FROM public.budget_changes WHERE id = v_run.subject_id FOR UPDATE;
  IF NOT FOUND OR v_change.status <> 'in_review' THEN
    RETURN;
  END IF;
  IF v_run.status <> 'approved' THEN
    UPDATE public.budget_changes
       SET status = CASE WHEN v_run.status = 'rejected' THEN 'rejected' ELSE 'withdrawn' END
     WHERE id = v_change.id;
    RETURN;
  END IF;

  v_reason := 'Budget change ' || v_change.change_number || ': ' || v_change.title;
  IF v_change.funding = 'additional' THEN
    INSERT INTO public.budget_adjustments (organization_id, budget_line_id, kind, amount, reason, created_by)
    VALUES (v_change.organization_id, v_change.to_line_id, 'funding', v_change.amount, v_reason, v_change.requested_by);
  ELSE
    v_kind := CASE WHEN v_change.funding = 'contingency' THEN 'contingency' ELSE 'transfer' END;
    INSERT INTO public.budget_adjustments (organization_id, budget_line_id, kind, amount, transfer_id, reason, created_by)
    VALUES (v_change.organization_id, v_change.from_line_id, v_kind, -v_change.amount, v_pair, v_reason, v_change.requested_by),
           (v_change.organization_id, v_change.to_line_id,   v_kind,  v_change.amount, v_pair, v_reason, v_change.requested_by);
  END IF;
  UPDATE public.budget_changes SET status = 'approved' WHERE id = v_change.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

INSERT INTO public.approval_processes (key, label, description, has_amount, actions, sort_order, on_finish) VALUES
  ('budget_change', 'Budget change', 'Approving a change to an approved project budget.', TRUE,
   ARRAY['clarification_requested', 'on_hold'], 65, 'public.fn_budget_change_finished(uuid)'::regprocedure);

REVOKE ALL ON FUNCTION
  public.fn_budget_line_label(UUID),
  public.fn_budget_changes(UUID, UUID),
  public.fn_set_budget_line_contingency(UUID, UUID, UUID, BOOLEAN, UUID),
  public.fn_request_budget_change(UUID, UUID, UUID, TEXT, UUID, NUMERIC, TEXT, TEXT, TEXT, INTEGER, UUID),
  public.fn_budget_change_finished(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_budget_changes(UUID, UUID),
  public.fn_set_budget_line_contingency(UUID, UUID, UUID, BOOLEAN, UUID),
  public.fn_request_budget_change(UUID, UUID, UUID, TEXT, UUID, NUMERIC, TEXT, TEXT, TEXT, INTEGER, UUID),
  public.fn_budget_change_finished(UUID)
  TO service_role;

COMMIT;
