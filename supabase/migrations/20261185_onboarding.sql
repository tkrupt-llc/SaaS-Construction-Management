-- Onboarding: what the company does (developer, contractor or both) and the defaults that follow,
-- whether its first-login setup is finished, the Home setup list, and importing vendors.
BEGIN;

ALTER TABLE public.organizations
  ADD COLUMN company_type     VARCHAR(12) NOT NULL DEFAULT 'both' CHECK (company_type IN ('developer', 'contractor', 'both')),
  ADD COLUMN setup_done_at    TIMESTAMPTZ,
  ADD COLUMN setup_hidden_at  TIMESTAMPTZ;
COMMENT ON COLUMN public.organizations.company_type    IS 'What the company does. Changed through fn_set_company_type, which also sets the starter defaults.';
COMMENT ON COLUMN public.organizations.setup_done_at   IS 'When the first-login setup was finished or skipped. NULL: it still opens.';
COMMENT ON COLUMN public.organizations.setup_hidden_at IS 'When the Get started list on Home was hidden.';
UPDATE public.organizations SET setup_done_at = NOW();

-- The starter cost codes. Contractor numbers never match developer ones, so converting an
-- opportunity (which posts to 01 to 09) fails clearly instead of landing on the wrong code.
CREATE OR REPLACE FUNCTION public.fn_starter_cost_codes(p_company_type TEXT)
RETURNS TABLE (code TEXT, name TEXT) AS $$
  SELECT * FROM (VALUES
    ('01', 'Land Acquisition'), ('02', 'Entitlements'), ('03', 'Design and Consultants'),
    ('04', 'Horizontal Development'), ('05', 'Vertical Construction'), ('06', 'Utilities'),
    ('07', 'Sales and Marketing'), ('08', 'Financing'), ('09', 'Contingency'), ('10', 'Closeout')
  ) AS d(code, name) WHERE p_company_type <> 'contractor'
  UNION ALL
  SELECT * FROM (VALUES
    ('100', 'Project Management and Supervision'), ('110', 'Permits, Insurance and Bonds'),
    ('120', 'Site Preparation and Demolition'), ('130', 'Earthwork and Site Utilities'), ('140', 'Concrete Works'),
    ('150', 'Masonry Works'), ('160', 'Structural Steel'), ('170', 'Carpentry and Millwork'),
    ('180', 'Roofing and Waterproofing'), ('190', 'Doors and Windows'), ('200', 'Interior Finishes'),
    ('210', 'Fixtures and Equipment'), ('220', 'Plumbing Works'), ('230', 'Heating and Cooling'),
    ('240', 'Electrical Works'), ('250', 'Fire Protection and Low Voltage'), ('260', 'Paving and Landscaping'),
    ('270', 'Cleanup and Closeout'), ('280', 'Contingency')
  ) AS c(code, name) WHERE p_company_type = 'contractor';
$$ LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp;

-- Whether the company's cost codes are still exactly the starter list it was given.
CREATE OR REPLACE FUNCTION public.fn_cost_codes_are_starter(p_organization_id UUID)
RETURNS BOOLEAN AS $$
  SELECT NOT EXISTS (
    (SELECT c.code::text, c.name::text FROM public.cost_codes c
      WHERE c.organization_id = p_organization_id
     EXCEPT SELECT s.code, s.name FROM public.fn_starter_cost_codes(o.company_type) s)
    UNION ALL
    (SELECT s.code, s.name FROM public.fn_starter_cost_codes(o.company_type) s
     EXCEPT SELECT c.code::text, c.name::text FROM public.cost_codes c
      WHERE c.organization_id = p_organization_id AND c.is_active AND c.deleted_at IS NULL))
    FROM public.organizations o WHERE o.id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Sets the type. While the company has no projects, its project types follow, and so do its cost
