BEGIN;

-- One numbering scheme for every organization. Formats are no longer
-- configurable per organization: the prefix and digit width of each document
-- type come only from the platform catalog (document_counter_types), e.g.
-- CON-0001, CO-001, ADD-001. Sequences stay per organization and scope, and
-- existing numbers are unchanged.

CREATE OR REPLACE FUNCTION public.fn_format_document_number(p_organization_id UUID, p_counter_key TEXT, p_value BIGINT)
RETURNS TEXT AS $$
DECLARE
  v_prefix  TEXT;
  v_padding INTEGER;
BEGIN
  -- p_organization_id is kept so callers do not change if formats ever vary again.
  SELECT default_prefix, default_padding INTO v_prefix, v_padding
    FROM public.document_counter_types
   WHERE key = p_counter_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown counter key: %', p_counter_key USING ERRCODE = 'PT422';
  END IF;
  RETURN v_prefix || '-' || lpad(p_value::text, GREATEST(v_padding, length(p_value::text)), '0');
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

DROP FUNCTION IF EXISTS public.fn_numbering_formats(UUID);
DROP TABLE IF EXISTS public.organization_numbering_formats;

COMMENT ON TABLE public.document_counter_types IS 'The numbering scheme for all organizations: one row per numbered document type with its prefix and minimum digit width, and the scope a sequence restarts within. in_use = a module already generates these numbers.';

COMMIT;
