BEGIN;

-- Cost codes, Task 7.2 (2/3 migrations): changing the company's cost codes and
-- cost types (Manage cost codes), and a project's work breakdown and hidden
-- codes (whoever can edit the project). Codes and names are stored trimmed and
-- compared case-insensitively.

-- ---------------------------------------------------------------------------
-- Company cost codes
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_save_cost_code(
  p_organization_id UUID, p_cost_code_id UUID, p_code TEXT, p_name TEXT, p_parent_id UUID,
  p_is_active BOOLEAN, p_actor UUID)
RETURNS SETOF public.cost_codes AS $$
DECLARE
  v_code  TEXT := btrim(COALESCE(p_code, ''));
  v_name  TEXT := btrim(COALESCE(p_name, ''));
  v_id    UUID := p_cost_code_id;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'cost_codes.manage');
  IF v_code = '' OR v_name = '' THEN
    RAISE EXCEPTION 'Give the cost code a number and a name' USING ERRCODE = 'PT422';
  END IF;
  IF p_parent_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.cost_codes
        WHERE id = p_parent_id AND organization_id = p_organization_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Parent cost code not found' USING ERRCODE = 'PT404';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cost_codes
              WHERE organization_id = p_organization_id AND deleted_at IS NULL
                AND lower(btrim(code)) = lower(v_code) AND id IS DISTINCT FROM v_id) THEN
    RAISE EXCEPTION 'A cost code with this number already exists' USING ERRCODE = 'PT409';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.cost_codes (organization_id, code, name, parent_id, is_active)
    VALUES (p_organization_id, v_code, v_name, p_parent_id, COALESCE(p_is_active, TRUE))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.cost_codes
       SET code = v_code, name = v_name, parent_id = p_parent_id, is_active = COALESCE(p_is_active, is_active)
     WHERE id = v_id AND organization_id = p_organization_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Cost code not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
  RETURN QUERY SELECT * FROM public.cost_codes WHERE id = v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Soft delete; the cost_codes trigger refuses codes in use or with sub-codes.
CREATE OR REPLACE FUNCTION public.fn_delete_cost_code(p_organization_id UUID, p_cost_code_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'cost_codes.manage');
  UPDATE public.cost_codes SET deleted_at = NOW()
   WHERE id = p_cost_code_id AND organization_id = p_organization_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Cost code not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Cost types
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_save_cost_type(
  p_organization_id UUID, p_cost_type_id UUID, p_code TEXT, p_name TEXT, p_is_active BOOLEAN, p_actor UUID)
RETURNS SETOF public.cost_types AS $$
DECLARE
  v_code  TEXT := btrim(COALESCE(p_code, ''));
  v_name  TEXT := btrim(COALESCE(p_name, ''));
  v_id    UUID := p_cost_type_id;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'cost_codes.manage');
  IF v_code = '' OR v_name = '' THEN
    RAISE EXCEPTION 'Give the cost type a code and a name' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cost_types
              WHERE organization_id = p_organization_id AND id IS DISTINCT FROM v_id
                AND (lower(btrim(code)) = lower(v_code) OR lower(btrim(name)) = lower(v_name))) THEN
    RAISE EXCEPTION 'A cost type with this code or name already exists' USING ERRCODE = 'PT409';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.cost_types (organization_id, code, name, is_active, sort_order)
    VALUES (p_organization_id, v_code, v_name, COALESCE(p_is_active, TRUE),
            (SELECT COALESCE(max(sort_order), 0) + 1 FROM public.cost_types WHERE organization_id = p_organization_id))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.cost_types SET code = v_code, name = v_name, is_active = COALESCE(p_is_active, is_active)
     WHERE id = v_id AND organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Cost type not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
  RETURN QUERY SELECT * FROM public.cost_types WHERE id = v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_cost_type(p_organization_id UUID, p_cost_type_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'cost_codes.manage');
  IF public.fn_cost_type_in_use(p_cost_type_id) THEN
    RAISE EXCEPTION 'This cost type is in use: turn it off instead' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.cost_types WHERE id = p_cost_type_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Cost type not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_ids must be exactly the company's cost types, in the new order.
