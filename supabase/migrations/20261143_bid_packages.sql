-- Task 8.4, simplified: bid packages and invitations. A package belongs to a project and
-- covers lines of its approved budget (several tasks, or none). Vendors are invited by
-- email with a link that needs no login and works until the deadline. The old bid tables
-- were empty and tied to one task; they are reworked here.
BEGIN;

-- ---------------------------------------------------------------------------
-- Secrets: an unsent email's payload holds its link, so users no longer read that
-- column, and nobody but the service reads link tokens.
-- ---------------------------------------------------------------------------
REVOKE SELECT ON public.email_log FROM authenticated;
GRANT SELECT (id, organization_id, recipient_email, recipient_type, email_type, subject, reference_type, reference_id,
              provider_message_id, status, sent_at, opened_at, clicked_at, error_message, retry_count, created_at,
              template, next_attempt_at, locked_at) ON public.email_log TO authenticated;
DROP POLICY org_read ON public.magic_link_tokens;

-- ---------------------------------------------------------------------------
-- Packages
-- ---------------------------------------------------------------------------
DROP FUNCTION public.fn_create_bid_package_with_invitations(
  UUID, UUID, TIMESTAMPTZ, UUID, UUID, TEXT, DATE, UUID, UUID[], JSONB);
DROP FUNCTION public.fn_cancel_bid_package(UUID, UUID, UUID);

DROP TRIGGER trg_00_org_inherit ON public.bid_packages;
DROP TRIGGER trg_bid_packages_round_number ON public.bid_packages;
ALTER TABLE public.bid_packages
  ALTER COLUMN task_id  DROP NOT NULL,
  ALTER COLUMN deadline DROP NOT NULL,
  ADD COLUMN project_id UUID NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  ADD COLUMN name       VARCHAR(200) NOT NULL CHECK (btrim(name) <> '' AND name !~ '[\r\n]'),
  ADD COLUMN scope      TEXT NOT NULL DEFAULT '' CHECK (length(scope) <= 20000),
  ADD COLUMN trade_id   UUID REFERENCES public.trades(id) ON DELETE RESTRICT,
  DROP CONSTRAINT bid_packages_status_check,
  ALTER COLUMN status SET DEFAULT 'draft',
  ADD CONSTRAINT bid_packages_status_check CHECK (status IN ('draft', 'open', 'closed', 'evaluating', 'cancelled')),
  ADD CONSTRAINT chk_bid_packages_deadline CHECK (status = 'draft' OR deadline IS NOT NULL);
COMMENT ON TABLE public.bid_packages IS 'Work sent to vendors to price: a scope, files and lines of the project''s approved budget. Draft until the first vendor is invited.';
CREATE INDEX idx_bid_packages_project ON public.bid_packages (project_id);
CREATE INDEX idx_bid_packages_trade ON public.bid_packages (trade_id) WHERE trade_id IS NOT NULL;
CREATE TRIGGER trg_00_org_inherit BEFORE INSERT OR UPDATE OF organization_id, project_id ON public.bid_packages
  FOR EACH ROW EXECUTE FUNCTION public.fn_inherit_organization('projects', 'project_id');
CREATE TRIGGER trg_02_trade_same_org BEFORE INSERT OR UPDATE OF trade_id, organization_id ON public.bid_packages
  FOR EACH ROW EXECUTE FUNCTION public.fn_trade_same_org();

CREATE TABLE public.bid_package_lines (
  bid_package_id  UUID NOT NULL REFERENCES public.bid_packages(id)  ON DELETE CASCADE,
  budget_line_id  UUID NOT NULL REFERENCES public.budget_lines(id)  ON DELETE RESTRICT,
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  PRIMARY KEY (bid_package_id, budget_line_id)
);
COMMENT ON TABLE public.bid_package_lines IS 'The budget lines a package covers. Never shown to vendors.';
CREATE INDEX idx_bid_package_lines_line ON public.bid_package_lines (budget_line_id);

