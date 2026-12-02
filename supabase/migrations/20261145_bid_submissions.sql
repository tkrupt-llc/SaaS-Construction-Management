-- Task 8.6, simplified (option B): vendors submit prices through their link and the bids
-- are compared side by side. Prices are per budget line of the package. Bids stay sealed
-- until someone opens them after the deadline; from then the deadline cannot move.
BEGIN;

ALTER TABLE public.bid_packages
  ADD COLUMN opened_at TIMESTAMPTZ,
  ADD COLUMN opened_by UUID REFERENCES public.users(id) ON DELETE RESTRICT;
COMMENT ON COLUMN public.bid_packages.opened_at IS 'When the sealed bids were opened. No price is readable before.';

ALTER TABLE public.bid_submissions
  ADD COLUMN exclusions          TEXT CHECK (length(exclusions) <= 10000),
  ADD COLUMN prices_include_tax  BOOLEAN;
COMMENT ON TABLE public.bid_submissions IS 'A vendor''s bid. Replacing it adds a version and supersedes the last one. Read only through the API, so that prices stay sealed.';
ALTER TABLE public.bid_line_items
  ADD COLUMN budget_line_id UUID REFERENCES public.budget_lines(id) ON DELETE RESTRICT,
  ADD CONSTRAINT uq_bid_line_items_line UNIQUE (bid_submission_id, budget_line_id);
CREATE INDEX idx_bid_line_items_budget_line ON public.bid_line_items (budget_line_id) WHERE budget_line_id IS NOT NULL;
CREATE TRIGGER trg_01_org_same_budget_line_id BEFORE INSERT OR UPDATE OF organization_id, budget_line_id ON public.bid_line_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('budget_lines', 'budget_line_id');

-- Sealed: nothing about a bid is readable except through the functions below.
DROP POLICY org_read ON public.bid_submissions;
DROP POLICY org_read ON public.bid_line_items;
DROP POLICY org_read ON public.bid_attachments;

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('bid-submissions', 'bid-submissions', FALSE, 26214400)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

ALTER TABLE public.email_log DROP CONSTRAINT chk_email_log_type;
ALTER TABLE public.email_log ADD CONSTRAINT chk_email_log_type
  CHECK (email_type IN ('bid_invitation', 'bid_deadline_changed', 'bid_cancelled', 'bid_received', 'bid_reminder',
                        'award_notification', 'decline_notification', 'milestone_alert', 'general', 'invitation',
                        'approval_waiting', 'approval_finished', 'approval_clarification'));

-- ---------------------------------------------------------------------------
-- The vendor's side
-- ---------------------------------------------------------------------------
-- The vendor's own current bid, or NULL.
CREATE OR REPLACE FUNCTION public.fn_vendor_bid(p_invitation_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'version', s.revision_number, 'submitted_at', s.submitted_at, 'total', s.total_amount, 'exclusions', s.exclusions,
           'notes', s.vendor_notes, 'start_date', s.proposed_start_date, 'includes_tax', s.prices_include_tax,
           'prices', (SELECT COALESCE(jsonb_object_agg(x.budget_line_id, x.line_total), '{}'::jsonb)
                        FROM public.bid_line_items x WHERE x.bid_submission_id = s.id),
           'files', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', a.id, 'file_name', a.file_name, 'file_size', a.file_size)
                                               ORDER BY a.uploaded_at, a.file_name), '[]'::jsonb)
                       FROM public.bid_attachments a WHERE a.bid_submission_id = s.id))
    FROM public.bid_submissions s
   WHERE s.bid_invitation_id = p_invitation_id AND NOT s.is_superseded AND NOT s.is_draft;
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
            'deadline', p.deadline, 'timezone', o.timezone,
            'status', CASE WHEN v_open THEN 'open' WHEN p.status = 'cancelled' THEN 'cancelled' ELSE 'closed' END,
            'currency', o.currency, 'my_bid', public.fn_vendor_bid(i.id))
          || CASE WHEN NOT v_open THEN '{}'::jsonb ELSE jsonb_build_object(
               'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id) ORDER BY k.code), '[]'::jsonb)
                           FROM public.bid_package_lines l JOIN public.budget_lines b ON b.id = l.budget_line_id
                           JOIN public.cost_codes k ON k.id = b.cost_code_id WHERE l.bid_package_id = p.id),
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

-- p_bid: {prices: [{line_id, amount}], exclusions, notes, start_date, includes_tax,
--          files: [{name, path, size, type}], keep_file_ids: [..]}. Until the deadline a
-- vendor may submit again; kept files carry over from the version it replaces.
CREATE OR REPLACE FUNCTION public.fn_submit_bid(p_token_hash TEXT, p_bid JSONB)
RETURNS VOID AS $$
DECLARE
  i      public.bid_invitations := public.fn_bid_link_invitation(p_token_hash);
  p      public.bid_packages;
  v_last public.bid_submissions;
  v_id   UUID := gen_random_uuid();
  v_n    INTEGER;
