-- Bidding improvements (agreed 2026-12-03, after comparing Procore, Autodesk, Buildertrend
-- and JobTread):
--   * Questions: an invited vendor asks through their link while bidding is open; the
--     package's creator is emailed. An answer goes to every invited vendor, without the
--     asker's name, and shows on every vendor's link.
--   * Addenda: while bidding is open, the team issues a numbered addendum (a title, details
--     and up to 5 files); every invited vendor is emailed. The unused addenda table from
--     the original schema is reused.
--   * Reminders: one email to each invited vendor that has not bid, once the deadline is
--     within 48 hours and their last email is a day old. A later deadline allows another.
-- Emails to vendors carry a fresh link each; the API makes the links (as for a new deadline).
BEGIN;

ALTER TABLE public.email_log DROP CONSTRAINT chk_email_log_type;
ALTER TABLE public.email_log ADD CONSTRAINT chk_email_log_type
  CHECK (email_type IN ('bid_invitation', 'bid_deadline_changed', 'bid_cancelled', 'bid_received', 'bid_reminder',
                        'bid_question', 'bid_answer', 'bid_addendum',
                        'award_notification', 'decline_notification', 'milestone_alert', 'general', 'invitation',
                        'approval_waiting', 'approval_finished', 'approval_clarification', 'vendor_compliance'));

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------
CREATE TABLE public.bid_questions (
  id                UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID        NOT NULL REFERENCES public.organizations(id)   ON DELETE RESTRICT,
  bid_package_id    UUID        NOT NULL REFERENCES public.bid_packages(id)    ON DELETE CASCADE,
  bid_invitation_id UUID        NOT NULL REFERENCES public.bid_invitations(id) ON DELETE RESTRICT,
  question          TEXT        NOT NULL CHECK (btrim(question) <> '' AND length(question) <= 5000),
  asked_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  answer            TEXT        CHECK (answer IS NULL OR (btrim(answer) <> '' AND length(answer) <= 10000)),
  answered_by       UUID        REFERENCES public.users(id) ON DELETE RESTRICT,
  answered_at       TIMESTAMPTZ,
  CONSTRAINT chk_bid_questions_answered CHECK ((answer IS NULL) = (answered_at IS NULL))
);
COMMENT ON TABLE public.bid_questions IS 'Questions invited vendors ask about a package; answers go to every invited vendor.';
CREATE INDEX idx_bid_questions_package ON public.bid_questions (bid_package_id, asked_at);
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.bid_questions
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
ALTER TABLE public.bid_questions ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_read ON public.bid_questions FOR SELECT TO authenticated
  USING (bid_package_id IN (SELECT id FROM public.bid_packages));
REVOKE ALL ON public.bid_questions FROM anon, authenticated;
GRANT SELECT ON public.bid_questions TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.bid_questions TO service_role;

-- Addenda: the team reads them like the rest of the package.
DROP POLICY IF EXISTS org_read ON public.bid_package_addenda;
CREATE POLICY team_read ON public.bid_package_addenda FOR SELECT TO authenticated
  USING (bid_package_id IN (SELECT id FROM public.bid_packages));
ALTER TABLE public.bid_package_files
  ADD COLUMN addendum_id UUID REFERENCES public.bid_package_addenda(id) ON DELETE RESTRICT;
CREATE INDEX idx_bid_package_files_addendum ON public.bid_package_files (addendum_id) WHERE addendum_id IS NOT NULL;

ALTER TABLE public.bid_invitations ADD COLUMN reminder_sent_at TIMESTAMPTZ;

-- A later deadline allows another reminder.
CREATE OR REPLACE FUNCTION public.fn_bid_deadline_reset_reminders()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.deadline > OLD.deadline THEN
    UPDATE public.bid_invitations SET reminder_sent_at = NULL WHERE bid_package_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_bid_packages_deadline_reminders AFTER UPDATE OF deadline ON public.bid_packages
  FOR EACH ROW EXECUTE FUNCTION public.fn_bid_deadline_reset_reminders();