CREATE OR REPLACE FUNCTION public.fn_reorder_cost_types(p_organization_id UUID, p_ids UUID[], p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'cost_codes.manage');
  IF COALESCE(cardinality(p_ids), 0) = 0
     OR cardinality(p_ids) <> (SELECT count(DISTINCT x) FROM unnest(p_ids) x)
     OR (SELECT array_agg(x ORDER BY x) FROM unnest(p_ids) x)
        IS DISTINCT FROM (SELECT array_agg(id ORDER BY id) FROM public.cost_types WHERE organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Send every cost type exactly once' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.cost_types t SET sort_order = u.ord
    FROM unnest(p_ids) WITH ORDINALITY AS u(id, ord)
   WHERE t.id = u.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- A project's hidden codes and work breakdown
-- ---------------------------------------------------------------------------
-- Replaces the set of company codes the project hides.
CREATE OR REPLACE FUNCTION public.fn_set_project_hidden_cost_codes(
  p_organization_id UUID, p_project_id UUID, p_cost_code_ids UUID[], p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF EXISTS (SELECT 1 FROM unnest(COALESCE(p_cost_code_ids, '{}')) x
              WHERE NOT EXISTS (SELECT 1 FROM public.cost_codes c
                                 WHERE c.id = x AND c.organization_id = p_organization_id AND c.deleted_at IS NULL)) THEN
    RAISE EXCEPTION 'Cost code not found' USING ERRCODE = 'PT404';
  END IF;
  DELETE FROM public.project_hidden_cost_codes
   WHERE project_id = p_project_id AND NOT (cost_code_id = ANY (COALESCE(p_cost_code_ids, '{}')));
  INSERT INTO public.project_hidden_cost_codes (organization_id, project_id, cost_code_id)
  SELECT DISTINCT p_organization_id, p_project_id, x FROM unnest(COALESCE(p_cost_code_ids, '{}')) x
  ON CONFLICT DO NOTHING;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- New items, and items moved to another parent, go last among their siblings.
CREATE OR REPLACE FUNCTION public.fn_save_wbs_item(
  p_organization_id UUID, p_project_id UUID, p_item_id UUID, p_code TEXT, p_name TEXT, p_parent_id UUID,
  p_is_active BOOLEAN, p_actor UUID)
RETURNS SETOF public.project_wbs_items AS $$
DECLARE
  v_code  TEXT := NULLIF(btrim(COALESCE(p_code, '')), '');
  v_name  TEXT := btrim(COALESCE(p_name, ''));
  v_id    UUID := p_item_id;
  v_old   public.project_wbs_items;
  v_next  INTEGER;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF v_name = '' THEN
    RAISE EXCEPTION 'Give the item a name' USING ERRCODE = 'PT422';
  END IF;
  IF p_parent_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.project_wbs_items
        WHERE id = p_parent_id AND project_id = p_project_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'The parent must be in the same project' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.project_wbs_items
              WHERE project_id = p_project_id AND deleted_at IS NULL AND id IS DISTINCT FROM v_id
                AND ((parent_id IS NOT DISTINCT FROM p_parent_id AND lower(btrim(name)) = lower(v_name))
                     OR (v_code IS NOT NULL AND lower(btrim(code)) = lower(v_code)))) THEN
    RAISE EXCEPTION 'An item with this name or code already exists here' USING ERRCODE = 'PT409';
  END IF;

  SELECT COALESCE(max(position), 0) + 1 INTO v_next FROM public.project_wbs_items
   WHERE project_id = p_project_id AND parent_id IS NOT DISTINCT FROM p_parent_id AND deleted_at IS NULL;

  IF v_id IS NULL THEN
    INSERT INTO public.project_wbs_items (organization_id, project_id, parent_id, code, name, position, is_active)
    VALUES (p_organization_id, p_project_id, p_parent_id, v_code, v_name, v_next, COALESCE(p_is_active, TRUE))
    RETURNING id INTO v_id;
  ELSE
    SELECT * INTO v_old FROM public.project_wbs_items
     WHERE id = v_id AND project_id = p_project_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Item not found' USING ERRCODE = 'PT404';
    END IF;
    UPDATE public.project_wbs_items
       SET code = v_code, name = v_name, parent_id = p_parent_id, is_active = COALESCE(p_is_active, is_active),
           position = CASE WHEN v_old.parent_id IS NOT DISTINCT FROM p_parent_id THEN position ELSE v_next END
     WHERE id = v_id;
  END IF;
  RETURN QUERY SELECT * FROM public.project_wbs_items WHERE id = v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_wbs_item(
  p_organization_id UUID, p_project_id UUID, p_item_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  UPDATE public.project_wbs_items SET deleted_at = NOW()
   WHERE id = p_item_id AND project_id = p_project_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Item not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_ids must be exactly the live children of p_parent_id (NULL = top level).
CREATE OR REPLACE FUNCTION public.fn_reorder_wbs(
  p_organization_id UUID, p_project_id UUID, p_parent_id UUID, p_ids UUID[], p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF COALESCE(cardinality(p_ids), 0) = 0
     OR cardinality(p_ids) <> (SELECT count(DISTINCT x) FROM unnest(p_ids) x)
     OR (SELECT array_agg(x ORDER BY x) FROM unnest(p_ids) x)
        IS DISTINCT FROM (SELECT array_agg(id ORDER BY id) FROM public.project_wbs_items
                           WHERE project_id = p_project_id AND parent_id IS NOT DISTINCT FROM p_parent_id
                             AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Send every item under this parent exactly once' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.project_wbs_items w SET position = u.ord
    FROM unnest(p_ids) WITH ORDINALITY AS u(id, ord)
   WHERE w.id = u.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_save_cost_code(UUID, UUID, TEXT, TEXT, UUID, BOOLEAN, UUID),
  public.fn_delete_cost_code(UUID, UUID, UUID),
  public.fn_save_cost_type(UUID, UUID, TEXT, TEXT, BOOLEAN, UUID),
  public.fn_delete_cost_type(UUID, UUID, UUID),
  public.fn_reorder_cost_types(UUID, UUID[], UUID),
  public.fn_set_project_hidden_cost_codes(UUID, UUID, UUID[], UUID),
  public.fn_save_wbs_item(UUID, UUID, UUID, TEXT, TEXT, UUID, BOOLEAN, UUID),
  public.fn_delete_wbs_item(UUID, UUID, UUID, UUID),
  public.fn_reorder_wbs(UUID, UUID, UUID, UUID[], UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_save_cost_code(UUID, UUID, TEXT, TEXT, UUID, BOOLEAN, UUID),
  public.fn_delete_cost_code(UUID, UUID, UUID),
  public.fn_save_cost_type(UUID, UUID, TEXT, TEXT, BOOLEAN, UUID),
  public.fn_delete_cost_type(UUID, UUID, UUID),
  public.fn_reorder_cost_types(UUID, UUID[], UUID),
  public.fn_set_project_hidden_cost_codes(UUID, UUID, UUID[], UUID),
  public.fn_save_wbs_item(UUID, UUID, UUID, TEXT, TEXT, UUID, BOOLEAN, UUID),
  public.fn_delete_wbs_item(UUID, UUID, UUID, UUID),
  public.fn_reorder_wbs(UUID, UUID, UUID, UUID[], UUID)
  TO service_role;

COMMIT;
