-- Opportunities as a working CRM: contacts on each deal, a log of calls, meetings and notes (stage changes
-- log themselves), and a next step with a date that shows on its owner's Home.
BEGIN;

ALTER TABLE public.opportunities
  ADD COLUMN next_step    VARCHAR(200) CHECK (btrim(next_step) <> ''),
  ADD COLUMN next_step_on DATE,
  ADD CONSTRAINT chk_opportunities_next_step CHECK ((next_step IS NULL) = (next_step_on IS NULL));

CREATE TABLE public.opportunity_contacts (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  opportunity_id  UUID         NOT NULL REFERENCES public.opportunities(id) ON DELETE RESTRICT,
  name            VARCHAR(200) NOT NULL CHECK (btrim(name) <> ''),
  company         VARCHAR(200),
  role            VARCHAR(100),
  email           VARCHAR(255),
  phone           VARCHAR(50),
  created_by      UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE public.opportunity_contacts IS 'People on a deal: the broker, the landowner, the lender.';
CREATE INDEX idx_opportunity_contacts ON public.opportunity_contacts (opportunity_id);

CREATE TABLE public.opportunity_activities (
  id              UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID        NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  opportunity_id  UUID        NOT NULL REFERENCES public.opportunities(id) ON DELETE RESTRICT,
  kind            VARCHAR(20) NOT NULL CHECK (kind IN ('call', 'meeting', 'email', 'site_visit', 'note', 'next_step', 'stage')),
  body            TEXT        CHECK (length(body) <= 5000),
  from_status     VARCHAR(25),
  to_status       VARCHAR(25),
  happened_on     DATE        NOT NULL,
  created_by      UUID        REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_opportunity_activities CHECK (CASE WHEN kind = 'stage' THEN to_status IS NOT NULL ELSE btrim(COALESCE(body, '')) <> '' END)
);
COMMENT ON TABLE public.opportunity_activities IS 'What happened on a deal. stage: logged when its status changes; next_step: a next step marked done.';
CREATE INDEX idx_opportunity_activities ON public.opportunity_activities (opportunity_id, happened_on DESC);

DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['opportunity_contacts', 'opportunity_activities'] LOOP
    EXECUTE format('CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.%I
                      FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id()', t);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);  -- read through the API
    EXECUTE format('REVOKE ALL ON public.%I FROM anon, authenticated', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO service_role', t);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.fn_log_opportunity_stage()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.opportunity_activities (organization_id, opportunity_id, kind, from_status, to_status, happened_on, created_by)
  VALUES (NEW.organization_id, NEW.id, 'stage', OLD.status, NEW.status, public.fn_org_today(NEW.organization_id),
          NULLIF(current_setting('app.opportunity_actor', true), '')::uuid);
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_90_log_stage AFTER UPDATE OF status ON public.opportunities
  FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.fn_log_opportunity_stage();

-- A deal whose contacts, activity and next step the actor may change. Unlike its numbers, these stay open
-- during the go / no-go decision and after it.
CREATE OR REPLACE FUNCTION public.fn_require_opportunity_crm(p_organization_id UUID, p_opportunity_id UUID, p_actor UUID)
RETURNS public.opportunities AS $$
DECLARE
  o public.opportunities;
BEGIN
  IF p_actor IS NULL OR NOT public.fn_opportunity_can_see(p_organization_id, p_opportunity_id, p_actor) THEN
    RAISE EXCEPTION 'Opportunity not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT public.fn_opportunity_can_edit(p_organization_id, p_opportunity_id, p_actor) THEN
    RAISE EXCEPTION 'Only its owner or someone who manages opportunities can change it' USING ERRCODE = 'PT403';
  END IF;
  SELECT * INTO o FROM public.opportunities WHERE id = p_opportunity_id FOR UPDATE;
  RETURN o;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_contact_id NULL adds one. p_data: {name, company, role, email, phone}.
CREATE OR REPLACE FUNCTION public.fn_save_opportunity_contact(
  p_organization_id UUID, p_opportunity_id UUID, p_contact_id UUID, p_data JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  o public.opportunities := public.fn_require_opportunity_crm(p_organization_id, p_opportunity_id, p_actor);
  d JSONB := (SELECT COALESCE(jsonb_object_agg(key, NULLIF(btrim(value), '')), '{}'::jsonb) FROM jsonb_each_text(p_data));
BEGIN
  IF d ->> 'name' IS NULL THEN
    RAISE EXCEPTION 'A contact needs a name' USING ERRCODE = 'PT422';
  END IF;
  IF p_contact_id IS NULL THEN
    INSERT INTO public.opportunity_contacts (organization_id, opportunity_id, name, company, role, email, phone, created_by)
    VALUES (o.organization_id, o.id, d ->> 'name', d ->> 'company', d ->> 'role', d ->> 'email', d ->> 'phone', p_actor);
  ELSE
    UPDATE public.opportunity_contacts
       SET name = d ->> 'name', company = d ->> 'company', role = d ->> 'role', email = d ->> 'email', phone = d ->> 'phone'
     WHERE id = p_contact_id AND opportunity_id = o.id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Contact not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_opportunity_contact(
  p_organization_id UUID, p_opportunity_id UUID, p_contact_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  o public.opportunities := public.fn_require_opportunity_crm(p_organization_id, p_opportunity_id, p_actor);
BEGIN
  DELETE FROM public.opportunity_contacts WHERE id = p_contact_id AND opportunity_id = o.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contact not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_data: {kind, body, happened_on}.
CREATE OR REPLACE FUNCTION public.fn_log_opportunity_activity(
  p_organization_id UUID, p_opportunity_id UUID, p_data JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  o      public.opportunities := public.fn_require_opportunity_crm(p_organization_id, p_opportunity_id, p_actor);
  v_body TEXT := btrim(COALESCE(p_data ->> 'body', ''));
  v_on   DATE := COALESCE((p_data ->> 'happened_on')::date, public.fn_org_today(p_organization_id));
BEGIN
  IF v_body = '' THEN
    RAISE EXCEPTION 'Say what happened' USING ERRCODE = 'PT422';
  END IF;
  IF v_on > public.fn_org_today(p_organization_id) THEN
    RAISE EXCEPTION 'The date can''t be in the future. Use the next step for what comes next.' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.opportunity_activities (organization_id, opportunity_id, kind, body, happened_on, created_by)
  VALUES (o.organization_id, o.id, p_data ->> 'kind', v_body, v_on, p_actor);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_opportunity_activity(
  p_organization_id UUID, p_opportunity_id UUID, p_activity_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  o public.opportunities := public.fn_require_opportunity_crm(p_organization_id, p_opportunity_id, p_actor);
BEGIN
  DELETE FROM public.opportunity_activities WHERE id = p_activity_id AND opportunity_id = o.id AND kind <> 'stage';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Activity not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Set the next step, or clear it with NULLs. p_done logs the current one as done first.
CREATE OR REPLACE FUNCTION public.fn_set_opportunity_next_step(
  p_organization_id UUID, p_opportunity_id UUID, p_step TEXT, p_on DATE, p_done BOOLEAN, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  o      public.opportunities := public.fn_require_opportunity_crm(p_organization_id, p_opportunity_id, p_actor);
  v_step TEXT := NULLIF(btrim(COALESCE(p_step, '')), '');
BEGIN
  IF (v_step IS NULL) <> (p_on IS NULL) THEN
    RAISE EXCEPTION 'A next step needs a date' USING ERRCODE = 'PT422';
  END IF;
  IF p_done AND o.next_step IS NOT NULL THEN
    INSERT INTO public.opportunity_activities (organization_id, opportunity_id, kind, body, happened_on, created_by)
    VALUES (o.organization_id, o.id, 'next_step', o.next_step, public.fn_org_today(p_organization_id), p_actor);
  END IF;
  UPDATE public.opportunities SET next_step = v_step, next_step_on = p_on WHERE id = o.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261180's functions, plus the next step, contacts and activity, and who changed the stage.
CREATE OR REPLACE FUNCTION public.fn_opportunity_row(o public.opportunities)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'id', o.id, 'name', o.name, 'opportunity_type', o.opportunity_type,
           'type_label', public.fn_opportunity_type_label(o.opportunity_type), 'location', o.location,
           'land_area', o.land_area, 'land_area_unit', o.land_area_unit, 'gross_floor_area_sqft', o.gross_floor_area_sqft,
           'proposed_development_type', o.proposed_development_type, 'estimated_units', o.estimated_units,
           'expected_duration_months', o.expected_duration_months, 'source', o.source,
           'expected_decision_date', o.expected_decision_date, 'owner_id', o.owner_id,
           'owner_name', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = o.owner_id),
           'currency', o.currency, 'status', o.status, 'notes', o.notes, 'next_step', o.next_step, 'next_step_on', o.next_step_on,
           'last_activity_on', (SELECT max(a.happened_on) FROM public.opportunity_activities a WHERE a.opportunity_id = o.id AND a.kind <> 'stage'), 'project_id', o.project_id,
           'project_name', (SELECT p.name FROM public.projects p WHERE p.id = o.project_id),
           'run_id', o.run_id, 'decided_at', o.decided_at,
           'in_review', EXISTS (SELECT 1 FROM public.approval_runs r WHERE r.id = o.run_id AND r.status IN ('pending', 'on_hold')),
           'created_at', o.created_at, 'updated_at', o.updated_at);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_opportunity_detail(p_organization_id UUID, p_opportunity_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  o      public.opportunities;
  v_edit BOOLEAN;
  v_open BOOLEAN;
  v_base UUID;
BEGIN
  IF NOT public.fn_opportunity_can_see(p_organization_id, p_opportunity_id, p_actor) THEN
    RAISE EXCEPTION 'Opportunity not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO o FROM public.opportunities WHERE id = p_opportunity_id;
  v_edit := public.fn_opportunity_can_edit(p_organization_id, p_opportunity_id, p_actor);
  v_open := EXISTS (SELECT 1 FROM public.approval_runs WHERE id = o.run_id AND status IN ('pending', 'on_hold'));
  SELECT id INTO v_base FROM public.feasibility_scenarios WHERE opportunity_id = o.id AND kind = 'base';

  RETURN jsonb_build_object(
    'opportunity', public.fn_opportunity_row(o),
    'contacts', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', k.id, 'name', k.name, 'company', k.company, 'role', k.role,
                                                              'email', k.email, 'phone', k.phone) ORDER BY k.created_at), '[]'::jsonb)
                   FROM public.opportunity_contacts k WHERE k.opportunity_id = o.id),
    'activities', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', a.id, 'kind', a.kind, 'body', a.body, 'happened_on', a.happened_on,
                                     'from_status', a.from_status, 'to_status', a.to_status, 'created_at', a.created_at,
                                     'by', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = a.created_by))
                                     ORDER BY a.happened_on DESC, a.created_at DESC), '[]'::jsonb)
                     FROM public.opportunity_activities a WHERE a.opportunity_id = o.id),
    'scenarios', (SELECT COALESCE(jsonb_agg(
                     (to_jsonb(s) - 'organization_id' - 'opportunity_id' - 'created_by' - 'created_at' - 'updated_at')
                     || jsonb_build_object('metrics', public.fn_opportunity_metrics(s.id))
                     ORDER BY s.kind <> 'base', s.created_at), '[]'::jsonb)
                    FROM public.feasibility_scenarios s WHERE s.opportunity_id = o.id),
    'cash_flow', (SELECT COALESCE(jsonb_agg(jsonb_build_object('month', f.month, 'cost', round(f.cost, 2),
                                                               'revenue', round(f.revenue, 2), 'cumulative', round(f.cumulative, 2))
                                            ORDER BY f.month), '[]'::jsonb)
                    FROM public.fn_feasibility_cash_flow(v_base) f),
    'checks', public.fn_opportunity_checks(p_organization_id, o.id),
    'run', (SELECT jsonb_build_object('id', r.id, 'status', r.status, 'finished_at', r.finished_at)
              FROM public.approval_runs r WHERE r.id = o.run_id),
    'can_edit', v_edit,
    'editable', v_edit AND NOT v_open AND o.status NOT IN ('approved', 'rejected', 'converted'),
    'can_convert', v_edit AND o.status = 'approved'
                   AND 'projects.create' = ANY (public.fn_member_permissions(p_organization_id, p_actor)));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_update_opportunity(
  p_organization_id UUID, p_opportunity_id UUID, p_actor UUID, p_changes JSONB)