-- ---------------------------------------------------------------------------
-- An email to an invited vendor with a fresh link and extra values for the template.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_send_bid_notice(
  p_package public.bid_packages, p_invitation_id UUID, p_token_hash TEXT, p_link TEXT, p_template TEXT, p_extra JSONB)
RETURNS VOID AS $$
DECLARE
  i public.bid_invitations;
BEGIN
  SELECT * INTO i FROM public.bid_invitations WHERE id = p_invitation_id AND bid_package_id = p_package.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'PT404';
  END IF;
  INSERT INTO public.magic_link_tokens (organization_id, bid_invitation_id, vendor_id, token_hash, expires_at)
  VALUES (i.organization_id, i.id, i.vendor_id, p_token_hash, p_package.deadline);
  PERFORM public.fn_queue_email(i.organization_id, c.email, 'vendor_contact', p_template, p_template,
            jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', p_package.name,
              'project_name', p.name, 'accept_url', p_link,
              'deadline', to_char(p_package.deadline AT TIME ZONE o.timezone, 'FMDD Mon YYYY, HH24:MI') || ' (' || o.timezone || ')')
            || COALESCE(p_extra, '{}'::jsonb),
            'bid_invitations', i.id)
     FROM public.vendor_contacts c, public.organizations o, public.projects p
    WHERE c.id = i.vendor_contact_id AND o.id = i.organization_id AND p.id = p_package.project_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_links must hold one link per invitation of the package.
CREATE OR REPLACE FUNCTION public.fn_send_bid_notices(p_package public.bid_packages, p_links JSONB, p_template TEXT, p_extra JSONB)
RETURNS VOID AS $$
DECLARE
  e JSONB;
BEGIN
  IF (SELECT count(*) FROM public.bid_invitations WHERE bid_package_id = p_package.id)
     <> (SELECT count(DISTINCT i.id) FROM public.bid_invitations i WHERE i.bid_package_id = p_package.id
            AND i.id IN (SELECT (x ->> 'invitation_id')::uuid FROM jsonb_array_elements(p_links) x)) THEN
    RAISE EXCEPTION 'Another vendor was just invited. Try again.' USING ERRCODE = 'PT409';
  END IF;
  FOR e IN SELECT value FROM jsonb_array_elements(p_links) LOOP
    PERFORM public.fn_send_bid_notice(p_package, (e ->> 'invitation_id')::uuid, e ->> 'token_hash', e ->> 'link', p_template, p_extra);
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Questions
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_ask_bid_question(p_token_hash TEXT, p_question TEXT)
RETURNS VOID AS $$
DECLARE
  i  public.bid_invitations := public.fn_bid_link_invitation(p_token_hash);
  p  public.bid_packages;
  v_q TEXT := btrim(COALESCE(p_question, ''));
BEGIN
  IF i.id IS NULL THEN
    RAISE EXCEPTION 'This link is not valid. Use the link in your most recent email.' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO p FROM public.bid_packages WHERE id = i.bid_package_id FOR UPDATE;
  IF p.status <> 'open' OR p.deadline <= NOW() THEN
    RAISE EXCEPTION 'This bid is closed' USING ERRCODE = 'PT409';
  END IF;
  IF v_q = '' OR length(v_q) > 5000 THEN
    RAISE EXCEPTION 'Write a question of up to 5,000 characters' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(*) FROM public.bid_questions WHERE bid_invitation_id = i.id AND answer IS NULL) >= 10 THEN
    RAISE EXCEPTION 'You have 10 questions waiting for an answer' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.bid_questions (organization_id, bid_package_id, bid_invitation_id, question)
  VALUES (i.organization_id, p.id, i.id, v_q);
  PERFORM public.fn_queue_email(p.organization_id, u.email, 'user', 'bid_question', 'bid_question',
            jsonb_build_object('organization_name', o.name, 'package_name', p.name, 'project_name', pr.name,
                               'vendor_name', v.company_name, 'question', v_q),
            'bid_packages', p.id)
     FROM public.users u, public.organizations o, public.projects pr, public.vendors v
    WHERE u.id = p.created_by AND o.id = p.organization_id AND pr.id = p.project_id AND v.id = i.vendor_id
      AND EXISTS (SELECT 1 FROM public.memberships m WHERE m.organization_id = p.organization_id AND m.user_id = u.id AND m.is_active);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_links: [{invitation_id, token_hash, link}], one per invitation.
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
  INSERT INTO public.audit_log (organization_id, user_id, action, entity_type, entity_id, new_values)
  VALUES (p_organization_id, p_actor, 'bid.question_answered', 'bid_packages', v.id, jsonb_build_object('question_id', q.id));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Addenda. p_files: [{name, path, size}], already stored. Returns the addendum's id.
