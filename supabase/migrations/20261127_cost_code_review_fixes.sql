BEGIN;

-- Cost codes, Task 7.2 final review fixes:
-- 1. No active cost code or WBS item under an inactive parent: adding one,
--    moving one there, or turning one on under an inactive parent is refused
--    (the trigger copies are from 20261122 with that check added).
-- 2. Import: a column the file does not have (Parent code, Active) leaves that
--    value of an existing code alone; over-long codes and names, and active rows
--    under a turned-off parent, are row errors.
-- 3. Lists and import results come back as one JSON value, so PostgREST's
--    max-rows cap (1,000) never cuts them short.

CREATE OR REPLACE FUNCTION public.fn_cost_code_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_parent  RECORD;
  v_cycle   BOOLEAN;
BEGIN
  IF NEW.parent_id IS NULL THEN
    NEW.level := 1;
  ELSE
    SELECT level, deleted_at, is_active INTO v_parent FROM public.cost_codes WHERE id = NEW.parent_id;
    IF NEW.is_active AND NOT v_parent.is_active
       AND (TG_OP = 'INSERT' OR NEW.parent_id IS DISTINCT FROM OLD.parent_id OR NOT OLD.is_active) THEN
      RAISE EXCEPTION 'Turn on its parent first' USING ERRCODE = 'PT409';
    END IF;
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
    SELECT project_id, level, deleted_at, is_active INTO v_parent FROM public.project_wbs_items WHERE id = NEW.parent_id;
    IF NEW.is_active AND NOT v_parent.is_active
       AND (TG_OP = 'INSERT' OR NEW.parent_id IS DISTINCT FROM OLD.parent_id OR NOT OLD.is_active) THEN
      RAISE EXCEPTION 'Turn on its parent first' USING ERRCODE = 'PT409';
    END IF;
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

