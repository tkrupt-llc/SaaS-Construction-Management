-- Task 7.3: tax codes. A company keeps a list of codes with one default, and a
-- project uses the default or picks its own. Budgets, contracts and invoices read
-- them when they are built; nothing is calculated here.
BEGIN;

CREATE TABLE public.tax_codes (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  name             VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  rate             NUMERIC(6,3)  NOT NULL CHECK (rate BETWEEN 0 AND 100),
  is_default       BOOLEAN       NOT NULL DEFAULT FALSE,
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_tax_codes_default_active CHECK (NOT is_default OR is_active)
);
COMMENT ON TABLE public.tax_codes IS 'A company''s tax codes. Exactly one is the default, used by projects that pick none.';
CREATE UNIQUE INDEX uq_tax_codes_name ON public.tax_codes (organization_id, lower(btrim(name)));
CREATE UNIQUE INDEX uq_tax_codes_default ON public.tax_codes (organization_id) WHERE is_default;

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.tax_codes
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_tax_codes_updated_at BEFORE UPDATE ON public.tax_codes
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();

ALTER TABLE public.projects
  ADD COLUMN tax_code_id UUID REFERENCES public.tax_codes(id) ON DELETE SET NULL;
COMMENT ON COLUMN public.projects.tax_code_id IS 'This project''s tax code. NULL = the company default.';
CREATE INDEX idx_projects_tax_code ON public.projects (tax_code_id) WHERE tax_code_id IS NOT NULL;
CREATE TRIGGER trg_projects_tax_code_same_org
  BEFORE INSERT OR UPDATE OF tax_code_id ON public.projects
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('tax_codes', 'tax_code_id');

-- Every company starts with No tax as its default.
CREATE OR REPLACE FUNCTION public.fn_seed_tax_codes(p_organization_id UUID)
RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.tax_codes WHERE organization_id = p_organization_id) THEN
    RETURN;
  END IF;
  INSERT INTO public.tax_codes (organization_id, name, rate, is_default)
  VALUES (p_organization_id, 'No tax', 0, TRUE);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_organizations_seed_tax_codes()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_tax_codes(NEW.id);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_organizations_seed_tax_codes
  AFTER INSERT ON public.organizations FOR EACH ROW EXECUTE FUNCTION public.fn_organizations_seed_tax_codes();

SELECT public.fn_seed_tax_codes(id) FROM public.organizations;