-- ---------------------------------------------------------------------------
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
  INSERT INTO public.audit_log (organization_id, user_id, action, entity_type, entity_id, new_values)
  VALUES (p_organization_id, p_actor, 'bid.addendum_issued', 'bid_packages', v.id,
          jsonb_build_object('addendum_id', a.id, 'number', a.addendum_number));
  RETURN a.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Reminders. The worker asks which invitations are due, makes a link for each and sends it.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_bid_reminders_due(p_organization_id UUID DEFAULT NULL)
RETURNS TABLE (invitation_id UUID) AS $$
  SELECT i.id
    FROM public.bid_invitations i
    JOIN public.bid_packages p ON p.id = i.bid_package_id
   WHERE p.status = 'open' AND p.deadline > NOW() AND p.deadline <= NOW() + INTERVAL '48 hours'
     AND (p_organization_id IS NULL OR i.organization_id = p_organization_id)
     AND i.reminder_sent_at IS NULL AND i.status <> 'declined'
     AND COALESCE(i.sent_at, i.created_at) <= NOW() - INTERVAL '24 hours'
     AND NOT EXISTS (SELECT 1 FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id AND NOT s.is_superseded);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Sends one reminder if it is still due; FALSE when it no longer is.
CREATE OR REPLACE FUNCTION public.fn_send_bid_reminder(p_invitation_id UUID, p_token_hash TEXT, p_link TEXT)
RETURNS BOOLEAN AS $$
DECLARE
  p public.bid_packages;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.fn_bid_reminders_due(NULL) d WHERE d.invitation_id = p_invitation_id) THEN
    RETURN FALSE;
  END IF;
  UPDATE public.bid_invitations SET reminder_sent_at = NOW() WHERE id = p_invitation_id AND reminder_sent_at IS NULL;
  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;
  SELECT p2.* INTO p FROM public.bid_packages p2 JOIN public.bid_invitations i ON i.bid_package_id = p2.id WHERE i.id = p_invitation_id;
  PERFORM public.fn_send_bid_notice(p, p_invitation_id, p_token_hash, p_link, 'bid_reminder', '{}'::jsonb);
  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- What the team and the vendor see
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_bid_package_files_json(p_package_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size,
                                               'addendum_number', a.addendum_number)
                            ORDER BY a.addendum_sequence NULLS FIRST, f.created_at), '[]'::jsonb)
    FROM public.bid_package_files f LEFT JOIN public.bid_package_addenda a ON a.id = f.addendum_id
   WHERE f.bid_package_id = p_package_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_bid_addenda_json(p_package_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', a.id, 'number', a.addendum_number, 'title', a.title,
                                               'description', a.description, 'issued_at', a.issued_at)
                            ORDER BY a.addendum_sequence), '[]'::jsonb)
    FROM public.bid_package_addenda a WHERE a.bid_package_id = p_package_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_bid_packages(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'can_edit', public.fn_user_can_bid(p_organization_id, p_project_id, p_actor),
    'packages', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'scope', p.scope, 'trade_id', p.trade_id, 'trade_name', t.name,
        'deadline', p.deadline, 'opened_at', p.opened_at, 'pricing', p.pricing, 'award', public.fn_bid_award(p.id),
        'bids_received', (SELECT count(*) FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                            WHERE i.bid_package_id = p.id AND NOT s.is_superseded), 'created_at', p.created_at,
        'status', CASE WHEN p.status = 'open' AND p.deadline <= NOW() THEN 'closed' ELSE p.status END,
        'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id)
                                            || jsonb_build_object('budget', s.revised_amount) ORDER BY s.cost_code), '[]'::jsonb)
                    FROM public.bid_package_lines l JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id
                   WHERE l.bid_package_id = p.id),
        'budget', (SELECT COALESCE(sum(s.revised_amount), 0) FROM public.bid_package_lines l
                     JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id WHERE l.bid_package_id = p.id),
        'files', public.fn_bid_package_files_json(p.id),
        'addenda', public.fn_bid_addenda_json(p.id),
        'questions', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                          'id', q.id, 'vendor_name', v.company_name, 'question', q.question, 'asked_at', q.asked_at,
                          'answer', q.answer, 'answered_at', q.answered_at, 'answered_by', u.full_name)
                          ORDER BY q.asked_at), '[]'::jsonb)
                        FROM public.bid_questions q JOIN public.bid_invitations i ON i.id = q.bid_invitation_id
                        JOIN public.vendors v ON v.id = i.vendor_id LEFT JOIN public.users u ON u.id = q.answered_by
                       WHERE q.bid_package_id = p.id),
        'invitations', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                            'id', i.id, 'vendor_id', i.vendor_id, 'vendor_name', v.company_name, 'contact_name', c.full_name,
                            'email', c.email, 'status', i.status, 'sent_at', i.sent_at, 'opened_at', i.opened_at,
                            'reminder_sent_at', i.reminder_sent_at,
                            'submitted_at', (SELECT s.submitted_at FROM public.bid_submissions s
                                              WHERE s.bid_invitation_id = i.id AND NOT s.is_superseded),
                            'versions', (SELECT count(*) FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id))
                            ORDER BY lower(v.company_name)), '[]'::jsonb)
                          FROM public.bid_invitations i JOIN public.vendors v ON v.id = i.vendor_id
                          JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id WHERE i.bid_package_id = p.id))
        ORDER BY p.created_at DESC), '[]'::jsonb)
      FROM public.bid_packages p LEFT JOIN public.trades t ON t.id = p.trade_id
     WHERE p.organization_id = p_organization_id AND p.project_id = p_project_id));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_open_bid_link(p_token_hash TEXT)