DROP FUNCTION public.fn_import_cost_codes(UUID, JSONB, BOOLEAN, UUID);
-- p_rows: [{row_number, code, name, parent_code?, is_active?}]; a key is left out
-- when the file has no such column. Returns {rows, added, updated, errors}.
CREATE OR REPLACE FUNCTION public.fn_import_cost_codes(
  p_organization_id UUID, p_rows JSONB, p_dry_run BOOLEAN, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  r       RECORD;
  v_id    UUID;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'cost_codes.manage');
  IF jsonb_typeof(COALESCE(p_rows, '[]'::jsonb)) <> 'array' THEN
    RAISE EXCEPTION 'Rows must be a list' USING ERRCODE = 'PT422';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS _cc_import (
    row_number INT, code TEXT, name TEXT, parent_code TEXT, is_active BOOLEAN, active_ok BOOLEAN,
    has_parent BOOLEAN, has_active BOOLEAN,
    key TEXT, parent_key TEXT, existing_id UUID, existing_parent_key TEXT, existing_active BOOLEAN,
    has_children BOOLEAN, depth INT, error TEXT
  ) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS _cc_tree (key TEXT PRIMARY KEY, parent_key TEXT, is_active BOOLEAN) ON COMMIT DROP;
  TRUNCATE _cc_import, _cc_tree;

  INSERT INTO _cc_import (row_number, code, name, parent_code, is_active, active_ok, has_parent, has_active, key, parent_key)
  SELECT (x->>'row_number')::INT,
         NULLIF(btrim(COALESCE(x->>'code', '')), ''),
         NULLIF(btrim(COALESCE(x->>'name', '')), ''),
         NULLIF(btrim(COALESCE(x->>'parent_code', '')), ''),
         COALESCE((x->>'is_active')::BOOLEAN, TRUE),
         x->'is_active' IS NULL OR jsonb_typeof(x->'is_active') <> 'null',
         x ? 'parent_code', x ? 'is_active',
         lower(NULLIF(btrim(COALESCE(x->>'code', '')), '')),
         lower(NULLIF(btrim(COALESCE(x->>'parent_code', '')), ''))
    FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb)) x;

  UPDATE _cc_import i SET existing_id = c.id, existing_active = c.is_active,
         existing_parent_key = (SELECT lower(p.code) FROM public.cost_codes p WHERE p.id = c.parent_id),
         has_children = EXISTS (SELECT 1 FROM public.cost_codes k WHERE k.parent_id = c.id AND k.deleted_at IS NULL)
    FROM public.cost_codes c
   WHERE c.organization_id = p_organization_id AND c.deleted_at IS NULL AND lower(btrim(c.code)) = i.key;

  -- A column the file does not have leaves that value of an existing code alone.
  UPDATE _cc_import SET parent_key = existing_parent_key WHERE existing_id IS NOT NULL AND NOT has_parent;
  UPDATE _cc_import SET is_active = existing_active WHERE existing_id IS NOT NULL AND NOT has_active;

  -- Row-level errors, first one wins.
  UPDATE _cc_import SET error = 'Code is required' WHERE key IS NULL;
  UPDATE _cc_import SET error = 'Name is required' WHERE error IS NULL AND name IS NULL;
  UPDATE _cc_import SET error = 'Code is longer than 30 characters' WHERE error IS NULL AND length(code) > 30;
  UPDATE _cc_import SET error = 'Name is longer than 200 characters' WHERE error IS NULL AND length(name) > 200;
  UPDATE _cc_import SET error = 'Active must be yes or no' WHERE error IS NULL AND NOT active_ok;
  UPDATE _cc_import i SET error = 'This code appears more than once in the file'
   WHERE i.error IS NULL AND (SELECT count(*) FROM _cc_import j WHERE j.key = i.key) > 1;

  -- The tree after the import: existing live codes, overridden by the file.
  INSERT INTO _cc_tree (key, parent_key, is_active)
  SELECT lower(btrim(c.code)), (SELECT lower(btrim(p.code)) FROM public.cost_codes p WHERE p.id = c.parent_id), c.is_active
    FROM public.cost_codes c WHERE c.organization_id = p_organization_id AND c.deleted_at IS NULL;
  INSERT INTO _cc_tree (key, parent_key, is_active)
  SELECT i.key, i.parent_key, i.is_active FROM _cc_import i
   WHERE i.key IS NOT NULL AND (SELECT count(*) FROM _cc_import j WHERE j.key = i.key) = 1
  ON CONFLICT (key) DO UPDATE SET parent_key = EXCLUDED.parent_key, is_active = EXCLUDED.is_active;

  UPDATE _cc_import i SET error = 'Parent code not found'
   WHERE i.error IS NULL AND i.parent_key IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM _cc_tree t WHERE t.key = i.parent_key);

  -- Depth from the roots down; a code the walk never reaches sits in a loop.
  WITH RECURSIVE walk AS (
    SELECT t.key, 1 AS depth FROM _cc_tree t WHERE t.parent_key IS NULL
    UNION ALL
    SELECT t.key, w.depth + 1 FROM _cc_tree t JOIN walk w ON t.parent_key = w.key WHERE w.depth < 50
  )
  UPDATE _cc_import i SET depth = w.depth FROM walk w WHERE w.key = i.key;
  UPDATE _cc_import SET error = 'This would create a loop' WHERE error IS NULL AND depth IS NULL;
  UPDATE _cc_import SET error = 'Deeper than 6 levels' WHERE error IS NULL AND depth > 6;
  UPDATE _cc_import SET error = 'Has sub-codes: its parent cannot change'
   WHERE error IS NULL AND existing_id IS NOT NULL AND has_children
     AND parent_key IS DISTINCT FROM existing_parent_key;
  UPDATE _cc_import i SET error = 'Its parent is turned off'
   WHERE i.error IS NULL AND i.is_active AND i.parent_key IS NOT NULL
     AND EXISTS (SELECT 1 FROM _cc_tree t WHERE t.key = i.parent_key AND NOT t.is_active);
  UPDATE _cc_import i SET error = 'Has active sub-codes: it cannot be turned off'
   WHERE i.error IS NULL AND NOT i.is_active
     AND EXISTS (SELECT 1 FROM _cc_tree t WHERE t.parent_key = i.key AND t.is_active);

  IF NOT COALESCE(p_dry_run, TRUE) AND NOT EXISTS (SELECT 1 FROM _cc_import WHERE error IS NOT NULL) THEN
    -- Parents first; codes being turned off keep their current state until the
    -- second pass, which turns them off from the deepest level up.
    FOR r IN SELECT * FROM _cc_import ORDER BY depth, row_number LOOP
      SELECT c.id INTO v_id FROM public.cost_codes c
       WHERE c.organization_id = p_organization_id AND c.deleted_at IS NULL AND lower(btrim(c.code)) = r.parent_key;
      IF r.existing_id IS NULL THEN
        INSERT INTO public.cost_codes (organization_id, code, name, parent_id, is_active)
        VALUES (p_organization_id, r.code, r.name, CASE WHEN r.parent_key IS NULL THEN NULL ELSE v_id END, r.is_active);
      ELSE
        UPDATE public.cost_codes
           SET name = r.name, parent_id = CASE WHEN r.parent_key IS NULL THEN NULL ELSE v_id END,
               is_active = CASE WHEN r.is_active THEN TRUE ELSE is_active END
         WHERE id = r.existing_id;
      END IF;
    END LOOP;
    FOR r IN SELECT * FROM _cc_import WHERE existing_id IS NOT NULL AND NOT is_active AND existing_active
              ORDER BY depth DESC LOOP
      UPDATE public.cost_codes SET is_active = FALSE WHERE id = r.existing_id;
    END LOOP;
  END IF;

  RETURN (
    SELECT jsonb_build_object(
      'rows', COALESCE(jsonb_agg(jsonb_build_object(
                'row_number', i.row_number, 'code', i.code, 'name', i.name,
                'action', CASE WHEN i.error IS NOT NULL THEN 'error' WHEN i.existing_id IS NULL THEN 'add' ELSE 'update' END,
                'error', i.error) ORDER BY i.row_number), '[]'::jsonb),
      'added', count(*) FILTER (WHERE i.error IS NULL AND i.existing_id IS NULL),
      'updated', count(*) FILTER (WHERE i.error IS NULL AND i.existing_id IS NOT NULL),
      'errors', count(*) FILTER (WHERE i.error IS NOT NULL))
      FROM _cc_import i);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DROP FUNCTION public.fn_cost_code_rows(UUID);