CREATE TABLE public.bid_package_files (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  bid_package_id  UUID         NOT NULL REFERENCES public.bid_packages(id)  ON DELETE CASCADE,
  file_name       VARCHAR(255) NOT NULL,
  file_path       TEXT         NOT NULL,
  file_size       BIGINT       NOT NULL CHECK (file_size > 0),
  uploaded_by     UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_bid_package_files_package ON public.bid_package_files (bid_package_id);

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.bid_package_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.bid_package_files
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();

-- The project team reads packages and what hangs off them.
DROP POLICY org_read ON public.bid_packages;
DROP POLICY org_read ON public.bid_invitations;
CREATE POLICY team_read ON public.bid_packages FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
CREATE POLICY team_read ON public.bid_invitations FOR SELECT TO authenticated
  USING (bid_package_id IN (SELECT id FROM public.bid_packages));
ALTER TABLE public.bid_package_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bid_package_files ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_read ON public.bid_package_lines FOR SELECT TO authenticated
  USING (bid_package_id IN (SELECT id FROM public.bid_packages));
CREATE POLICY team_read ON public.bid_package_files FOR SELECT TO authenticated
  USING (bid_package_id IN (SELECT id FROM public.bid_packages));
REVOKE ALL ON public.bid_package_lines, public.bid_package_files FROM anon, authenticated;
GRANT SELECT ON public.bid_package_lines, public.bid_package_files TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.bid_package_lines, public.bid_package_files TO service_role;

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('bid-files', 'bid-files', FALSE, 26214400)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

ALTER TABLE public.email_log DROP CONSTRAINT chk_email_log_type;
ALTER TABLE public.email_log ADD CONSTRAINT chk_email_log_type
  CHECK (email_type IN ('bid_invitation', 'bid_deadline_changed', 'bid_cancelled', 'bid_reminder', 'award_notification',
                        'decline_notification', 'milestone_alert', 'general', 'invitation', 'approval_waiting',
                        'approval_finished', 'approval_clarification'));

-- A trade on a package is in use too.
CREATE OR REPLACE FUNCTION public.fn_trade_in_use(p_organization_id UUID, p_trade_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.vendor_trades WHERE organization_id = p_organization_id AND trade_id = p_trade_id)
      OR EXISTS (SELECT 1 FROM public.tasks WHERE organization_id = p_organization_id AND trade_id = p_trade_id)
      OR EXISTS (SELECT 1 FROM public.bid_templates WHERE organization_id = p_organization_id AND trade_id = p_trade_id)
      OR EXISTS (SELECT 1 FROM public.bid_packages WHERE organization_id = p_organization_id AND trade_id = p_trade_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Who may run bidding: project editors, and Manage vendors on projects they see.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_user_can_bid(p_organization_id UUID, p_project_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_user_can_edit_project(p_organization_id, p_project_id, p_user)
      OR (public.fn_user_can_see_project(p_organization_id, p_project_id, p_user)
          AND 'vendors.manage' = ANY (public.fn_member_permissions(p_organization_id, p_user)));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The package, locked, for someone who may change it. p_package_id NULL checks access only.
CREATE OR REPLACE FUNCTION public.fn_bid_package_for_edit(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS public.bid_packages AS $$
DECLARE
  v public.bid_packages;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT public.fn_user_can_bid(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'You cannot run bidding on this project' USING ERRCODE = 'PT403';
  END IF;
  IF p_package_id IS NOT NULL THEN
    SELECT * INTO v FROM public.bid_packages
     WHERE id = p_package_id AND project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Bid package not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
  RETURN v;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_bid_packages(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'can_edit', public.fn_user_can_bid(p_organization_id, p_project_id, p_actor),
    'packages', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'scope', p.scope, 'trade_id', p.trade_id, 'trade_name', t.name,
        'deadline', p.deadline, 'created_at', p.created_at,
        'status', CASE WHEN p.status = 'open' AND p.deadline <= NOW() THEN 'closed' ELSE p.status END,
        'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id)
                                            || jsonb_build_object('budget', s.revised_amount) ORDER BY s.cost_code), '[]'::jsonb)
                    FROM public.bid_package_lines l JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id
                   WHERE l.bid_package_id = p.id),
        'budget', (SELECT COALESCE(sum(s.revised_amount), 0) FROM public.bid_package_lines l
                     JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id WHERE l.bid_package_id = p.id),
        'files', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size)
                                            ORDER BY f.created_at), '[]'::jsonb)
                    FROM public.bid_package_files f WHERE f.bid_package_id = p.id),
        'invitations', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                            'id', i.id, 'vendor_id', i.vendor_id, 'vendor_name', v.company_name, 'contact_name', c.full_name,
                            'email', c.email, 'status', i.status, 'sent_at', i.sent_at, 'opened_at', i.opened_at)
                            ORDER BY lower(v.company_name)), '[]'::jsonb)
                          FROM public.bid_invitations i JOIN public.vendors v ON v.id = i.vendor_id
                          JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id WHERE i.bid_package_id = p.id))
        ORDER BY p.created_at DESC), '[]'::jsonb)
      FROM public.bid_packages p LEFT JOIN public.trades t ON t.id = p.trade_id
     WHERE p.organization_id = p_organization_id AND p.project_id = p_project_id));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- p_package_id NULL adds a draft. p_data holds only the fields being changed; line_ids
