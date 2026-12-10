-- Milestone sign-off (System Flow steps 19-22, the simple way): on their contract link the vendor adds photos
-- and a note to a milestone and asks for sign-off. The team approves it (it becomes done, so billable) or
-- rejects it with a reason, and the vendor can send it again.
BEGIN;

ALTER TABLE public.contract_milestones
  ADD COLUMN requested_at            TIMESTAMPTZ,
  ADD COLUMN requested_by_contact_id UUID REFERENCES public.vendor_contacts(id) ON DELETE RESTRICT,
  ADD COLUMN request_note            TEXT CHECK (length(request_note) <= 2000),
  ADD COLUMN rejected_at             TIMESTAMPTZ,
  ADD COLUMN rejection_reason        TEXT,
  ADD CONSTRAINT chk_contract_milestones_request CHECK (requested_at IS NULL OR (done_at IS NULL AND rejected_at IS NULL)),
  ADD CONSTRAINT chk_contract_milestones_rejected CHECK ((rejected_at IS NULL) = (rejection_reason IS NULL));
COMMENT ON COLUMN public.contract_milestones.requested_at IS 'Set while the vendor waits for sign-off; cleared when it is decided.';

CREATE TABLE public.contract_milestone_photos (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id)       ON DELETE RESTRICT,
  milestone_id    UUID         NOT NULL REFERENCES public.contract_milestones(id) ON DELETE CASCADE,
  file_name       VARCHAR(255) NOT NULL,
  file_path       TEXT         NOT NULL,
  mime_type       TEXT         NOT NULL,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE public.contract_milestone_photos IS 'Photos and PDFs a vendor sent with a sign-off request.';
CREATE INDEX idx_contract_milestone_photos ON public.contract_milestone_photos (milestone_id, created_at);
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.contract_milestone_photos
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
ALTER TABLE public.contract_milestone_photos ENABLE ROW LEVEL SECURITY;  -- read through the API
REVOKE ALL ON public.contract_milestone_photos FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.contract_milestone_photos TO service_role;

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('milestone-photos', 'milestone-photos', FALSE, 26214400)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.fn_contract_milestones(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', m.id, 'line_id', m.budget_line_id, 'line_label', public.fn_budget_line_label(m.budget_line_id) ->> 'label',
           'name', m.name, 'due_date', m.due_date, 'amount', m.amount, 'done_at', m.done_at,
           'requested_at', m.requested_at, 'request_note', m.request_note, 'requested_by', vc.full_name,
           'rejected_at', m.rejected_at, 'rejection_reason', m.rejection_reason,
           'photos', (SELECT count(*) FROM public.contract_milestone_photos ph WHERE ph.milestone_id = m.id),
           'done_by', COALESCE(NULLIF(u.full_name, ''), u.email))
           ORDER BY public.fn_budget_line_label(m.budget_line_id) ->> 'label', m.due_date NULLS LAST, m.created_at), '[]'::jsonb)
    FROM public.contract_milestones m LEFT JOIN public.users u ON u.id = m.done_by
    LEFT JOIN public.vendor_contacts vc ON vc.id = m.requested_by_contact_id
   WHERE m.contract_id = p_contract_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;


-- May this link ask for sign-off of this milestone now? Checked before its photos are stored, and again after.
CREATE OR REPLACE FUNCTION public.fn_milestone_for_request(p_token_hash TEXT, p_milestone_id UUID)
RETURNS public.contract_milestones AS $$
DECLARE
  c public.contracts := public.fn_contract_link_contract(p_token_hash);
  m public.contract_milestones;
BEGIN
  IF c.id IS NULL THEN
    RAISE EXCEPTION 'This link is not valid. Use the link in your most recent email.' USING ERRCODE = 'PT404';
  END IF;
  PERFORM 1 FROM public.contracts WHERE id = c.id AND status = 'executed' FOR UPDATE;  -- as the team's side locks
  IF NOT FOUND THEN
    RAISE EXCEPTION 'This contract is closed' USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF m.done_at IS NOT NULL THEN
    RAISE EXCEPTION 'This milestone is already signed off' USING ERRCODE = 'PT409';
  END IF;
  IF m.requested_at IS NOT NULL THEN
    RAISE EXCEPTION 'This milestone is already waiting for sign-off' USING ERRCODE = 'PT409';
  END IF;
  RETURN m;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_files: [{name, path, mime}], 1 to 10.
CREATE OR REPLACE FUNCTION public.fn_request_milestone_sign_off(
  p_token_hash TEXT, p_milestone_id UUID, p_note TEXT, p_files JSONB)
RETURNS VOID AS $$
DECLARE
  m public.contract_milestones := public.fn_milestone_for_request(p_token_hash, p_milestone_id);
