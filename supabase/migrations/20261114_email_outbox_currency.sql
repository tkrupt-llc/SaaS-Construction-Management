BEGIN;

-- Fix to 20261113: the organization's currency is in organization_settings.

CREATE OR REPLACE FUNCTION public.fn_approval_decision_emails()
RETURNS TRIGGER AS $$
DECLARE
  v_run     public.approval_runs;
  v_step    public.approval_run_steps;
  v_payload JSONB;
  v_to      TEXT;
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = NEW.run_id;
  SELECT jsonb_build_object(
           'organization_name', o.name,
           'currency', (SELECT s.currency FROM public.organization_settings s WHERE s.organization_id = o.id), 'title', v_run.title, 'process_label', p.label,
           'amount', v_run.current_amount, 'run_id', v_run.id,
           'submitter_name', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = v_run.submitted_by))
    INTO v_payload
    FROM public.organizations o, public.approval_processes p
   WHERE o.id = NEW.organization_id AND p.key = v_run.process_key;

  IF NEW.action IN ('submitted', 'approved', 'partial_approved', 'amount_adjusted', 'reassigned')
     AND v_run.status = 'pending' AND v_run.current_position IS NOT NULL THEN
    SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = v_run.id AND position = v_run.current_position;
    IF FOUND THEN
      PERFORM public.fn_queue_email(NEW.organization_id, u.email, 'user', 'approval_waiting', 'approval_waiting',
                                    v_payload || jsonb_build_object('step_name', v_step.name), 'approval_runs', v_run.id)
         FROM public.memberships m JOIN public.users u ON u.id = m.user_id
        WHERE m.organization_id = NEW.organization_id AND m.is_active AND m.user_id <> v_run.submitted_by
          AND public.fn_is_step_approver(NEW.organization_id, v_step.approver_role, v_step.approver_user_id, m.user_id);
    END IF;
  ELSIF NEW.action IN ('approved', 'partial_approved', 'amount_adjusted', 'auto_approved', 'rejected')
        AND v_run.status IN ('approved', 'rejected') THEN
    SELECT email INTO v_to FROM public.users WHERE id = v_run.submitted_by;
    PERFORM public.fn_queue_email(NEW.organization_id, v_to, 'user', 'approval_finished', 'approval_finished',
                                  v_payload || jsonb_build_object('outcome', v_run.status, 'notes', NEW.notes),
                                  'approval_runs', v_run.id);
  ELSIF NEW.action = 'clarification_requested' THEN
    SELECT email INTO v_to FROM public.users WHERE id = v_run.submitted_by;
    PERFORM public.fn_queue_email(NEW.organization_id, v_to, 'user', 'approval_clarification', 'approval_clarification',
                                  v_payload || jsonb_build_object('notes', NEW.notes), 'approval_runs', v_run.id);
  END IF;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
