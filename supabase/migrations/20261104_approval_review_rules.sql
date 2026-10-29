BEGIN;

-- Approval review rules (Phase 3):
--   * While a question to the submitter is open, the step cannot be approved
--     (or asked again); it can still be rejected, sent back or put on hold.
--   * approvals.one_step_per_person: when on, someone who approved one step of
--     a request cannot approve a later step of it. Off by default.
--   * Clearer wording for approvals.later_steps_can_increase.

INSERT INTO public.setting_definitions
  (key, module, label, description, value_type, default_value, allowed_levels, edit_permission, sort_order)
VALUES
  ('approvals.one_step_per_person', 'Approvals', 'One approval per person',
   'A person who approved one step of a request cannot approve a later step of it, even when they hold the later step''s role.',
   'boolean', 'false', ARRAY['organization'], 'approvals.manage', 30);

UPDATE public.setting_definitions
   SET label = 'Final approvers can overrule a reduction',
       description = 'If an approver lowers the amount, a later approver can raise it back, up to the amount originally requested. When off, a reduction can only stay the same or go lower.'
 WHERE key = 'approvals.later_steps_can_increase';

-- Whether p_user approved an earlier step of the request while
-- approvals.one_step_per_person is on.
CREATE OR REPLACE FUNCTION public.fn_approved_earlier_step(p_run public.approval_runs, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT COALESCE((public.fn_setting(p_run.organization_id, 'approvals.one_step_per_person', p_run.project_id) #>> '{}')::boolean, FALSE)
     AND EXISTS (SELECT 1 FROM public.approval_run_steps
                  WHERE run_id = p_run.id AND status = 'approved' AND decided_by = p_user);
$$ LANGUAGE sql STABLE SET search_path = public, pg_temp;

-- A decision at the request's current step.
--   approved            the step approves the amount in front of it
--   partial_approved    approves less than that amount; the rest of the chain sees the new amount
--   amount_adjusted     sets the recommended amount and approves: up to the amount in front of
--                       it, or up to the requested amount when later steps may raise it
--   rejected            ends the request (reason required)
--   revision_requested  returns it to the submitter to change and submit again (reason required)
--   clarification_requested  asks the submitter a question; the request stays at this step and
--                       cannot be approved until the submitter answers
--   on_hold / hold_released  pauses and resumes the request
CREATE OR REPLACE FUNCTION public.fn_decide_approval(
  p_organization_id UUID, p_run_id UUID, p_action TEXT, p_amount NUMERIC, p_notes TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run    public.approval_runs;
  v_step   public.approval_run_steps;
  p        public.approval_processes;
  v_amount NUMERIC;
  v_max    NUMERIC;
  v_next   SMALLINT;
  v_sod    BOOLEAN;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  SELECT * INTO p FROM public.approval_processes WHERE key = v_run.process_key;

  IF p_action IS NULL OR p_action NOT IN ('approved', 'partial_approved', 'amount_adjusted', 'rejected',
       'revision_requested', 'clarification_requested', 'on_hold', 'hold_released') THEN
    RAISE EXCEPTION 'Unknown decision: %', COALESCE(p_action, 'none') USING ERRCODE = 'PT422';
  END IF;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;

  SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = p_run_id AND position = v_run.current_position;
  IF NOT public.fn_is_step_approver(p_organization_id, v_step.approver_role, v_step.approver_user_id, p_actor) THEN
    RAISE EXCEPTION 'You are not an approver for the current step' USING ERRCODE = 'PT403';
  END IF;
  v_sod := COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  IF v_sod AND p_actor = v_run.submitted_by THEN
    RAISE EXCEPTION 'You submitted this request, so someone else must decide it' USING ERRCODE = 'PT403';
  END IF;
  -- While a question to the submitter is open, the step cannot approve or ask again.
  IF v_run.awaiting_clarification
     AND p_action IN ('approved', 'partial_approved', 'amount_adjusted', 'clarification_requested') THEN
    RAISE EXCEPTION 'Waiting for the submitter to answer the question' USING ERRCODE = 'PT409';
  END IF;
  IF p_action IN ('approved', 'partial_approved', 'amount_adjusted')
     AND public.fn_approved_earlier_step(v_run, p_actor) THEN
    RAISE EXCEPTION 'You approved an earlier step of this request, so someone else must approve this one'
      USING ERRCODE = 'PT403';
  END IF;

  IF p_action IN ('partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold', 'hold_released')
     AND NOT (CASE p_action WHEN 'hold_released' THEN 'on_hold' ELSE p_action END) = ANY (v_step.allowed_actions) THEN
    RAISE EXCEPTION 'That action is not allowed at this step' USING ERRCODE = 'PT422';
  END IF;
  IF p_action = 'hold_released' AND v_run.status <> 'on_hold' THEN
    RAISE EXCEPTION 'The request is not on hold' USING ERRCODE = 'PT409';
  END IF;
  IF v_run.status = 'on_hold'
     AND p_action NOT IN ('hold_released', 'rejected', 'revision_requested', 'clarification_requested') THEN
    RAISE EXCEPTION 'Release the hold first' USING ERRCODE = 'PT409';
  END IF;
  IF p_action IN ('rejected', 'revision_requested', 'clarification_requested') AND btrim(COALESCE(p_notes, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason; it is sent to the submitter' USING ERRCODE = 'PT422';
  END IF;

  IF p_action IN ('partial_approved', 'amount_adjusted') THEN
    IF p_amount IS NULL OR p_amount <= 0 THEN
      RAISE EXCEPTION 'Enter an amount above zero' USING ERRCODE = 'PT422';
    END IF;
    IF p_action = 'partial_approved' AND p_amount >= v_run.current_amount THEN
      RAISE EXCEPTION 'A partial approval must be less than %', v_run.current_amount USING ERRCODE = 'PT422';
    END IF;
    v_max := public.fn_approval_max_amount(v_run);
    IF p_amount > v_max THEN
      RAISE EXCEPTION '%', CASE WHEN v_max < v_run.requested_amount
                                THEN format('An earlier step approved %s; a later step cannot raise it', v_max)
                                ELSE format('The amount cannot exceed the requested %s', v_max) END
        USING ERRCODE = 'PT422';
    END IF;
  ELSIF p_amount IS NOT NULL THEN
    RAISE EXCEPTION 'Only a partial or adjusted approval takes an amount' USING ERRCODE = 'PT422';
  END IF;

  IF p_action IN ('approved', 'partial_approved', 'amount_adjusted') THEN
    v_amount := COALESCE(p_amount, v_run.current_amount);
    UPDATE public.approval_run_steps
       SET status = 'approved', approved_amount = v_amount, decided_by = p_actor, decided_at = clock_timestamp()
     WHERE run_id = p_run_id AND position = v_run.current_position;
    SELECT min(position) INTO v_next FROM public.approval_run_steps
     WHERE run_id = p_run_id AND position > v_run.current_position;
    IF v_next IS NULL THEN
      UPDATE public.approval_runs
         SET status = 'approved', current_amount = v_amount, current_position = NULL,
             awaiting_clarification = FALSE, finished_at = clock_timestamp()
       WHERE id = p_run_id RETURNING * INTO v_run;
    ELSE
      UPDATE public.approval_run_steps SET status = 'current' WHERE run_id = p_run_id AND position = v_next;
      UPDATE public.approval_runs
         SET current_amount = v_amount, current_position = v_next, awaiting_clarification = FALSE
       WHERE id = p_run_id RETURNING * INTO v_run;
    END IF;
  ELSIF p_action IN ('rejected', 'revision_requested') THEN
    UPDATE public.approval_runs
       SET status = p_action, current_position = NULL, awaiting_clarification = FALSE, finished_at = clock_timestamp()
     WHERE id = p_run_id RETURNING * INTO v_run;
  ELSIF p_action = 'clarification_requested' THEN
    UPDATE public.approval_runs SET awaiting_clarification = TRUE WHERE id = p_run_id RETURNING * INTO v_run;
  ELSE
    UPDATE public.approval_runs SET status = CASE p_action WHEN 'on_hold' THEN 'on_hold' ELSE 'pending' END
     WHERE id = p_run_id RETURNING * INTO v_run;
  END IF;

  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, amount, notes, actor)
  VALUES (p_organization_id, p_run_id, v_step.position, p_action, v_amount, NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor);

  IF v_run.finished_at IS NOT NULL THEN
    PERFORM public.fn_approval_finished(p_run_id);
  END IF;
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Requests waiting on p_user: under way, at a step they may decide, not their
-- own while separation of duties is on, and not one whose earlier step they
-- approved while one approval per person is on.
CREATE OR REPLACE FUNCTION public.fn_approval_inbox(p_organization_id UUID, p_user UUID)
RETURNS SETOF public.approval_runs AS $$
  SELECT r.*
    FROM public.approval_runs r
    JOIN public.approval_run_steps s ON s.run_id = r.id AND s.position = r.current_position
   WHERE r.organization_id = p_organization_id
     AND r.status IN ('pending', 'on_hold')
     AND public.fn_is_step_approver(p_organization_id, s.approver_role, s.approver_user_id, p_user)
     AND (r.submitted_by <> p_user
          OR NOT COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', r.project_id) #>> '{}')::boolean, TRUE))
     AND NOT public.fn_approved_earlier_step(r, p_user)
   ORDER BY r.submitted_at;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_approved_earlier_step(public.approval_runs, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_approved_earlier_step(public.approval_runs, UUID) TO service_role;

COMMIT;