BEGIN
  IF jsonb_array_length(COALESCE(p_files, '[]'::jsonb)) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'Add 1 to 10 photos' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.contract_milestone_photos (organization_id, milestone_id, file_name, file_path, mime_type)
  SELECT m.organization_id, m.id, left(f ->> 'name', 255), f ->> 'path', f ->> 'mime' FROM jsonb_array_elements(p_files) f;
  UPDATE public.contract_milestones
     SET requested_at = NOW(), request_note = NULLIF(btrim(COALESCE(p_note, '')), ''), rejected_at = NULL, rejection_reason = NULL,
         requested_by_contact_id = (SELECT vendor_contact_id FROM public.contract_links WHERE token_hash = p_token_hash)
   WHERE id = m.id;
  INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
  VALUES (m.organization_id, 'contract.milestone_requested', 'contract', m.contract_id,
          jsonb_build_object('milestone_id', m.id, 'name', m.name, 'amount', m.amount, 'photos', jsonb_array_length(p_files)));

  -- Tell whoever made the contract; if they have left, an owner or admin.
  PERFORM public.fn_queue_email(c.organization_id, u.email, 'user', 'general', 'milestone_requested',
            jsonb_build_object('organization_name', o.name, 'project_name', p.name, 'vendor_name', v.company_name,
                               'contract_number', c.contract_number, 'milestone', m.name, 'amount', m.amount,
                               'currency', c.currency, 'note', NULLIF(btrim(COALESCE(p_note, '')), '')),
            'contracts', c.id)
     FROM public.contracts c, public.users u, public.organizations o, public.projects p, public.vendors v
    WHERE c.id = m.contract_id AND o.id = c.organization_id AND p.id = c.project_id AND v.id = c.vendor_id
      AND u.id = (SELECT x.user_id FROM public.memberships x WHERE x.organization_id = c.organization_id AND x.is_active
                   ORDER BY (x.user_id = c.created_by) DESC, (x.role IN ('owner', 'admin')) DESC, x.created_at LIMIT 1);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Email whoever asked, else the contact on the contract's live link.
CREATE OR REPLACE FUNCTION public.fn_tell_vendor_milestone(p_milestone_id UUID, p_outcome TEXT, p_reason TEXT)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_queue_email(c.organization_id, vc.email, 'vendor_contact', 'general', 'milestone_decided',
            jsonb_build_object('organization_name', o.name, 'contact_name', vc.full_name, 'project_name', p.name,
                               'contract_number', c.contract_number, 'milestone', m.name, 'outcome', p_outcome,
                               'reason', p_reason, 'amount', m.amount, 'currency', c.currency),
            'contracts', c.id)
     FROM public.contract_milestones m
     JOIN public.contracts c ON c.id = m.contract_id
     JOIN public.organizations o ON o.id = c.organization_id
     JOIN public.projects p ON p.id = c.project_id
     JOIN public.vendor_contacts vc ON vc.id = COALESCE(m.requested_by_contact_id,
            (SELECT l.vendor_contact_id FROM public.contract_links l WHERE l.contract_id = c.id AND l.revoked_at IS NULL LIMIT 1))
    WHERE m.id = p_milestone_id AND vc.email IS NOT NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_reject_contract_milestone(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_reason TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c        public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m        public.contract_milestones;
  v_reason TEXT := btrim(COALESCE(p_reason, ''));
BEGIN
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF m.requested_at IS NULL THEN
    RAISE EXCEPTION 'This milestone is not waiting for sign-off' USING ERRCODE = 'PT409';
  END IF;
  IF v_reason = '' THEN
    RAISE EXCEPTION 'Say what needs fixing' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.contract_milestones SET requested_at = NULL, rejected_at = NOW(), rejection_reason = v_reason WHERE id = m.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.milestone_rejected', 'contract', c.id,
          jsonb_build_object('milestone_id', m.id, 'name', m.name, 'reason', v_reason));
  PERFORM public.fn_tell_vendor_milestone(m.id, 'rejected', v_reason);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A milestone's photos, newest first, for those who see the contract.
CREATE OR REPLACE FUNCTION public.fn_contract_milestone_photos(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_contract(p_organization_id, p_project_id, p_contract_id, p_actor);  -- may they see it
  RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', ph.id, 'file_name', ph.file_name, 'file_path', ph.file_path,
                                                       'mime_type', ph.mime_type, 'created_at', ph.created_at)
                                    ORDER BY ph.created_at DESC, ph.id), '[]'::jsonb)
            FROM public.contract_milestone_photos ph JOIN public.contract_milestones m ON m.id = ph.milestone_id
           WHERE m.id = p_milestone_id AND m.contract_id = p_contract_id);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261165's function: deciding also clears the request, and tells a vendor who asked.