RETURNS VOID AS $$
DECLARE
  c JSONB := public.fn_opportunity_fields(p_changes);
  o public.opportunities;
BEGIN
  PERFORM set_config('app.opportunity_actor', p_actor::text, true);
  o := public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  IF (c ? 'name' AND btrim(COALESCE(c ->> 'name', '')) = '')
     OR (c ? 'opportunity_type' AND public.fn_opportunity_type_label(c ->> 'opportunity_type') IS NULL)
     OR (c ? 'status' AND c ->> 'status' IS NULL) THEN
    RAISE EXCEPTION 'An opportunity needs a name, a type and a status' USING ERRCODE = 'PT422';
  END IF;
  IF c ? 'name' THEN
    c := c || jsonb_build_object('name', btrim(c ->> 'name'));
  END IF;
  o := jsonb_populate_record(o, c);
  UPDATE public.opportunities SET
    name = o.name, opportunity_type = o.opportunity_type, location = o.location, land_area = o.land_area,
    land_area_unit = COALESCE(o.land_area_unit, 'sqft'), gross_floor_area_sqft = o.gross_floor_area_sqft,
    proposed_development_type = o.proposed_development_type, estimated_units = o.estimated_units,
    expected_duration_months = o.expected_duration_months, source = o.source,
    expected_decision_date = o.expected_decision_date, owner_id = o.owner_id, notes = o.notes, status = o.status
   WHERE id = p_opportunity_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_submit_go_no_go(p_organization_id UUID, p_opportunity_id UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  o     public.opportunities;
  v_run UUID;
BEGIN
  PERFORM set_config('app.opportunity_actor', p_actor::text, true);
  o := public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  IF COALESCE((SELECT (public.fn_opportunity_metrics(s.id) ->> 'total_development_cost')::numeric
                 FROM public.feasibility_scenarios s WHERE s.opportunity_id = o.id AND s.kind = 'base'), 0) = 0 THEN
    RAISE EXCEPTION 'Enter the base case costs before asking for a decision' USING ERRCODE = 'PT422';
  END IF;

  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'go_no_go', o.id, NULL, left('Go / no-go: ' || o.name, 200), NULL, p_actor);
  PERFORM set_config('app.opportunity_transition', 'on', true);
  UPDATE public.opportunities SET run_id = v_run,
         status = CASE WHEN status = 'approved' THEN status ELSE 'feasibility_in_progress' END
   WHERE id = o.id;
  PERFORM set_config('app.opportunity_transition', 'off', true);
  -- No step applied: the request was approved on submission and already finished.
  PERFORM public.fn_go_no_go_finished(v_run)
     FROM public.approval_runs WHERE id = v_run AND status = 'approved';
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261183's function plus next steps on deals.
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
         AND public.fn_user_can_bid(p_organization_id, p.id, p_actor)
      UNION ALL
      -- The next step on a deal this person owns, due within 7 days or late.
      SELECT jsonb_build_object('kind', 'follow_up', 'id', o.id, 'title', o.next_step, 'project_id', NULL,
               'project_name', NULL, 'due', o.next_step_on, 'sub', o.name) AS r
        FROM public.opportunities o
       WHERE o.organization_id = p_organization_id AND o.deleted_at IS NULL AND COALESCE(o.owner_id, o.created_by) = p_actor
         AND v_perms && ARRAY['opportunities.manage', 'opportunities.view_all']
         AND o.next_step IS NOT NULL AND o.next_step_on <= v_today + 7 AND o.status NOT IN ('rejected', 'converted')) q),
    'today', v_today);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_log_opportunity_stage(),
  public.fn_require_opportunity_crm(UUID, UUID, UUID),
  public.fn_save_opportunity_contact(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_opportunity_contact(UUID, UUID, UUID, UUID),
  public.fn_log_opportunity_activity(UUID, UUID, JSONB, UUID),
  public.fn_delete_opportunity_activity(UUID, UUID, UUID, UUID),
  public.fn_set_opportunity_next_step(UUID, UUID, TEXT, DATE, BOOLEAN, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_save_opportunity_contact(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_opportunity_contact(UUID, UUID, UUID, UUID),
  public.fn_log_opportunity_activity(UUID, UUID, JSONB, UUID),
  public.fn_delete_opportunity_activity(UUID, UUID, UUID, UUID),
  public.fn_set_opportunity_next_step(UUID, UUID, TEXT, DATE, BOOLEAN, UUID)
  TO service_role;

COMMIT;