RETURNS JSONB AS $$
DECLARE
  i      public.bid_invitations := public.fn_bid_link_invitation(p_token_hash);
  p      public.bid_packages;
  v_open BOOLEAN;
BEGIN
  IF i.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO p FROM public.bid_packages WHERE id = i.bid_package_id;
  v_open := p.status = 'open' AND p.deadline > NOW();
  IF v_open AND i.status = 'sent' THEN
    UPDATE public.bid_invitations SET status = 'opened', opened_at = NOW() WHERE id = i.id AND status = 'sent';
  END IF;
  RETURN (SELECT jsonb_build_object(
            'organization_name', o.name, 'project_name', pr.name, 'vendor_name', v.company_name, 'package_name', p.name,
            'deadline', p.deadline, 'timezone', o.timezone, 'pricing', p.pricing,
            'status', CASE WHEN v_open THEN 'open' WHEN p.status = 'cancelled' THEN 'cancelled' ELSE 'closed' END,
            'currency', (SELECT b.currency FROM public.budgets b WHERE b.project_id = p.project_id AND b.status = 'approved'), 'my_bid', public.fn_vendor_bid(i.id))
          || CASE WHEN NOT v_open THEN '{}'::jsonb ELSE jsonb_build_object(
               'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id) ORDER BY k.code), '[]'::jsonb)
                           FROM public.bid_package_lines l JOIN public.budget_lines b ON b.id = l.budget_line_id
                           JOIN public.cost_codes k ON k.id = b.cost_code_id WHERE l.bid_package_id = p.id),
               'scope', p.scope, 'trade_name', t.name,
               'files', public.fn_bid_package_files_json(p.id),
               'addenda', public.fn_bid_addenda_json(p.id),
               -- Answered questions from every vendor, without names, and this vendor's own waiting ones.
               'questions', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                 'id', q.id, 'question', q.question, 'asked_at', q.asked_at, 'answer', q.answer,
                                 'answered_at', q.answered_at, 'mine', q.bid_invitation_id = i.id) ORDER BY q.asked_at), '[]'::jsonb)
                               FROM public.bid_questions q
                              WHERE q.bid_package_id = p.id AND (q.answer IS NOT NULL OR q.bid_invitation_id = i.id))) END
            FROM public.organizations o
            JOIN public.projects pr ON pr.id = p.project_id
            JOIN public.vendors v ON v.id = i.vendor_id
            LEFT JOIN public.trades t ON t.id = p.trade_id
           WHERE o.id = i.organization_id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The Bids page also shows questions waiting for an answer.
