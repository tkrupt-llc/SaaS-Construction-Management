BEGIN;

-- Cost codes, Task 7.2: the lists the API shows, with "in use" answered once per
-- list through the fn_*_in_use functions (which later tasks extend).

-- Live company codes in tree order: each parent, then its children by code.
CREATE OR REPLACE FUNCTION public.fn_cost_code_rows(p_organization_id UUID)
RETURNS TABLE (id UUID, code TEXT, name TEXT, parent_id UUID, level SMALLINT, is_active BOOLEAN, in_use BOOLEAN) AS $$
  WITH RECURSIVE tree AS (
    SELECT c.id, ARRAY[lower(c.code)::TEXT] AS path
      FROM public.cost_codes c
     WHERE c.organization_id = p_organization_id AND c.deleted_at IS NULL AND c.parent_id IS NULL
    UNION ALL
    SELECT c.id, t.path || lower(c.code)::TEXT
      FROM public.cost_codes c JOIN tree t ON c.parent_id = t.id
     WHERE c.deleted_at IS NULL
  )
  SELECT c.id, c.code::TEXT, c.name::TEXT, c.parent_id, c.level, c.is_active, public.fn_cost_code_in_use(c.id)
    FROM tree t JOIN public.cost_codes c ON c.id = t.id
   ORDER BY t.path;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_cost_type_rows(p_organization_id UUID)
RETURNS TABLE (id UUID, code TEXT, name TEXT, sort_order INTEGER, is_active BOOLEAN, in_use BOOLEAN) AS $$
  SELECT t.id, t.code::TEXT, t.name::TEXT, t.sort_order, t.is_active, public.fn_cost_type_in_use(t.id)
    FROM public.cost_types t
   WHERE t.organization_id = p_organization_id
   ORDER BY t.sort_order, lower(t.name);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_cost_code_rows(UUID), public.fn_cost_type_rows(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_cost_code_rows(UUID), public.fn_cost_type_rows(UUID) TO service_role;

COMMIT;
