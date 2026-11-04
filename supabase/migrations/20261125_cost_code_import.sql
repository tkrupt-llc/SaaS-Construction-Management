BEGIN;

-- Cost codes, Task 7.2 (import): one function validates a whole file of cost
-- codes and, unless it is a dry run (the preview), applies it all or not at all.
-- Rows are matched to existing codes by code (trimmed, case-insensitive): a
-- match updates the name, parent and active flag; no match adds a code. The
-- import never deletes.
--
-- p_rows: [{row_number, code, name, parent_code, is_active}], is_active true,
-- false, or null for a value the file reader did not understand.
CREATE OR REPLACE FUNCTION public.fn_import_cost_codes(
  p_organization_id UUID, p_rows JSONB, p_dry_run BOOLEAN, p_actor UUID)
RETURNS TABLE (row_number INT, code TEXT, name TEXT, action TEXT, error TEXT) AS $$
#variable_conflict use_column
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
    key TEXT, parent_key TEXT, existing_id UUID, existing_parent_key TEXT, existing_active BOOLEAN,
    has_children BOOLEAN, depth INT, error TEXT
  ) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS _cc_tree (key TEXT PRIMARY KEY, parent_key TEXT, is_active BOOLEAN) ON COMMIT DROP;
  TRUNCATE _cc_import, _cc_tree;

  INSERT INTO _cc_import (row_number, code, name, parent_code, is_active, active_ok, key, parent_key)
  SELECT (x->>'row_number')::INT,
         NULLIF(btrim(COALESCE(x->>'code', '')), ''),
         NULLIF(btrim(COALESCE(x->>'name', '')), ''),
         NULLIF(btrim(COALESCE(x->>'parent_code', '')), ''),
         COALESCE((x->>'is_active')::BOOLEAN, TRUE),
         x->'is_active' IS NULL OR jsonb_typeof(x->'is_active') <> 'null',
         lower(NULLIF(btrim(COALESCE(x->>'code', '')), '')),
         lower(NULLIF(btrim(COALESCE(x->>'parent_code', '')), ''))
    FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb)) x;

  UPDATE _cc_import i SET existing_id = c.id, existing_active = c.is_active,
         existing_parent_key = (SELECT lower(p.code) FROM public.cost_codes p WHERE p.id = c.parent_id),
         has_children = EXISTS (SELECT 1 FROM public.cost_codes k WHERE k.parent_id = c.id AND k.deleted_at IS NULL)
    FROM public.cost_codes c
   WHERE c.organization_id = p_organization_id AND c.deleted_at IS NULL AND lower(btrim(c.code)) = i.key;

  -- Row-level errors, first one wins.
  UPDATE _cc_import SET error = 'Code is required' WHERE key IS NULL;
  UPDATE _cc_import SET error = 'Name is required' WHERE error IS NULL AND name IS NULL;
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

  RETURN QUERY
    SELECT i.row_number, i.code, i.name,
           CASE WHEN i.error IS NOT NULL THEN 'error' WHEN i.existing_id IS NULL THEN 'add' ELSE 'update' END,
           i.error
      FROM _cc_import i ORDER BY i.row_number;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_import_cost_codes(UUID, JSONB, BOOLEAN, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_import_cost_codes(UUID, JSONB, BOOLEAN, UUID) TO service_role;

COMMIT;
