-- The bell opens an approval request only for reference_type 'approval_run', but the
-- approval emails record 'approval_runs', which 20261133 copied into the bell entry.
-- Bell entries now use the bell's name; existing ones are corrected.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_queue_email(
  p_organization_id UUID, p_recipient_email TEXT, p_recipient_type TEXT, p_email_type TEXT, p_template TEXT,
  p_payload JSONB, p_reference_type TEXT, p_reference_id UUID
) RETURNS UUID AS $$
DECLARE
  v_user  UUID;
  v_title TEXT;
  v_id    UUID;
BEGIN
  IF p_recipient_type = 'user' AND EXISTS (SELECT 1 FROM public.notification_catalog WHERE key = p_template) THEN
    SELECT u.id INTO v_user FROM public.users u
     WHERE lower(u.email) = lower(p_recipient_email)
       AND EXISTS (SELECT 1 FROM public.memberships m
                    WHERE m.organization_id = p_organization_id AND m.user_id = u.id AND m.is_active);
    IF v_user IS NOT NULL THEN
      IF COALESCE(public.fn_notification_enabled(p_organization_id, v_user, p_template, 'in_app'), FALSE) THEN
        v_title := CASE p_template
          WHEN 'approval_waiting' THEN 'Waiting for your approval: '
          WHEN 'approval_finished' THEN initcap(COALESCE(p_payload ->> 'outcome', 'finished')) || ': '
          WHEN 'approval_clarification' THEN 'Clarification requested: '
          ELSE '' END || COALESCE(p_payload ->> 'title', '');
        INSERT INTO public.notifications (organization_id, user_id, title, message, notification_type,
                                          reference_type, reference_id)
        VALUES (p_organization_id, v_user, left(v_title, 255), left(p_payload ->> 'notes', 2000), p_template,
                CASE p_reference_type WHEN 'approval_runs' THEN 'approval_run' ELSE p_reference_type END,
                p_reference_id);
      END IF;
      IF NOT COALESCE(public.fn_notification_enabled(p_organization_id, v_user, p_template, 'email'), TRUE) THEN
        RETURN NULL;
      END IF;
    END IF;
  END IF;
  INSERT INTO public.email_log (organization_id, recipient_email, recipient_type, email_type, template, payload,
                                reference_type, reference_id)
  VALUES (p_organization_id, p_recipient_email, p_recipient_type, p_email_type, p_template,
          COALESCE(p_payload, '{}'::jsonb), p_reference_type, p_reference_id)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

UPDATE public.notifications SET reference_type = 'approval_run' WHERE reference_type = 'approval_runs';

COMMIT;
