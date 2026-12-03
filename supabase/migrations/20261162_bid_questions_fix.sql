-- Fixes to 20261161: the audit log's column names, and a draft bid does not stop a reminder.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_answer_bid_question(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_question_id UUID, p_answer TEXT, p_links JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v   public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  q   public.bid_questions;
  v_a TEXT := btrim(COALESCE(p_answer, ''));
BEGIN
  IF v.status <> 'open' OR v.deadline <= NOW() THEN
    RAISE EXCEPTION 'Bidding has closed, so answers can no longer be sent' USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO q FROM public.bid_questions WHERE id = p_question_id AND bid_package_id = v.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Question not found' USING ERRCODE = 'PT404';
  END IF;
  IF q.answer IS NOT NULL THEN
    RAISE EXCEPTION 'This question was already answered' USING ERRCODE = 'PT409';
  END IF;
  IF v_a = '' OR length(v_a) > 10000 THEN
    RAISE EXCEPTION 'Write an answer of up to 10,000 characters' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.bid_questions SET answer = v_a, answered_by = p_actor, answered_at = NOW() WHERE id = q.id;
  PERFORM public.fn_send_bid_notices(v, p_links, 'bid_answer', jsonb_build_object('question', q.question, 'answer', v_a));
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'bid.question_answered', 'bid_packages', v.id, jsonb_build_object('question_id', q.id));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_add_bid_addendum(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_title TEXT, p_description TEXT,
  p_files JSONB, p_links JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v    public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  a    public.bid_package_addenda;
  v_t  TEXT := btrim(COALESCE(p_title, ''));
  v_d  TEXT := NULLIF(btrim(COALESCE(p_description, '')), '');
BEGIN
  IF v.status <> 'open' OR v.deadline <= NOW() THEN
    RAISE EXCEPTION 'Addenda can be issued only while bidding is open' USING ERRCODE = 'PT409';
  END IF;
  IF v_t = '' OR length(v_t) > 200 OR v_t ~ '[\r\n]' THEN
    RAISE EXCEPTION 'Give the addendum a one-line title' USING ERRCODE = 'PT422';
  END IF;
  IF length(COALESCE(v_d, '')) > 10000 THEN
    RAISE EXCEPTION 'The details are too long' USING ERRCODE = 'PT422';
  END IF;
  IF jsonb_array_length(COALESCE(p_files, '[]'::jsonb)) > 5 THEN
    RAISE EXCEPTION 'Add up to 5 files to an addendum' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.bid_package_addenda (organization_id, bid_package_id, title, description, issued_by)
  VALUES (p_organization_id, v.id, v_t, v_d, p_actor) RETURNING * INTO a;
  INSERT INTO public.bid_package_files (organization_id, bid_package_id, file_name, file_path, file_size, uploaded_by, addendum_id)
  SELECT p_organization_id, v.id, f ->> 'name', f ->> 'path', (f ->> 'size')::bigint, p_actor, a.id
    FROM jsonb_array_elements(COALESCE(p_files, '[]'::jsonb)) f;
  PERFORM public.fn_send_bid_notices(v, p_links, 'bid_addendum',
            jsonb_build_object('addendum_number', a.addendum_number, 'title', a.title, 'description', COALESCE(a.description, ''),
                               'files', jsonb_array_length(COALESCE(p_files, '[]'::jsonb))));
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'bid.addendum_issued', 'bid_packages', v.id,
          jsonb_build_object('addendum_id', a.id, 'number', a.addendum_number));
  RETURN a.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_bid_reminders_due(p_organization_id UUID DEFAULT NULL)
RETURNS TABLE (invitation_id UUID) AS $$
  SELECT i.id
    FROM public.bid_invitations i
    JOIN public.bid_packages p ON p.id = i.bid_package_id
   WHERE p.status = 'open' AND p.deadline > NOW() AND p.deadline <= NOW() + INTERVAL '48 hours'
     AND (p_organization_id IS NULL OR i.organization_id = p_organization_id)
     AND i.reminder_sent_at IS NULL AND i.status <> 'declined'
     AND COALESCE(i.sent_at, i.created_at) <= NOW() - INTERVAL '24 hours'
     AND NOT EXISTS (SELECT 1 FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id AND NOT s.is_superseded AND NOT s.is_draft);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;


COMMIT;