-- replaces the list. Once vendors are invited, only the deadline changes (below).
CREATE OR REPLACE FUNCTION public.fn_save_bid_package(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v       public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  v_id    UUID := p_package_id;
  v_lines UUID[];
BEGIN
  IF v_id IS NOT NULL AND v.status <> 'draft' THEN
    RAISE EXCEPTION 'Vendors have been invited, so only the deadline can change' USING ERRCODE = 'PT409';
  END IF;
  IF p_data ? 'name' THEN v.name := btrim(p_data ->> 'name'); END IF;
  IF p_data ? 'scope' THEN v.scope := btrim(COALESCE(p_data ->> 'scope', '')); END IF;
  IF p_data ? 'deadline' THEN v.deadline := (p_data ->> 'deadline')::timestamptz; END IF;
  IF btrim(COALESCE(v.name, '')) = '' THEN
    RAISE EXCEPTION 'Give the package a name' USING ERRCODE = 'PT422';
  END IF;
  IF p_data ? 'trade_id' THEN
    IF (p_data ->> 'trade_id') IS NOT NULL AND v.trade_id IS DISTINCT FROM (p_data ->> 'trade_id')::uuid
       AND NOT EXISTS (SELECT 1 FROM public.fn_trade_rows(p_organization_id) r
                        WHERE r.id = (p_data ->> 'trade_id')::uuid AND r.is_active) THEN
      RAISE EXCEPTION 'Choose a trade that is on your list and active' USING ERRCODE = 'PT422';
    END IF;
    v.trade_id := (p_data ->> 'trade_id')::uuid;
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.bid_packages (organization_id, project_id, name, scope, trade_id, deadline, created_by)
    VALUES (p_organization_id, p_project_id, v.name, COALESCE(v.scope, ''), v.trade_id, v.deadline, p_actor)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.bid_packages SET name = v.name, scope = v.scope, trade_id = v.trade_id, deadline = v.deadline WHERE id = v_id;
  END IF;

  IF p_data ? 'line_ids' THEN
    SELECT COALESCE(array_agg(DISTINCT x::uuid), '{}') INTO v_lines FROM jsonb_array_elements_text(p_data -> 'line_ids') x;
    IF (SELECT count(*) FROM public.budget_lines l JOIN public.budgets b ON b.id = l.budget_id
         WHERE l.id = ANY (v_lines) AND b.project_id = p_project_id AND b.status = 'approved') <> cardinality(v_lines) THEN
      RAISE EXCEPTION 'Choose lines of this project''s approved budget' USING ERRCODE = 'PT422';
    END IF;
    DELETE FROM public.bid_package_lines WHERE bid_package_id = v_id;
    INSERT INTO public.bid_package_lines (bid_package_id, budget_line_id, organization_id)
    SELECT v_id, x, p_organization_id FROM unnest(v_lines) x;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Returns the paths of the files to remove from storage.
CREATE OR REPLACE FUNCTION public.fn_delete_bid_package(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS TEXT[] AS $$
DECLARE
  v       public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  v_paths TEXT[];
BEGIN
  IF v.status <> 'draft' THEN
    RAISE EXCEPTION 'Vendors have been invited; cancel the package instead' USING ERRCODE = 'PT409';
  END IF;
  SELECT COALESCE(array_agg(file_path), '{}') INTO v_paths FROM public.bid_package_files WHERE bid_package_id = v.id;
  DELETE FROM public.bid_packages WHERE id = v.id;
  RETURN v_paths;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_add_bid_file(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_file_name TEXT, p_file_path TEXT, p_file_size BIGINT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v    public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  v_id UUID;
BEGIN
  IF v.status <> 'draft' THEN
    RAISE EXCEPTION 'Vendors have been invited, so its files cannot change' USING ERRCODE = 'PT409';
  END IF;
  IF (SELECT count(*) FROM public.bid_package_files WHERE bid_package_id = v.id) >= 20 THEN
    RAISE EXCEPTION 'A package can have 20 files' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.bid_package_files (organization_id, bid_package_id, file_name, file_path, file_size, uploaded_by)
  VALUES (p_organization_id, v.id, p_file_name, p_file_path, p_file_size, p_actor) RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_bid_file(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_file_id UUID, p_actor UUID)
RETURNS TEXT AS $$
DECLARE
  v      public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  v_path TEXT;
BEGIN
  IF v.status <> 'draft' THEN
    RAISE EXCEPTION 'Vendors have been invited, so its files cannot change' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.bid_package_files WHERE id = p_file_id AND bid_package_id = v.id RETURNING file_path INTO v_path;
  IF v_path IS NULL THEN
    RAISE EXCEPTION 'File not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_path;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Invitations. The API makes each link; only its hash is stored here, and the link
-- itself sits in the email until it is sent.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_send_bid_link(
  p_package public.bid_packages, p_invitation_id UUID, p_token_hash TEXT, p_link TEXT, p_template TEXT)
RETURNS VOID AS $$
DECLARE
  i public.bid_invitations;
BEGIN
  SELECT * INTO i FROM public.bid_invitations WHERE id = p_invitation_id;
  INSERT INTO public.magic_link_tokens (organization_id, bid_invitation_id, vendor_id, token_hash, expires_at)
  VALUES (i.organization_id, i.id, i.vendor_id, p_token_hash, p_package.deadline);
  PERFORM public.fn_queue_email(i.organization_id, c.email, 'vendor_contact', p_template, p_template,
            jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', p_package.name,
              'project_name', p.name, 'accept_url', p_link,
              'deadline', to_char(p_package.deadline AT TIME ZONE o.timezone, 'FMDD Mon YYYY, HH24:MI') || ' (' || o.timezone || ')'),
            'bid_invitations', i.id)
     FROM public.vendor_contacts c, public.organizations o, public.projects p
    WHERE c.id = i.vendor_contact_id AND o.id = i.organization_id AND p.id = p_package.project_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_invites: [{vendor_id, token_hash, link}]. All of them, or none.
CREATE OR REPLACE FUNCTION public.fn_invite_vendors(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_invites JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v         public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  e         JSONB;
  v_vendor  public.vendors;
  v_contact UUID;
  v_id      UUID;
BEGIN
  IF v.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'This package is not open' USING ERRCODE = 'PT409';
  END IF;
  IF v.scope = '' OR NOT EXISTS (SELECT 1 FROM public.bid_package_lines WHERE bid_package_id = v.id) THEN
    RAISE EXCEPTION 'Add a scope and at least one budget line first' USING ERRCODE = 'PT422';
  END IF;
  IF v.deadline IS NULL OR v.deadline <= NOW() THEN
    RAISE EXCEPTION 'Set a deadline in the future first' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.bid_packages SET status = 'open' WHERE id = v.id;
  FOR e IN SELECT value FROM jsonb_array_elements(p_invites) LOOP
    SELECT * INTO v_vendor FROM public.vendors
     WHERE id = (e ->> 'vendor_id')::uuid AND organization_id = p_organization_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Vendor not found' USING ERRCODE = 'PT404';
    END IF;
    IF v_vendor.status <> 'active' THEN
      RAISE EXCEPTION '% is turned off', v_vendor.company_name USING ERRCODE = 'PT422';
    END IF;
    SELECT id INTO v_contact FROM public.vendor_contacts WHERE vendor_id = v_vendor.id AND is_primary LIMIT 1;
    IF v_contact IS NULL THEN
      RAISE EXCEPTION '% has no contact to email', v_vendor.company_name USING ERRCODE = 'PT422';
    END IF;
    IF EXISTS (SELECT 1 FROM public.bid_invitations WHERE bid_package_id = v.id AND vendor_id = v_vendor.id) THEN
      RAISE EXCEPTION '% is already invited', v_vendor.company_name USING ERRCODE = 'PT409';
    END IF;
    INSERT INTO public.bid_invitations (organization_id, bid_package_id, vendor_id, vendor_contact_id, status, sent_at)
    VALUES (p_organization_id, v.id, v_vendor.id, v_contact, 'sent', NOW()) RETURNING id INTO v_id;
    PERFORM public.fn_send_bid_link(v, v_id, e ->> 'token_hash', e ->> 'link', 'bid_invitation');
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A new link to the vendor's current primary contact; the old links stop working.
CREATE OR REPLACE FUNCTION public.fn_resend_bid_invitation(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_invitation_id UUID, p_token_hash TEXT, p_link TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.status <> 'open' OR v.deadline <= NOW() THEN
    RAISE EXCEPTION 'This package is not open' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.bid_invitations i
     SET sent_at = NOW(), vendor_contact_id = COALESCE((SELECT c.id FROM public.vendor_contacts c
                                                         WHERE c.vendor_id = i.vendor_id AND c.is_primary LIMIT 1), i.vendor_contact_id)
   WHERE i.id = p_invitation_id AND i.bid_package_id = v.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'PT404';
  END IF;
  UPDATE public.magic_link_tokens SET revoked_at = NOW(), revoked_by = p_actor
   WHERE bid_invitation_id = p_invitation_id AND revoked_at IS NULL;
  PERFORM public.fn_send_bid_link(v, p_invitation_id, p_token_hash, p_link, 'bid_invitation');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Moves the deadline of an open or closed package and tells every invited vendor.
-- p_links: [{invitation_id, token_hash, link}], one per invitation.
CREATE OR REPLACE FUNCTION public.fn_change_bid_deadline(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_deadline TIMESTAMPTZ, p_links JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  e JSONB;
BEGIN
  IF v.status <> 'open' THEN
    RAISE EXCEPTION 'Only the deadline of an open package can be changed this way' USING ERRCODE = 'PT409';
  END IF;
  IF p_deadline IS NULL OR p_deadline <= NOW() THEN
    RAISE EXCEPTION 'The new deadline must be in the future' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(*) FROM public.bid_invitations WHERE bid_package_id = v.id)
     <> (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = v.id
            AND i.id IN (SELECT (x ->> 'invitation_id')::uuid FROM jsonb_array_elements(p_links) x)) THEN
    RAISE EXCEPTION 'Another vendor was just invited. Try again.' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.bid_packages SET deadline = p_deadline WHERE id = v.id RETURNING * INTO v;
  UPDATE public.magic_link_tokens t SET expires_at = p_deadline
    FROM public.bid_invitations i WHERE i.id = t.bid_invitation_id AND i.bid_package_id = v.id;
  FOR e IN SELECT value FROM jsonb_array_elements(p_links) LOOP
    PERFORM public.fn_send_bid_link(v, (e ->> 'invitation_id')::uuid, e ->> 'token_hash', e ->> 'link', 'bid_deadline_changed');
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_cancel_bid_package(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.status <> 'open' THEN
    RAISE EXCEPTION 'Only an open package can be cancelled' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.bid_packages SET status = 'cancelled', cancelled_by = p_actor, cancelled_at = NOW() WHERE id = v.id;
  PERFORM public.fn_queue_email(i.organization_id, c.email, 'vendor_contact', 'bid_cancelled', 'bid_cancelled',
            jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', v.name, 'project_name', p.name),
            'bid_invitations', i.id)
     FROM public.bid_invitations i
     JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id
     JOIN public.organizations o ON o.id = i.organization_id
     JOIN public.projects p ON p.id = v.project_id
    WHERE i.bid_package_id = v.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- The vendor's side: no login, only the link
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_bid_link_invitation(p_token_hash TEXT)
RETURNS public.bid_invitations AS $$
  SELECT i.* FROM public.magic_link_tokens t JOIN public.bid_invitations i ON i.id = t.bid_invitation_id
   WHERE t.token_hash = p_token_hash AND t.revoked_at IS NULL AND t.bid_revision_request_id IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- What the vendor sees. NULL for an unknown or replaced link. A closed or cancelled
-- package shows its name and state only. Nothing about the budget or other vendors.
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
            'deadline', p.deadline, 'timezone', o.timezone,
            'status', CASE WHEN v_open THEN 'open' WHEN p.status = 'cancelled' THEN 'cancelled' ELSE 'closed' END)
          || CASE WHEN NOT v_open THEN '{}'::jsonb ELSE jsonb_build_object(
               'scope', p.scope, 'trade_name', t.name,
               'files', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size)
                                                   ORDER BY f.created_at), '[]'::jsonb)
                           FROM public.bid_package_files f WHERE f.bid_package_id = p.id)) END
            FROM public.organizations o
            JOIN public.projects pr ON pr.id = p.project_id
            JOIN public.vendors v ON v.id = i.vendor_id
            LEFT JOIN public.trades t ON t.id = p.trade_id
           WHERE o.id = i.organization_id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A file of an open package, for a valid link. NULL otherwise.
