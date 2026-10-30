BEGIN;

-- Delegation (Phase 4): someone who is away names a colleague who approves for
-- them between two dates. The delegate can decide every step the away person
-- could (by role or by name), and the history records "on behalf of". One hop:
-- a delegate's own delegation is not followed. The away person keeps access.

CREATE TABLE public.approval_delegations (
  id                UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  user_id           UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  delegate_user_id  UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  starts_on         DATE         NOT NULL,
  ends_on           DATE         NOT NULL,
  created_by        UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at        TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  cancelled_at      TIMESTAMPTZ,
  CONSTRAINT chk_approval_delegations_dates CHECK (ends_on >= starts_on),
  CONSTRAINT chk_approval_delegations_self CHECK (delegate_user_id <> user_id)
);
CREATE INDEX idx_approval_delegations_delegate ON public.approval_delegations (organization_id, delegate_user_id)
  WHERE cancelled_at IS NULL;
COMMENT ON TABLE public.approval_delegations IS 'Who approves for someone while they are away (dates inclusive, in the organization''s timezone). Cancelled rows are kept for the history.';

ALTER TABLE public.approval_delegations ENABLE ROW LEVEL SECURITY;
CREATE POLICY manager_read ON public.approval_delegations FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('approvals.manage')));
REVOKE ALL ON public.approval_delegations FROM anon, authenticated;
GRANT SELECT ON public.approval_delegations TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.approval_delegations TO service_role;

ALTER TABLE public.approval_decisions ADD COLUMN on_behalf_of UUID REFERENCES public.users(id) ON DELETE RESTRICT;
COMMENT ON COLUMN public.approval_decisions.on_behalf_of IS 'The away person a delegate decided for; NULL when the actor decided in their own right.';

CREATE OR REPLACE FUNCTION public.fn_save_delegation(
  p_organization_id UUID, p_user_id UUID, p_delegate_user_id UUID, p_starts_on DATE, p_ends_on DATE, p_actor UUID
)
RETURNS SETOF public.approval_delegations AS $$
DECLARE
  v_row public.approval_delegations;
BEGIN
  IF p_user_id IS DISTINCT FROM p_actor THEN
    PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.memberships
                  WHERE organization_id = p_organization_id AND user_id = p_user_id AND is_active) THEN
    RAISE EXCEPTION 'Choose an active member who will be away' USING ERRCODE = 'PT422';
  END IF;
  IF p_delegate_user_id IS NULL OR p_delegate_user_id = p_user_id THEN
    RAISE EXCEPTION 'Choose someone else to approve while they are away' USING ERRCODE = 'PT422';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.memberships
                  WHERE organization_id = p_organization_id AND user_id = p_delegate_user_id AND is_active) THEN
    RAISE EXCEPTION 'The delegate must be an active member' USING ERRCODE = 'PT422';
  END IF;
  IF p_starts_on IS NULL OR p_ends_on IS NULL OR p_ends_on < p_starts_on THEN
    RAISE EXCEPTION 'The last day away must be on or after the first' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.approval_delegations
              WHERE organization_id = p_organization_id AND user_id = p_user_id AND cancelled_at IS NULL
                AND starts_on <= p_ends_on AND ends_on >= p_starts_on) THEN
    RAISE EXCEPTION 'These dates overlap another time away; cancel that one first' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO public.approval_delegations (organization_id, user_id, delegate_user_id, starts_on, ends_on, created_by)
  VALUES (p_organization_id, p_user_id, p_delegate_user_id, p_starts_on, p_ends_on, p_actor)
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_cancel_delegation(p_organization_id UUID, p_delegation_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_row public.approval_delegations;
BEGIN
  SELECT * INTO v_row FROM public.approval_delegations
   WHERE id = p_delegation_id AND organization_id = p_organization_id AND cancelled_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_row.user_id IS DISTINCT FROM p_actor THEN
    PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  END IF;
  UPDATE public.approval_delegations SET cancelled_at = NOW() WHERE id = p_delegation_id;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Whose place p_user takes at a step: NULL when they approve it in their own
-- right (or not at all); else the away direct approver whose delegation, active
-- today, names them. One hop only.
CREATE OR REPLACE FUNCTION public.fn_step_acting_for(
  p_organization_id UUID, p_role TEXT, p_approver_user_id UUID, p_user UUID
)
RETURNS UUID AS $$
  SELECT CASE WHEN EXISTS (
                SELECT 1 FROM public.memberships m
                 WHERE m.organization_id = p_organization_id AND m.user_id = p_user AND m.is_active
                   AND (m.role = p_role OR m.user_id = p_approver_user_id)) THEN NULL
         ELSE (SELECT d.user_id
                 FROM public.approval_delegations d
                 JOIN public.memberships away ON away.organization_id = d.organization_id AND away.user_id = d.user_id
                                             AND away.is_active
                                             AND (away.role = p_role OR away.user_id = p_approver_user_id)
                 JOIN public.memberships deleg ON deleg.organization_id = d.organization_id
                                              AND deleg.user_id = d.delegate_user_id AND deleg.is_active
                WHERE d.organization_id = p_organization_id AND d.delegate_user_id = p_user
                  AND d.cancelled_at IS NULL
                  AND public.fn_org_today(p_organization_id) BETWEEN d.starts_on AND d.ends_on
                ORDER BY d.starts_on, d.created_at LIMIT 1) END;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- A step's approver: an active member holding its role or named on it, or the
-- delegate of one who is away.
CREATE OR REPLACE FUNCTION public.fn_is_step_approver(
  p_organization_id UUID, p_role TEXT, p_approver_user_id UUID, p_user UUID
)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (
           SELECT 1 FROM public.memberships m
            WHERE m.organization_id = p_organization_id AND m.user_id = p_user AND m.is_active
              AND (m.role = p_role OR m.user_id = p_approver_user_id))
      OR public.fn_step_acting_for(p_organization_id, p_role, p_approver_user_id, p_user) IS NOT NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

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
  v_for    UUID;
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
  v_for := public.fn_step_acting_for(p_organization_id, v_step.approver_role, v_step.approver_user_id, p_actor);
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
      UPDATE public.approval_run_steps
         SET status = 'current',
             due_on = public.fn_approval_due_on(p_organization_id, public.fn_org_today(p_organization_id), due_days, due_day_type)
       WHERE run_id = p_run_id AND position = v_next;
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

  -- The step's clock stops on hold or while a clarification is awaited, and
  -- runs again once neither applies.
  IF p_action IN ('on_hold', 'clarification_requested') THEN
    UPDATE public.approval_run_steps SET paused_on = COALESCE(paused_on, public.fn_org_today(p_organization_id))
     WHERE run_id = p_run_id AND position = v_step.position;
  ELSIF p_action = 'hold_released' THEN
    PERFORM public.fn_approval_resume_clock(p_run_id);
  END IF;

  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, amount, notes, actor, on_behalf_of)
  VALUES (p_organization_id, p_run_id, v_step.position, p_action, v_amount, NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor,
          v_for);

  IF v_run.finished_at IS NOT NULL THEN
    PERFORM public.fn_approval_finished(p_run_id);
  END IF;
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_save_delegation(UUID, UUID, UUID, DATE, DATE, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_cancel_delegation(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_step_acting_for(UUID, TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_save_delegation(UUID, UUID, UUID, DATE, DATE, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_cancel_delegation(UUID, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_step_acting_for(UUID, TEXT, UUID, UUID) TO service_role;

COMMIT;