DROP FUNCTION public.fn_cost_type_rows(UUID);
DROP FUNCTION public.fn_wbs_rows(UUID, UUID);

-- Live company codes in tree order (each parent, then its children by code), as one JSON array.
CREATE FUNCTION public.fn_cost_code_rows(p_organization_id UUID)
RETURNS JSONB AS $$
  WITH RECURSIVE tree AS (
    SELECT c.id, ARRAY[lower(c.code)::TEXT] AS path
      FROM public.cost_codes c
     WHERE c.organization_id = p_organization_id AND c.deleted_at IS NULL AND c.parent_id IS NULL
    UNION ALL
    SELECT c.id, t.path || lower(c.code)::TEXT
      FROM public.cost_codes c JOIN tree t ON c.parent_id = t.id
     WHERE c.deleted_at IS NULL
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', c.id, 'code', c.code, 'name', c.name, 'parent_id', c.parent_id, 'level', c.level,
           'is_active', c.is_active, 'in_use', public.fn_cost_code_in_use(c.id)) ORDER BY t.path), '[]'::jsonb)
    FROM tree t JOIN public.cost_codes c ON c.id = t.id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE FUNCTION public.fn_cost_type_rows(p_organization_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', t.id, 'code', t.code, 'name', t.name, 'sort_order', t.sort_order, 'is_active', t.is_active,
           'in_use', public.fn_cost_type_in_use(t.id)) ORDER BY t.sort_order, lower(t.name)), '[]'::jsonb)
    FROM public.cost_types t
   WHERE t.organization_id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- A project's live work breakdown in tree order (each item, then its sub-items by position).
CREATE FUNCTION public.fn_wbs_rows(p_organization_id UUID, p_project_id UUID)
RETURNS JSONB AS $$
  WITH RECURSIVE tree AS (
    SELECT w.id, ARRAY[w.position] AS path
      FROM public.project_wbs_items w
     WHERE w.organization_id = p_organization_id AND w.project_id = p_project_id
       AND w.deleted_at IS NULL AND w.parent_id IS NULL
    UNION ALL
    SELECT w.id, t.path || w.position
      FROM public.project_wbs_items w JOIN tree t ON w.parent_id = t.id
     WHERE w.deleted_at IS NULL
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', w.id, 'code', w.code, 'name', w.name, 'parent_id', w.parent_id, 'level', w.level,
           'position', w.position, 'is_active', w.is_active, 'in_use', public.fn_wbs_item_in_use(w.id))
           ORDER BY t.path, lower(w.name)), '[]'::jsonb)
    FROM tree t JOIN public.project_wbs_items w ON w.id = t.id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_import_cost_codes(UUID, JSONB, BOOLEAN, UUID), public.fn_cost_code_rows(UUID),
  public.fn_cost_type_rows(UUID), public.fn_wbs_rows(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_import_cost_codes(UUID, JSONB, BOOLEAN, UUID), public.fn_cost_code_rows(UUID),
  public.fn_cost_type_rows(UUID), public.fn_wbs_rows(UUID, UUID) TO service_role;

COMMIT;
