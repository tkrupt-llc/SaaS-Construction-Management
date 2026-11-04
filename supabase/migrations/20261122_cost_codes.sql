BEGIN;

-- Cost codes, Task 7.2 (1/3 migrations): cost types, each project's work
-- breakdown (WBS) and the company codes a project hides, plus new rules on the
-- existing company-wide cost_codes tree.
--
-- "In use" is answered by fn_cost_code_in_use, fn_cost_type_in_use and
-- fn_wbs_item_in_use. Later tasks that add references (budget lines with a cost
-- type or WBS item, costs, contracts, tasks) extend these functions only.

-- ---------------------------------------------------------------------------
-- In use
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_cost_code_in_use(p_cost_code_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.budget_lines WHERE cost_code_id = p_cost_code_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Nothing references cost types or WBS items yet (Task 7.5 adds them).
CREATE OR REPLACE FUNCTION public.fn_cost_type_in_use(p_cost_type_id UUID)
RETURNS BOOLEAN AS $$
  SELECT FALSE;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_wbs_item_in_use(p_item_id UUID)
RETURNS BOOLEAN AS $$
  SELECT FALSE;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Cost types
-- ---------------------------------------------------------------------------
CREATE TABLE public.cost_types (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  code             VARCHAR(10)   NOT NULL CHECK (btrim(code) <> ''),
  name             VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  sort_order       INTEGER       NOT NULL DEFAULT 0,
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE public.cost_types IS 'How money is spent (Labor, Materials, ...): a company list, optional on budget lines and costs from Task 7.5.';
CREATE UNIQUE INDEX uq_cost_types_code ON public.cost_types (organization_id, lower(btrim(code)));
CREATE UNIQUE INDEX uq_cost_types_name ON public.cost_types (organization_id, lower(btrim(name)));

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.cost_types
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_cost_types_updated_at BEFORE UPDATE ON public.cost_types
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();

CREATE OR REPLACE FUNCTION public.fn_seed_cost_types(p_organization_id UUID)
RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.cost_types WHERE organization_id = p_organization_id) THEN
    RETURN;
  END IF;
  INSERT INTO public.cost_types (organization_id, code, name, sort_order)
  SELECT p_organization_id, t.code, t.name, t.sort_order FROM (VALUES
    ('L', 'Labor', 1), ('M', 'Materials', 2), ('E', 'Equipment', 3),
    ('S', 'Subcontract', 4), ('PS', 'Professional services', 5), ('O', 'Other', 6)
  ) AS t(code, name, sort_order);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_organizations_seed_cost_types()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_cost_types(NEW.id);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_organizations_seed_cost_types
  AFTER INSERT ON public.organizations FOR EACH ROW EXECUTE FUNCTION public.fn_organizations_seed_cost_types();

SELECT public.fn_seed_cost_types(id) FROM public.organizations;

-- ---------------------------------------------------------------------------
-- Cost codes: a code in use keeps its number; no inactive parent over active
-- children; deleting a code also removes it from projects' hidden lists.
-- (Copy of fn_cost_code_rules from schema_v4_6 with those additions.)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_cost_code_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_parent  RECORD;
  v_cycle   BOOLEAN;
BEGIN
  IF NEW.parent_id IS NULL THEN
    NEW.level := 1;
  ELSE
    SELECT level, deleted_at INTO v_parent FROM public.cost_codes WHERE id = NEW.parent_id;
    IF v_parent.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'The parent cost code is deleted' USING ERRCODE = 'PT422';
    END IF;
    IF v_parent.level >= 6 THEN
      RAISE EXCEPTION 'Cost codes can be at most 6 levels deep' USING ERRCODE = 'PT422';
    END IF;
    NEW.level := v_parent.level + 1;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.code IS DISTINCT FROM OLD.code AND public.fn_cost_code_in_use(OLD.id) THEN
      RAISE EXCEPTION 'This cost code is in use: its number cannot change' USING ERRCODE = 'PT409';
    END IF;

    IF NEW.parent_id IS DISTINCT FROM OLD.parent_id THEN
      IF NEW.parent_id = NEW.id THEN
        RAISE EXCEPTION 'A cost code cannot be its own parent' USING ERRCODE = 'PT422';
      END IF;
      WITH RECURSIVE anc AS (
        SELECT id, parent_id FROM public.cost_codes WHERE id = NEW.parent_id
        UNION ALL
        SELECT c.id, c.parent_id FROM public.cost_codes c JOIN anc ON c.id = anc.parent_id
      )
      SELECT EXISTS (SELECT 1 FROM anc WHERE id = NEW.id) INTO v_cycle;
      IF v_cycle THEN
        RAISE EXCEPTION 'That move would create a loop in the cost-code tree' USING ERRCODE = 'PT422';
      END IF;
      IF EXISTS (SELECT 1 FROM public.cost_codes WHERE parent_id = NEW.id AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Move or delete the child codes before moving this one' USING ERRCODE = 'PT409';
      END IF;
    END IF;

    IF OLD.is_active AND NOT NEW.is_active
       AND EXISTS (SELECT 1 FROM public.cost_codes
                    WHERE parent_id = NEW.id AND deleted_at IS NULL AND is_active) THEN
      RAISE EXCEPTION 'Turn off its sub-codes first' USING ERRCODE = 'PT409';
    END IF;

    IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
      IF EXISTS (SELECT 1 FROM public.cost_codes WHERE parent_id = NEW.id AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Delete its sub-codes first' USING ERRCODE = 'PT409';
      END IF;
      IF public.fn_cost_code_in_use(NEW.id) THEN
        RAISE EXCEPTION 'This cost code is in use: turn it off instead' USING ERRCODE = 'PT409';
      END IF;
      DELETE FROM public.project_hidden_cost_codes WHERE cost_code_id = NEW.id;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Project work breakdown
-- ---------------------------------------------------------------------------
CREATE TABLE public.project_wbs_items (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  parent_id        UUID          REFERENCES public.project_wbs_items(id) ON DELETE RESTRICT,
  code             VARCHAR(30)   CHECK (code IS NULL OR btrim(code) <> ''),
  name             VARCHAR(200)  NOT NULL CHECK (btrim(name) <> ''),
  position         INTEGER       NOT NULL DEFAULT 0,
  level            SMALLINT      NOT NULL DEFAULT 1 CHECK (level BETWEEN 1 AND 4),
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at       TIMESTAMPTZ
);
COMMENT ON TABLE public.project_wbs_items IS 'A project''s work breakdown: which part of the project a cost belongs to (Tower A, Level 1, Site works). Up to 4 levels; level set by trigger.';
CREATE INDEX idx_project_wbs_items_project ON public.project_wbs_items (project_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX uq_project_wbs_items_sibling_name ON public.project_wbs_items
  (project_id, COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(btrim(name)))
  WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX uq_project_wbs_items_code ON public.project_wbs_items (project_id, lower(btrim(code)))
  WHERE code IS NOT NULL AND deleted_at IS NULL;

CREATE OR REPLACE FUNCTION public.fn_wbs_item_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_parent  RECORD;
  v_cycle   BOOLEAN;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.project_id IS DISTINCT FROM OLD.project_id THEN
    RAISE EXCEPTION 'A work breakdown item cannot move to another project' USING ERRCODE = 'PT409';
  END IF;

  IF NEW.parent_id IS NULL THEN
    NEW.level := 1;
  ELSE
    SELECT project_id, level, deleted_at INTO v_parent FROM public.project_wbs_items WHERE id = NEW.parent_id;
    IF v_parent.project_id IS DISTINCT FROM NEW.project_id THEN
      RAISE EXCEPTION 'The parent must be in the same project' USING ERRCODE = 'PT422';
    END IF;
    IF v_parent.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'The parent item is deleted' USING ERRCODE = 'PT422';
    END IF;
    IF v_parent.level >= 4 THEN
      RAISE EXCEPTION 'The work breakdown can be at most 4 levels deep' USING ERRCODE = 'PT422';
    END IF;
    NEW.level := v_parent.level + 1;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.parent_id IS DISTINCT FROM OLD.parent_id THEN
      IF NEW.parent_id = NEW.id THEN
        RAISE EXCEPTION 'An item cannot be its own parent' USING ERRCODE = 'PT422';
      END IF;
      WITH RECURSIVE anc AS (
        SELECT id, parent_id FROM public.project_wbs_items WHERE id = NEW.parent_id
        UNION ALL
        SELECT w.id, w.parent_id FROM public.project_wbs_items w JOIN anc ON w.id = anc.parent_id
      )
      SELECT EXISTS (SELECT 1 FROM anc WHERE id = NEW.id) INTO v_cycle;
      IF v_cycle THEN
        RAISE EXCEPTION 'That move would create a loop in the work breakdown' USING ERRCODE = 'PT422';
      END IF;
      IF EXISTS (SELECT 1 FROM public.project_wbs_items WHERE parent_id = NEW.id AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Move or delete the sub-items before moving this one' USING ERRCODE = 'PT409';
      END IF;
    END IF;

    IF OLD.is_active AND NOT NEW.is_active
       AND EXISTS (SELECT 1 FROM public.project_wbs_items
                    WHERE parent_id = NEW.id AND deleted_at IS NULL AND is_active) THEN
      RAISE EXCEPTION 'Turn off its sub-items first' USING ERRCODE = 'PT409';
    END IF;

    IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
      IF EXISTS (SELECT 1 FROM public.project_wbs_items WHERE parent_id = NEW.id AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Delete its sub-items first' USING ERRCODE = 'PT409';
      END IF;
      IF public.fn_wbs_item_in_use(NEW.id) THEN
        RAISE EXCEPTION 'This item is in use: turn it off instead' USING ERRCODE = 'PT409';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_wbs_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_project_id
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON public.project_wbs_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');
CREATE TRIGGER trg_01_org_same_parent_id
  BEFORE INSERT OR UPDATE OF organization_id, parent_id ON public.project_wbs_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('project_wbs_items', 'parent_id');
CREATE TRIGGER trg_02_wbs_item_rules
  BEFORE INSERT OR UPDATE ON public.project_wbs_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_wbs_item_rules();
CREATE TRIGGER trg_project_wbs_items_updated_at BEFORE UPDATE ON public.project_wbs_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON public.project_wbs_items
  FOR EACH ROW EXECUTE FUNCTION public.fn_block_hard_delete();

-- ---------------------------------------------------------------------------
-- Company codes a project hides (hiding a code hides its sub-codes too)
-- ---------------------------------------------------------------------------
CREATE TABLE public.project_hidden_cost_codes (
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  cost_code_id     UUID          NOT NULL REFERENCES public.cost_codes(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  PRIMARY KEY (project_id, cost_code_id)
);
COMMENT ON TABLE public.project_hidden_cost_codes IS 'Company cost codes a project does not use. A code shows in the project when neither it nor any ancestor is listed here.';

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_hidden_cost_codes
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_project_id
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON public.project_hidden_cost_codes
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');
CREATE TRIGGER trg_01_org_same_cost_code_id
  BEFORE INSERT OR UPDATE OF organization_id, cost_code_id ON public.project_hidden_cost_codes
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('cost_codes', 'cost_code_id');

-- ---------------------------------------------------------------------------
-- Reads: cost types like cost codes (every member); a project's WBS and hidden
-- codes follow the project's visibility. Writes go through the backend.
-- ---------------------------------------------------------------------------
ALTER TABLE public.cost_types ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_wbs_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_hidden_cost_codes ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.cost_types FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
CREATE POLICY team_read ON public.project_wbs_items FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
CREATE POLICY team_read ON public.project_hidden_cost_codes FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));

REVOKE ALL ON public.cost_types, public.project_wbs_items, public.project_hidden_cost_codes FROM anon, authenticated;
GRANT SELECT ON public.cost_types, public.project_wbs_items, public.project_hidden_cost_codes TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.cost_types, public.project_wbs_items TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.project_hidden_cost_codes TO service_role;
GRANT DELETE ON public.cost_types TO service_role;

-- ---------------------------------------------------------------------------
-- Permission. Admin receives every permission when an organization is created
-- (fn_seed_default_roles), so only existing Admin roles need it here.
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('cost_codes.manage', 'Finance', 'Manage cost codes',
   'Edit the company''s cost codes and cost types, and import them.', 110);

INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
SELECT r.id, r.organization_id, 'cost_codes.manage' FROM public.roles r WHERE r.key = 'admin'
ON CONFLICT DO NOTHING;

REVOKE ALL ON FUNCTION public.fn_cost_code_in_use(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_cost_type_in_use(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_wbs_item_in_use(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_seed_cost_types(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_organizations_seed_cost_types() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_wbs_item_rules() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_cost_code_in_use(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_cost_type_in_use(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_wbs_item_in_use(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_seed_cost_types(UUID) TO service_role;

COMMIT;