CREATE OR REPLACE FUNCTION public.fn_bid_board(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(x.row ORDER BY x.deadline NULLS LAST, x.created_at DESC), '[]'::jsonb)
    FROM (SELECT p.deadline, p.created_at, jsonb_build_object(
                   'id', p.id, 'project_id', p.project_id, 'project_name', pr.name, 'name', p.name, 'trade_name', t.name,
                   'status', CASE WHEN p.status = 'open' AND p.deadline <= NOW() THEN 'closed' ELSE p.status END,
                   'deadline', p.deadline, 'opened_at', p.opened_at, 'pricing', p.pricing,
                   'invited', (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = p.id),
                   'bids_received', (SELECT count(*) FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                                      WHERE i.bid_package_id = p.id AND NOT s.is_superseded AND NOT s.is_draft),
                   'open_questions', (SELECT count(*) FROM public.bid_questions q
                                       WHERE q.bid_package_id = p.id AND q.answer IS NULL AND p.status = 'open' AND p.deadline > NOW()),
                   'budget', (SELECT COALESCE(sum(s.revised_amount), 0) FROM public.bid_package_lines l
                                JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id WHERE l.bid_package_id = p.id),
                   'award', public.fn_bid_award(p.id)) AS row
            FROM public.bid_packages p
            JOIN public.projects pr ON pr.id = p.project_id AND pr.deleted_at IS NULL
            LEFT JOIN public.trades t ON t.id = p.trade_id
           WHERE p.organization_id = p_organization_id
             AND public.fn_user_can_see_project(p_organization_id, p.project_id, p_actor)) x;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_bid_deadline_reset_reminders(),
  public.fn_send_bid_notice(public.bid_packages, UUID, TEXT, TEXT, TEXT, JSONB),
  public.fn_send_bid_notices(public.bid_packages, JSONB, TEXT, JSONB),
  public.fn_ask_bid_question(TEXT, TEXT),
  public.fn_answer_bid_question(UUID, UUID, UUID, UUID, TEXT, JSONB, UUID),
  public.fn_add_bid_addendum(UUID, UUID, UUID, TEXT, TEXT, JSONB, JSONB, UUID),
  public.fn_bid_reminders_due(UUID),
  public.fn_send_bid_reminder(UUID, TEXT, TEXT),
  public.fn_bid_package_files_json(UUID),
  public.fn_bid_addenda_json(UUID),
  public.fn_bid_packages(UUID, UUID, UUID),
  public.fn_open_bid_link(TEXT),
  public.fn_bid_board(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_ask_bid_question(TEXT, TEXT),
  public.fn_answer_bid_question(UUID, UUID, UUID, UUID, TEXT, JSONB, UUID),
  public.fn_add_bid_addendum(UUID, UUID, UUID, TEXT, TEXT, JSONB, JSONB, UUID),
  public.fn_bid_reminders_due(UUID),
  public.fn_send_bid_reminder(UUID, TEXT, TEXT),
  public.fn_bid_packages(UUID, UUID, UUID),
  public.fn_open_bid_link(TEXT),
  public.fn_bid_board(UUID, UUID)
  TO service_role;

COMMIT;