-- codes if nobody has changed them.
CREATE OR REPLACE FUNCTION public.fn_set_company_type(p_organization_id UUID, p_company_type TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_old      TEXT;
  v_starter  BOOLEAN;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  IF p_company_type IS NULL OR p_company_type NOT IN ('developer', 'contractor', 'both') THEN
    RAISE EXCEPTION 'Choose developer, contractor or both' USING ERRCODE = 'PT422';
  END IF;
  SELECT company_type INTO v_old FROM public.organizations WHERE id = p_organization_id FOR UPDATE;
  IF v_old = p_company_type THEN
    RETURN;
  END IF;
  v_starter := public.fn_cost_codes_are_starter(p_organization_id);
  UPDATE public.organizations SET company_type = p_company_type WHERE id = p_organization_id;
  IF EXISTS (SELECT 1 FROM public.projects WHERE organization_id = p_organization_id) THEN
    RETURN;
  END IF;

  IF v_starter AND (v_old = 'contractor') <> (p_company_type = 'contractor') THEN
    BEGIN
      DELETE FROM public.cost_codes WHERE organization_id = p_organization_id;
      INSERT INTO public.cost_codes (organization_id, code, name)
      SELECT p_organization_id, s.code, s.name FROM public.fn_starter_cost_codes(p_company_type) s;
    EXCEPTION WHEN foreign_key_violation THEN
      NULL;   -- something already uses a code: keep the list
    END;
  END IF;

  UPDATE public.project_types
     SET is_active = CASE WHEN lower(name) = 'general contracting' THEN p_company_type <> 'developer'
                          ELSE p_company_type <> 'contractor' END,
         sort_order = CASE WHEN lower(name) <> 'general contracting' THEN sort_order
                           WHEN p_company_type = 'contractor' THEN 0 ELSE 7 END
   WHERE organization_id = p_organization_id
     AND lower(name) IN ('raw land acquisition', 'horizontal land development', 'general contracting');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- What the Get started list on Home ticks.
CREATE OR REPLACE FUNCTION public.fn_setup_progress(p_organization_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'hidden', o.setup_hidden_at IS NOT NULL,
    'profile', btrim(COALESCE(o.legal_name, '')) <> '',
    'cost_codes', NOT public.fn_cost_codes_are_starter(o.id),
    'approvals', EXISTS (SELECT 1 FROM public.approval_chains WHERE organization_id = o.id AND updated_by IS NOT NULL),
    'vendors', EXISTS (SELECT 1 FROM public.vendors WHERE organization_id = o.id AND deleted_at IS NULL),
    'team', (SELECT count(*) FROM public.memberships WHERE organization_id = o.id AND is_active) > 1
            OR EXISTS (SELECT 1 FROM public.organization_invitations WHERE organization_id = o.id AND status = 'pending'),
    'project', EXISTS (SELECT 1 FROM public.projects WHERE organization_id = o.id AND deleted_at IS NULL))
    FROM public.organizations o WHERE o.id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Adds a whole file of vendors, or none. Each is a fn_save_vendor body.
CREATE OR REPLACE FUNCTION public.fn_import_vendors(p_organization_id UUID, p_vendors JSONB, p_actor UUID)
RETURNS INTEGER AS $$
DECLARE
  v  JSONB;
  n  INTEGER := 0;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'vendors.manage');
  FOR v IN SELECT value FROM jsonb_array_elements(COALESCE(p_vendors, '[]'::jsonb)) LOOP
    PERFORM public.fn_save_vendor(p_organization_id, NULL, v, p_actor);
    n := n + 1;
  END LOOP;
  RETURN n;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_starter_cost_codes(TEXT), public.fn_cost_codes_are_starter(UUID),
  public.fn_set_company_type(UUID, TEXT, UUID), public.fn_setup_progress(UUID),
  public.fn_import_vendors(UUID, JSONB, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_set_company_type(UUID, TEXT, UUID), public.fn_setup_progress(UUID),
  public.fn_import_vendors(UUID, JSONB, UUID) TO service_role;

COMMIT;