CREATE OR REPLACE FUNCTION public.fn_set_contract_milestone_done(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_done BOOLEAN, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m public.contract_milestones;
BEGIN
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_done = (m.done_at IS NOT NULL) THEN
    RETURN;
  END IF;
  UPDATE public.contract_milestones
     SET done_at = CASE WHEN p_done THEN NOW() END, done_by = CASE WHEN p_done THEN p_actor END,
         requested_at = NULL, rejected_at = NULL, rejection_reason = NULL
   WHERE id = m.id;
  -- Undoing must not leave the line billed past its done milestones.
  IF NOT p_done AND EXISTS (SELECT 1 FROM public.fn_contract_line_billable(c.id) b
                              JOIN public.fn_contract_line_billed(c.id) d ON d.budget_line_id = b.budget_line_id
                             WHERE b.budget_line_id = m.budget_line_id AND d.billed > b.billable) THEN
    RAISE EXCEPTION 'This milestone has been invoiced, so it stays done' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, CASE WHEN p_done THEN 'contract.milestone_done' ELSE 'contract.milestone_undone' END,
          'contract', c.id, jsonb_build_object('milestone_id', m.id, 'name', m.name, 'amount', m.amount, 'signed_off', m.requested_at IS NOT NULL));
  IF p_done AND m.requested_at IS NOT NULL THEN
    PERFORM public.fn_tell_vendor_milestone(m.id, 'approved', NULL);
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261164's functions, plus: not while the vendor waits for an answer.
CREATE OR REPLACE FUNCTION public.fn_save_contract_milestone(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c       public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m       public.contract_milestones;
  v_line  UUID := (p_data ->> 'line_id')::uuid;
  v_name  TEXT := btrim(COALESCE(p_data ->> 'name', ''));
  v_amt   NUMERIC := (p_data ->> 'amount')::numeric;
  v_limit NUMERIC;
  v_id    UUID := p_milestone_id;
BEGIN
  IF v_id IS NOT NULL THEN
    SELECT * INTO m FROM public.contract_milestones WHERE id = v_id AND contract_id = c.id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
    END IF;
    IF m.requested_at IS NOT NULL THEN
      RAISE EXCEPTION 'The vendor asked for sign-off. Approve or reject it first.' USING ERRCODE = 'PT409';
    END IF;
    IF m.done_at IS NOT NULL THEN
      RAISE EXCEPTION 'A done milestone cannot change. Mark it not done first.' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  IF v_name = '' OR length(v_name) > 200 OR v_name ~ '[\r\n]' THEN
    RAISE EXCEPTION 'Give the milestone a one-line name' USING ERRCODE = 'PT422';
  END IF;
  IF v_amt IS NULL OR v_amt <= 0 THEN
    RAISE EXCEPTION 'The amount must be more than zero' USING ERRCODE = 'PT422';
  END IF;
  SELECT amount INTO v_limit FROM public.contract_budget_allocations WHERE contract_id = c.id AND budget_line_id = v_line;
  IF v_limit IS NULL OR v_limit <= 0 THEN
    RAISE EXCEPTION 'Choose a line of this contract' USING ERRCODE = 'PT422';
  END IF;
  IF v_amt + COALESCE((SELECT sum(amount) FROM public.contract_milestones
                        WHERE contract_id = c.id AND budget_line_id = v_line AND id IS DISTINCT FROM v_id), 0) > v_limit THEN
    RAISE EXCEPTION 'The line''s milestones would add up to more than the line (%)', to_char(v_limit, 'FM999,999,999,990.00')
      USING ERRCODE = 'PT422';
  END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.contract_milestones (organization_id, contract_id, budget_line_id, name, due_date, amount, created_by)
    VALUES (p_organization_id, c.id, v_line, v_name, (p_data ->> 'due_date')::date, v_amt, p_actor) RETURNING id INTO v_id;
  ELSE
    UPDATE public.contract_milestones SET budget_line_id = v_line, name = v_name, due_date = (p_data ->> 'due_date')::date,
                                          amount = v_amt WHERE id = v_id;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_contract_milestone(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m public.contract_milestones;
BEGIN
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF m.requested_at IS NOT NULL THEN
    RAISE EXCEPTION 'The vendor asked for sign-off. Approve or reject it first.' USING ERRCODE = 'PT409';
  END IF;
  IF m.done_at IS NOT NULL THEN
    RAISE EXCEPTION 'A done milestone cannot be removed. Mark it not done first.' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.contract_milestones WHERE id = m.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261179's function plus milestones waiting for sign-off.
CREATE OR REPLACE FUNCTION public.fn_my_open_items(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_today DATE := public.fn_org_today(p_organization_id);
  v_perms TEXT[];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.memberships WHERE organization_id = p_organization_id AND user_id = p_actor AND is_active) THEN
    RAISE EXCEPTION 'Not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  v_perms := public.fn_member_permissions(p_organization_id, p_actor);

  RETURN jsonb_build_object(
    'projects', (SELECT COALESCE(jsonb_object_agg(p.id, p.name), '{}'::jsonb) FROM public.projects p
                  WHERE p.organization_id = p_organization_id AND p.deleted_at IS NULL
                    AND public.fn_user_can_see_project(p_organization_id, p.id, p_actor)),
    'items', (SELECT COALESCE(jsonb_agg(r ORDER BY r ->> 'due'), '[]'::jsonb) FROM (
      -- Bids closing: open packages on projects this person is on, deadline within 7 days or passed.
      SELECT jsonb_build_object('kind', 'bid', 'id', b.id, 'title', b.name, 'project_id', p.id, 'project_name', p.name,
               'due', b.deadline::date,
               'sub', (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = b.id AND i.status = 'submitted')
                      || ' of ' || (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = b.id)
                      || ' bids in') AS r
        FROM public.bid_packages b JOIN public.projects p ON p.id = b.project_id
       WHERE b.organization_id = p_organization_id AND b.status = 'open' AND p.deleted_at IS NULL
         AND b.deadline::date <= v_today + 7
         AND (b.created_by = p_actor OR EXISTS (SELECT 1 FROM public.project_members m WHERE m.project_id = p.id AND m.user_id = p_actor))
      UNION ALL
      -- Vendor documents expired or expiring within 30 days, for those who manage vendors.
      SELECT jsonb_build_object('kind', 'document', 'id', d.id, 'title', v.company_name, 'vendor_id', v.id,
               'project_id', NULL, 'project_name', NULL, 'due', d.expiration_date,
               'sub', initcap(replace(d.document_type, '_', ' ')) || ' · ' || d.file_name)
        FROM public.vendor_documents d JOIN public.vendors v ON v.id = d.vendor_id
       WHERE d.organization_id = p_organization_id AND 'vendors.manage' = ANY (v_perms)
         AND d.expiration_date IS NOT NULL AND d.expiration_date <= v_today + 30
         AND v.deleted_at IS NULL
         -- Only the newest document of each type: a renewed one replaces the old.
         AND NOT EXISTS (SELECT 1 FROM public.vendor_documents n WHERE n.vendor_id = d.vendor_id
                           AND n.document_type = d.document_type AND n.uploaded_at > d.uploaded_at)
      UNION ALL
      -- This person's own tasks past their end date.
      SELECT jsonb_build_object('kind', 'task', 'id', t.id, 'title', t.name, 'project_id', p.id, 'project_name', p.name,
               'due', t.end_date, 'sub', 'Task past its end date') AS r
        FROM public.tasks t JOIN public.projects p ON p.id = t.project_id
       WHERE t.organization_id = p_organization_id AND t.responsible_user_id = p_actor AND t.deleted_at IS NULL
         AND p.deleted_at IS NULL AND t.end_date < v_today AND t.status NOT IN ('completed', 'cancelled')
      UNION ALL
      -- Milestones a vendor has asked to be signed off, for the project team who may.
      SELECT jsonb_build_object('kind', 'milestone', 'id', ms.id, 'contract_id', c.id, 'title', ms.name,
               'project_id', p.id, 'project_name', p.name,
               'due', (ms.requested_at AT TIME ZONE o.timezone)::date, 'amount', ms.amount, 'currency', c.currency,
               'sub', v.company_name || ' · ' || c.contract_number) AS r
        FROM public.contract_milestones ms JOIN public.contracts c ON c.id = ms.contract_id
        JOIN public.projects p ON p.id = c.project_id JOIN public.vendors v ON v.id = c.vendor_id
        JOIN public.organizations o ON o.id = c.organization_id
       WHERE ms.organization_id = p_organization_id AND ms.requested_at IS NOT NULL
         AND c.status = 'executed' AND p.deleted_at IS NULL
         AND (c.created_by = p_actor OR EXISTS (SELECT 1 FROM public.project_members m WHERE m.project_id = p.id AND m.user_id = p_actor))
         AND public.fn_user_can_bid(p_organization_id, p.id, p_actor)) q),
    'today', v_today);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_milestone_for_request(TEXT, UUID),
  public.fn_request_milestone_sign_off(TEXT, UUID, TEXT, JSONB),
  public.fn_tell_vendor_milestone(UUID, TEXT, TEXT),
  public.fn_reject_contract_milestone(UUID, UUID, UUID, UUID, TEXT, UUID),
  public.fn_contract_milestone_photos(UUID, UUID, UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_milestone_for_request(TEXT, UUID),
  public.fn_request_milestone_sign_off(TEXT, UUID, TEXT, JSONB),
  public.fn_reject_contract_milestone(UUID, UUID, UUID, UUID, TEXT, UUID),
  public.fn_contract_milestone_photos(UUID, UUID, UUID, UUID, UUID)
  TO service_role;

COMMIT;