BEGIN
  IF i.id IS NULL THEN
    RAISE EXCEPTION 'This link is not valid. Use the link in your most recent email.' USING ERRCODE = 'PT404';
  END IF;
  -- Opening the bids, cancelling and moving the deadline take the same lock.
  SELECT * INTO p FROM public.bid_packages WHERE id = i.bid_package_id FOR UPDATE;
  IF p.status <> 'open' OR p.deadline <= clock_timestamp() THEN
    RAISE EXCEPTION 'This bid is closed' USING ERRCODE = 'PT409';
  END IF;
  IF (p_bid ->> 'includes_tax') IS NULL THEN
    RAISE EXCEPTION 'Say whether your prices include tax' USING ERRCODE = 'PT422';
  END IF;
  v_n := jsonb_array_length(p_bid -> 'prices');
  IF v_n = 0 THEN
    RAISE EXCEPTION 'Price at least one line' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(DISTINCT l.budget_line_id) FROM jsonb_array_elements(p_bid -> 'prices') x
        JOIN public.bid_package_lines l ON l.bid_package_id = p.id AND l.budget_line_id = (x ->> 'line_id')::uuid) <> v_n THEN
    RAISE EXCEPTION 'Those prices are not for this package' USING ERRCODE = 'PT422';
  END IF;

  SELECT * INTO v_last FROM public.bid_submissions
   WHERE bid_invitation_id = i.id AND NOT is_superseded AND NOT is_draft FOR UPDATE;
  UPDATE public.bid_submissions SET is_superseded = TRUE WHERE id = v_last.id;
  INSERT INTO public.bid_submissions (id, organization_id, bid_invitation_id, vendor_id, total_amount, status, is_draft, submitted_at,
                                      vendor_notes, exclusions, proposed_start_date, prices_include_tax,
                                      supersedes_submission_id, revision_number)
  VALUES (v_id, i.organization_id, i.id, i.vendor_id,
          (SELECT sum((x ->> 'amount')::numeric(15,2)) FROM jsonb_array_elements(p_bid -> 'prices') x),
          'submitted', FALSE, clock_timestamp(), NULLIF(btrim(p_bid ->> 'notes'), ''), NULLIF(btrim(p_bid ->> 'exclusions'), ''),
          (p_bid ->> 'start_date')::date, (p_bid ->> 'includes_tax')::boolean, v_last.id, COALESCE(v_last.revision_number, 0) + 1);
  INSERT INTO public.bid_line_items (organization_id, bid_submission_id, budget_line_id, description, item_type, lump_sum_amount, line_total)
  SELECT i.organization_id, v_id, (x ->> 'line_id')::uuid,
         left(public.fn_budget_line_label((x ->> 'line_id')::uuid) ->> 'label', 255), 'lump_sum',
         (x ->> 'amount')::numeric, (x ->> 'amount')::numeric
    FROM jsonb_array_elements(p_bid -> 'prices') x;
  INSERT INTO public.bid_attachments (organization_id, bid_submission_id, file_name, file_path, file_type, file_size, uploaded_at)
  SELECT i.organization_id, v_id, a.file_name, a.file_path, a.file_type, a.file_size, a.uploaded_at
    FROM public.bid_attachments a
   WHERE a.bid_submission_id = v_last.id
     AND a.id IN (SELECT k::uuid FROM jsonb_array_elements_text(COALESCE(p_bid -> 'keep_file_ids', '[]'::jsonb)) k)
  UNION ALL
  SELECT i.organization_id, v_id, f ->> 'name', f ->> 'path', f ->> 'type', (f ->> 'size')::bigint, clock_timestamp()
    FROM jsonb_array_elements(COALESCE(p_bid -> 'files', '[]'::jsonb)) f;
  IF (SELECT count(*) FROM public.bid_attachments WHERE bid_submission_id = v_id) > 10 THEN
    RAISE EXCEPTION 'A bid can have 10 files' USING ERRCODE = 'PT422';
  END IF;

  -- No prices in the audit log or the email: both are outside the seal.
  INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
  VALUES (i.organization_id, 'bid.submitted', 'bid_package', p.id,
          jsonb_build_object('vendor_id', i.vendor_id, 'version', COALESCE(v_last.revision_number, 0) + 1));
  PERFORM public.fn_queue_email(i.organization_id, c.email, 'vendor_contact', 'bid_received', 'bid_received',
            jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', p.name, 'project_name', pr.name,
              'version', COALESCE(v_last.revision_number, 0) + 1,
              'submitted', to_char(NOW() AT TIME ZONE o.timezone, 'FMDD Mon YYYY, HH24:MI') || ' (' || o.timezone || ')',
              'deadline', to_char(p.deadline AT TIME ZONE o.timezone, 'FMDD Mon YYYY, HH24:MI') || ' (' || o.timezone || ')'),
            'bid_invitations', i.id)
     FROM public.vendor_contacts c, public.organizations o, public.projects pr
    WHERE c.id = i.vendor_contact_id AND o.id = i.organization_id AND pr.id = p.project_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- The team's side
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_bid_packages(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'can_edit', public.fn_user_can_bid(p_organization_id, p_project_id, p_actor),
    'packages', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'scope', p.scope, 'trade_id', p.trade_id, 'trade_name', t.name,
        'deadline', p.deadline, 'opened_at', p.opened_at,
        'bids_received', (SELECT count(*) FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                            WHERE i.bid_package_id = p.id AND NOT s.is_superseded), 'created_at', p.created_at,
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
                            'email', c.email, 'status', i.status, 'sent_at', i.sent_at, 'opened_at', i.opened_at,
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

CREATE OR REPLACE FUNCTION public.fn_cancel_bid_package(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.status NOT IN ('open', 'evaluating') THEN
    RAISE EXCEPTION 'Only a package sent to vendors can be cancelled' USING ERRCODE = 'PT409';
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

CREATE OR REPLACE FUNCTION public.fn_open_bids(p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.status <> 'open' THEN
    RAISE EXCEPTION 'These bids cannot be opened' USING ERRCODE = 'PT409';
  END IF;
  IF v.deadline > clock_timestamp() THEN
    RAISE EXCEPTION 'Bids stay sealed until the deadline' USING ERRCODE = 'PT409';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                  WHERE i.bid_package_id = v.id) THEN
    RAISE EXCEPTION 'No bids were received. Change the deadline or cancel the package.' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.bid_packages SET status = 'evaluating', opened_at = NOW(), opened_by = p_actor WHERE id = v.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id)
  VALUES (p_organization_id, p_actor, 'bid.opened', 'bid_package', v.id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The opened bids with the package's lines and budget. For those who run bidding.
CREATE OR REPLACE FUNCTION public.fn_bid_comparison(p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.opened_at IS NULL THEN
    RAISE EXCEPTION 'These bids are sealed' USING ERRCODE = 'PT409';
  END IF;
  RETURN jsonb_build_object(
    'opened_at', v.opened_at,
    'opened_by', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = v.opened_by),
    'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id)
                                        || jsonb_build_object('budget', s.revised_amount) ORDER BY s.cost_code), '[]'::jsonb)
                FROM public.bid_package_lines l JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id
               WHERE l.bid_package_id = v.id),
    'bids', (SELECT COALESCE(jsonb_agg(public.fn_vendor_bid(i.id)
                                       || jsonb_build_object('id', s.id, 'vendor_id', i.vendor_id, 'vendor_name', d.company_name)
                                       ORDER BY s.total_amount, lower(d.company_name)), '[]'::jsonb)
               FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
               JOIN public.vendors d ON d.id = i.vendor_id
              WHERE i.bid_package_id = v.id AND NOT s.is_superseded AND NOT s.is_draft),
    'no_bid', (SELECT COALESCE(jsonb_agg(d.company_name ORDER BY lower(d.company_name)), '[]'::jsonb)
                 FROM public.bid_invitations i JOIN public.vendors d ON d.id = i.vendor_id
                WHERE i.bid_package_id = v.id AND NOT EXISTS (SELECT 1 FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A file of an opened bid. NULL when there is none.
CREATE OR REPLACE FUNCTION public.fn_bid_submission_file(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_file_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  RETURN (SELECT jsonb_build_object('file_path', a.file_path, 'file_name', a.file_name)
            FROM public.bid_attachments a JOIN public.bid_submissions s ON s.id = a.bid_submission_id
            JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
           WHERE a.id = p_file_id AND i.bid_package_id = v.id AND v.opened_at IS NOT NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_vendor_bid(UUID),
  public.fn_submit_bid(TEXT, JSONB),
  public.fn_open_bids(UUID, UUID, UUID, UUID),
  public.fn_bid_comparison(UUID, UUID, UUID, UUID),
  public.fn_bid_submission_file(UUID, UUID, UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_submit_bid(TEXT, JSONB),
  public.fn_open_bids(UUID, UUID, UUID, UUID),
  public.fn_bid_comparison(UUID, UUID, UUID, UUID),
  public.fn_bid_submission_file(UUID, UUID, UUID, UUID, UUID)
  TO service_role;

COMMIT;
