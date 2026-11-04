BEGIN;

-- Cost codes, Task 7.2: a project's live work breakdown in tree order (each
-- item, then its sub-items by position), with "in use" from fn_wbs_item_in_use.
CREATE OR REPLACE FUNCTION public.fn_wbs_rows(p_organization_id UUID, p_project_id UUID)
RETURNS TABLE (id UUID, code TEXT, name TEXT, parent_id UUID, level SMALLINT, "position" INTEGER,
               is_active BOOLEAN, in_use BOOLEAN) AS $$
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
  SELECT w.id, w.code::TEXT, w.name::TEXT, w.parent_id, w.level, w.position, w.is_active,
         public.fn_wbs_item_in_use(w.id)
    FROM tree t JOIN public.project_wbs_items w ON w.id = t.id
   ORDER BY t.path, lower(w.name);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_wbs_rows(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_wbs_rows(UUID, UUID) TO service_role;

COMMIT;
