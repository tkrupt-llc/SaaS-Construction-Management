BEGIN;

-- Check the permission before looking the record up, so someone without it is
-- refused the same way whether or not the id exists (and the permission matrix
-- test can call these with made-up ids).

CREATE OR REPLACE FUNCTION public.fn_reassign_approval(
  p_organization_id UUID, p_run_id UUID, p_to_user UUID, p_reason TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run   public.approval_runs;
  v_sod   BOOLEAN;
  v_today DATE;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;
  IF p_to_user IS NULL OR NOT EXISTS (SELECT 1 FROM public.memberships
                                       WHERE organization_id = p_organization_id AND user_id = p_to_user AND is_active) THEN
    RAISE EXCEPTION 'Choose an active member to approve this step' USING ERRCODE = 'PT422';
  END IF;
  IF btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason for moving the request' USING ERRCODE = 'PT422';
  END IF;
  v_sod := COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  IF v_sod AND p_to_user = v_run.submitted_by THEN
    RAISE EXCEPTION 'The submitter cannot approve their own request' USING ERRCODE = 'PT403';
  END IF;

  -- A fresh clock for the new approver; it stays stopped while the request is
  -- on hold or waiting for a clarification answer.
  v_today := public.fn_org_today(p_organization_id);
  UPDATE public.approval_run_steps
     SET approver_role = NULL, approver_user_id = p_to_user,
         due_on = public.fn_approval_due_on(p_organization_id, v_today, due_days, due_day_type),
         paused_on = CASE WHEN v_run.status = 'on_hold' OR v_run.awaiting_clarification THEN v_today END
   WHERE run_id = p_run_id AND position = v_run.current_position;
  PERFORM public.fn_cancel_approval_reminders(p_run_id);
  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, notes, actor, assigned_to)
  VALUES (p_organization_id, p_run_id, v_run.current_position, 'reassigned', btrim(p_reason), p_actor, p_to_user);
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_cancel_delegation(p_organization_id UUID, p_delegation_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_row public.approval_delegations;
BEGIN
  SELECT * INTO v_row FROM public.approval_delegations
   WHERE id = p_delegation_id AND organization_id = p_organization_id AND cancelled_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL OR v_row.user_id IS DISTINCT FROM p_actor THEN
    PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  END IF;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  UPDATE public.approval_delegations SET cancelled_at = NOW() WHERE id = p_delegation_id;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

COMMIT;