CREATE OR REPLACE FUNCTION public.fn_bid_link_file(p_token_hash TEXT, p_file_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('file_path', f.file_path, 'file_name', f.file_name)
    FROM public.fn_bid_link_invitation(p_token_hash) i
    JOIN public.bid_packages p ON p.id = i.bid_package_id AND p.status = 'open' AND p.deadline > NOW()
    JOIN public.bid_package_files f ON f.bid_package_id = p.id AND f.id = p_file_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261109's function without the bid deadline reminders, which carried no link.
CREATE OR REPLACE FUNCTION public.fn_enqueue_reminders()
RETURNS INTEGER AS $$
DECLARE
  v_total INTEGER := 0;
  v_n     INTEGER;
BEGIN


  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT i.organization_id, 'payment_due', 'user', m.user_id, 'invoice', i.id, NOW(),
         'payment_due:' || i.id || ':' || m.user_id,
         jsonb_build_object('invoice_number', i.invoice_number, 'due_date', i.due_date,
                            'amount', i.approved_payable_amount, 'currency', i.currency)
    FROM invoices i
    JOIN organization_settings s ON s.organization_id = i.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = i.organization_id AND m.is_active
                      AND m.role = 'admin'
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL AND i.due_date IS NOT NULL
     AND i.due_date BETWEEN fn_org_today(i.organization_id) AND fn_org_today(i.organization_id) + s.payment_due_warning_days
     AND fn_org_has_feature(i.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT i.organization_id, 'payment_overdue', 'user', m.user_id, 'invoice', i.id, NOW(),
         'payment_overdue:' || i.id || ':' || m.user_id || ':' || to_char(fn_org_today(i.organization_id), 'IYYY-IW'),
         jsonb_build_object('invoice_number', i.invoice_number, 'due_date', i.due_date,
                            'days_overdue', fn_org_today(i.organization_id) - i.due_date,
                            'amount', i.approved_payable_amount, 'currency', i.currency)
    FROM invoices i
    JOIN organization_settings s ON s.organization_id = i.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = i.organization_id AND m.is_active
                      AND m.role = 'admin'
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL AND i.due_date IS NOT NULL
     AND i.due_date < fn_org_today(i.organization_id)
     AND fn_org_has_feature(i.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT k.organization_id, 'defect_liability_ending', 'user', m.user_id, 'contract_closeout', k.id, NOW(),
         'defect_liability_ending:' || k.id || ':' || m.user_id,
         jsonb_build_object('contract_id', k.contract_id, 'ends_on', k.defect_liability_end_date)
    FROM contract_closeout k
    JOIN organization_settings s ON s.organization_id = k.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = k.organization_id AND m.is_active AND m.role = 'admin'
   WHERE k.status = 'open' AND k.defect_liability_end_date IS NOT NULL
     AND k.defect_liability_end_date BETWEEN fn_org_today(k.organization_id)
                                         AND fn_org_today(k.organization_id) + s.defect_liability_warning_days
     AND fn_org_has_feature(k.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, channel, dedupe_key, payload)
  SELECT sub.organization_id, 'trial_ending', 'user', m.user_id, 'subscription', sub.id, NOW(), 'both',
         'trial_ending:' || sub.id || ':' || m.user_id,
         jsonb_build_object('trial_ends_at', sub.trial_ends_at)
    FROM subscriptions sub
    JOIN memberships m ON m.organization_id = sub.organization_id AND m.is_active AND m.role = 'admin'
   WHERE sub.status = 'trialing' AND sub.trial_ends_at > NOW() AND sub.trial_ends_at <= NOW() + INTERVAL '3 days'
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  v_total := v_total + public.fn_enqueue_approval_reminders();

  RETURN v_total;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_user_can_bid(UUID, UUID, UUID),
  public.fn_bid_package_for_edit(UUID, UUID, UUID, UUID),
  public.fn_bid_packages(UUID, UUID, UUID),
  public.fn_save_bid_package(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_bid_package(UUID, UUID, UUID, UUID),
  public.fn_add_bid_file(UUID, UUID, UUID, TEXT, TEXT, BIGINT, UUID),
  public.fn_delete_bid_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_send_bid_link(public.bid_packages, UUID, TEXT, TEXT, TEXT),
  public.fn_invite_vendors(UUID, UUID, UUID, JSONB, UUID),
  public.fn_resend_bid_invitation(UUID, UUID, UUID, UUID, TEXT, TEXT, UUID),
  public.fn_change_bid_deadline(UUID, UUID, UUID, TIMESTAMPTZ, JSONB, UUID),
  public.fn_cancel_bid_package(UUID, UUID, UUID, UUID),
  public.fn_bid_link_invitation(TEXT),
  public.fn_open_bid_link(TEXT),
  public.fn_bid_link_file(TEXT, UUID),
  public.fn_enqueue_reminders()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_bid_packages(UUID, UUID, UUID),
  public.fn_save_bid_package(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_bid_package(UUID, UUID, UUID, UUID),
  public.fn_add_bid_file(UUID, UUID, UUID, TEXT, TEXT, BIGINT, UUID),
  public.fn_delete_bid_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_invite_vendors(UUID, UUID, UUID, JSONB, UUID),
  public.fn_resend_bid_invitation(UUID, UUID, UUID, UUID, TEXT, TEXT, UUID),
  public.fn_change_bid_deadline(UUID, UUID, UUID, TIMESTAMPTZ, JSONB, UUID),
  public.fn_cancel_bid_package(UUID, UUID, UUID, UUID),
  public.fn_open_bid_link(TEXT),
  public.fn_bid_link_file(TEXT, UUID),
  public.fn_enqueue_reminders()
  TO service_role;

COMMIT;