-- Whether a live record uses the code. A module that references tax codes
-- (budgets, contracts, invoices) extends this.
CREATE OR REPLACE FUNCTION public.fn_tax_code_in_use(p_tax_code_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.projects WHERE tax_code_id = p_tax_code_id AND deleted_at IS NULL);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_tax_code_rows(p_organization_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', t.id, 'name', t.name, 'rate', t.rate, 'is_default', t.is_default, 'is_active', t.is_active,
           'in_use', public.fn_tax_code_in_use(t.id))
           ORDER BY t.is_default DESC, lower(t.name)), '[]'::jsonb)
    FROM public.tax_codes t
   WHERE t.organization_id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_tax_code(
  p_organization_id UUID, p_tax_code_id UUID, p_name TEXT, p_rate NUMERIC, p_is_active BOOLEAN,
  p_is_default BOOLEAN, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_name    TEXT    := btrim(COALESCE(p_name, ''));
  v_active  BOOLEAN := COALESCE(p_is_active, TRUE);
  v_default BOOLEAN := COALESCE(p_is_default, FALSE);
  v_id      UUID    := p_tax_code_id;
  v_was     BOOLEAN := FALSE;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  IF v_name = '' THEN
    RAISE EXCEPTION 'Give the tax code a name' USING ERRCODE = 'PT422';
  END IF;
  IF p_rate IS NULL OR p_rate < 0 OR p_rate > 100 OR p_rate <> round(p_rate, 3) THEN
    RAISE EXCEPTION 'The rate must be between 0 and 100, with up to three decimals' USING ERRCODE = 'PT422';
  END IF;
  IF v_id IS NOT NULL THEN
    SELECT is_default INTO v_was FROM public.tax_codes WHERE id = v_id AND organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Tax code not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.tax_codes
              WHERE organization_id = p_organization_id AND id IS DISTINCT FROM v_id
                AND lower(btrim(name)) = lower(v_name)) THEN
    RAISE EXCEPTION 'A tax code with this name already exists' USING ERRCODE = 'PT409';
  END IF;
  IF v_was AND NOT v_default THEN
    RAISE EXCEPTION 'Make another code the company default first' USING ERRCODE = 'PT409';
  END IF;
  IF v_default AND NOT v_active THEN
    RAISE EXCEPTION 'The company default must be active' USING ERRCODE = 'PT409';
  END IF;
  IF NOT v_active AND v_id IS NOT NULL AND public.fn_tax_code_in_use(v_id) THEN
    RAISE EXCEPTION 'This tax code is in use, so it cannot be turned off' USING ERRCODE = 'PT409';
  END IF;

  IF v_default THEN
    UPDATE public.tax_codes SET is_default = FALSE
     WHERE organization_id = p_organization_id AND is_default AND id IS DISTINCT FROM v_id;
  END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.tax_codes (organization_id, name, rate, is_active, is_default)
    VALUES (p_organization_id, v_name, p_rate, v_active, v_default)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.tax_codes SET name = v_name, rate = p_rate, is_active = v_active, is_default = v_default
     WHERE id = v_id;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_tax_code(p_organization_id UUID, p_tax_code_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_default BOOLEAN;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  SELECT is_default INTO v_default FROM public.tax_codes
   WHERE id = p_tax_code_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Tax code not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_default THEN
    RAISE EXCEPTION 'Make another code the company default first' USING ERRCODE = 'PT409';
  END IF;
  IF public.fn_tax_code_in_use(p_tax_code_id) THEN
    RAISE EXCEPTION 'This tax code is in use, so it cannot be deleted' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.tax_codes WHERE id = p_tax_code_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The project's choice and the code in effect: later modules read the rate here.
CREATE OR REPLACE FUNCTION public.fn_project_tax(p_organization_id UUID, p_project_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'tax_code_id', p.tax_code_id,
           'effective', jsonb_build_object('id', t.id, 'name', t.name, 'rate', t.rate))
    FROM public.projects p
    JOIN public.tax_codes t
      ON t.organization_id = p.organization_id
     AND (t.id = p.tax_code_id OR (p.tax_code_id IS NULL AND t.is_default))
   WHERE p.id = p_project_id AND p.organization_id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_set_project_tax_code(
  p_organization_id UUID, p_project_id UUID, p_tax_code_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_active BOOLEAN;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF p_tax_code_id IS NOT NULL THEN
    SELECT is_active INTO v_active FROM public.tax_codes
     WHERE id = p_tax_code_id AND organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Tax code not found' USING ERRCODE = 'PT404';
    END IF;
    IF NOT v_active THEN
      RAISE EXCEPTION 'This tax code is turned off' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  UPDATE public.projects SET tax_code_id = p_tax_code_id
   WHERE id = p_project_id AND organization_id = p_organization_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Members read the list directly; writes go through the backend.
ALTER TABLE public.tax_codes ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.tax_codes FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
REVOKE ALL ON public.tax_codes FROM anon, authenticated;
GRANT SELECT ON public.tax_codes TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.tax_codes TO service_role;

REVOKE ALL ON FUNCTION
  public.fn_seed_tax_codes(UUID),
  public.fn_organizations_seed_tax_codes(),
  public.fn_tax_code_in_use(UUID),
  public.fn_tax_code_rows(UUID),
  public.fn_save_tax_code(UUID, UUID, TEXT, NUMERIC, BOOLEAN, BOOLEAN, UUID),
  public.fn_delete_tax_code(UUID, UUID, UUID),
  public.fn_project_tax(UUID, UUID),
  public.fn_set_project_tax_code(UUID, UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_seed_tax_codes(UUID),
  public.fn_tax_code_in_use(UUID),
  public.fn_tax_code_rows(UUID),
  public.fn_save_tax_code(UUID, UUID, TEXT, NUMERIC, BOOLEAN, BOOLEAN, UUID),
  public.fn_delete_tax_code(UUID, UUID, UUID),
  public.fn_project_tax(UUID, UUID),
  public.fn_set_project_tax_code(UUID, UUID, UUID, UUID)
  TO service_role;

COMMIT;
