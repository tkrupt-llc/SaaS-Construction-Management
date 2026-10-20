BEGIN;

-- Per-tenant numbering by counter key (plan Task 1.3, feature #7).
--
-- Replaces the per-document columns added in 20261019 with three generic parts:
--   document_counter_types         platform catalog: one row per counter key, with defaults
--   organization_numbering_formats an organization's prefix/padding override for a key
--   document_counters              concurrency-safe sequences per (organization, key, scope)
-- A new document type (PO, invoice, ...) is one catalog row, not a migration of columns
-- and triggers. Existing prefixes, paddings and sequences are carried over unchanged.

CREATE TABLE public.document_counter_types (
  key              VARCHAR(40)  PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  label            VARCHAR(80)  NOT NULL,
  description      VARCHAR(200) NOT NULL,
  scope            VARCHAR(20)  NOT NULL CHECK (scope IN ('organization', 'contract', 'bid_package')),
  default_prefix   VARCHAR(16)  NOT NULL CHECK (default_prefix ~ '^[A-Z0-9]+(-[A-Z0-9]+)*$'),
  default_padding  SMALLINT     NOT NULL CHECK (default_padding BETWEEN 1 AND 12),
  in_use           BOOLEAN      NOT NULL DEFAULT FALSE,
  sort_order       SMALLINT     NOT NULL DEFAULT 0
);
COMMENT ON TABLE public.document_counter_types IS 'Platform catalog of numbered document types. scope says what a sequence restarts within: the whole organization, one contract, or one bid package. in_use = a module already generates these numbers.';

INSERT INTO public.document_counter_types (key, label, description, scope, default_prefix, default_padding, in_use, sort_order) VALUES
  ('contract',       'Contracts',       'Sequential across the organization',  'organization', 'CON', 4, TRUE,  10),
  ('change_order',   'Change orders',   'Sequential within each contract',     'contract',     'CO',  3, TRUE,  20),
  ('addendum',       'Addenda',         'Sequential within each bid package',  'bid_package',  'ADD', 3, TRUE,  30),
  ('purchase_order', 'Purchase orders', 'Sequential across the organization',  'organization', 'PO',  4, FALSE, 40),
  ('invoice',        'Invoices',        'Internal reference, sequential across the organization', 'organization', 'INV', 5, FALSE, 50);

CREATE TABLE public.organization_numbering_formats (
  organization_id  UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  counter_key      VARCHAR(40)  NOT NULL REFERENCES public.document_counter_types(key) ON DELETE RESTRICT,
  prefix           VARCHAR(16)  NOT NULL CHECK (prefix ~ '^[A-Z0-9]+(-[A-Z0-9]+)*$'),
  padding          SMALLINT     NOT NULL CHECK (padding BETWEEN 1 AND 12),
  updated_by       UUID         REFERENCES public.users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, counter_key)
);
COMMENT ON TABLE public.organization_numbering_formats IS 'An organization''s prefix and minimum digit width per counter key. No row = catalog default. Changes affect future numbers only.';
CREATE TRIGGER trg_numbering_formats_updated_at
  BEFORE UPDATE ON public.organization_numbering_formats
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();
CREATE TRIGGER trg_00_numbering_formats_freeze_organization
  BEFORE UPDATE OF organization_id ON public.organization_numbering_formats
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();

-- scope_id is the organization itself for organization-wide keys, otherwise the
-- contract or bid package id, so the primary key never needs a NULL.
CREATE TABLE public.document_counters (
  organization_id  UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  counter_key      VARCHAR(40)  NOT NULL REFERENCES public.document_counter_types(key) ON DELETE RESTRICT,
  scope_id         UUID         NOT NULL,
  next_value       BIGINT       NOT NULL DEFAULT 1 CHECK (next_value >= 1),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, counter_key, scope_id)
);
COMMENT ON TABLE public.document_counters IS 'Monotonic sequences per organization, counter key and scope. Written only by fn_next_document_number; never reset.';

-- Carry existing settings and sequences over.
INSERT INTO public.organization_numbering_formats (organization_id, counter_key, prefix, padding, updated_by)
SELECT s.organization_id, v.key, v.prefix, v.padding, s.updated_by
  FROM public.organization_settings s
 CROSS JOIN LATERAL (VALUES
   ('contract',     s.contract_number_prefix,     s.contract_number_padding),
   ('change_order', s.change_order_number_prefix, s.change_order_number_padding),
   ('addendum',     s.addendum_number_prefix,     s.addendum_number_padding)
 ) AS v(key, prefix, padding)
  JOIN public.document_counter_types t ON t.key = v.key
 WHERE v.prefix <> t.default_prefix OR v.padding <> t.default_padding;

INSERT INTO public.document_counters (organization_id, counter_key, scope_id, next_value)
SELECT organization_id, 'contract', organization_id, next_contract_number
  FROM public.organization_counters;

INSERT INTO public.document_counters (organization_id, counter_key, scope_id, next_value)
SELECT organization_id, 'change_order', contract_id, MAX(change_number) + 1
  FROM public.change_orders GROUP BY organization_id, contract_id;

INSERT INTO public.document_counters (organization_id, counter_key, scope_id, next_value)
SELECT organization_id, 'addendum', bid_package_id, MAX(addendum_sequence) + 1
  FROM public.bid_package_addenda GROUP BY organization_id, bid_package_id;

ALTER TABLE public.organization_settings
  DROP COLUMN contract_number_prefix,
  DROP COLUMN contract_number_padding,
  DROP COLUMN change_order_number_prefix,
  DROP COLUMN change_order_number_padding,
  DROP COLUMN addendum_number_prefix,
  DROP COLUMN addendum_number_padding;

COMMENT ON TABLE public.organization_counters IS 'Superseded by document_counters (contract numbers moved there in 20261020). Kept only so existing rows and triggers stay valid.';

-- Concurrency-safe next value. The upsert takes a row lock, so two concurrent
-- callers for the same key and scope always receive different numbers.
CREATE OR REPLACE FUNCTION public.fn_next_document_number(p_organization_id UUID, p_counter_key TEXT, p_scope_id UUID)
RETURNS BIGINT AS $$
DECLARE
  v_n BIGINT;
BEGIN
  IF p_organization_id IS NULL OR p_scope_id IS NULL THEN
    RAISE EXCEPTION 'An organization and a scope are required' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.document_counters (organization_id, counter_key, scope_id, next_value)
  VALUES (p_organization_id, p_counter_key, p_scope_id, 2)
  ON CONFLICT (organization_id, counter_key, scope_id) DO UPDATE
     SET next_value = public.document_counters.next_value + 1,
         updated_at = NOW()
  RETURNING next_value - 1 INTO v_n;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- PREFIX-000123 from the organization's format, or the catalog default.
-- Values longer than the padding are never truncated.
CREATE OR REPLACE FUNCTION public.fn_format_document_number(p_organization_id UUID, p_counter_key TEXT, p_value BIGINT)
RETURNS TEXT AS $$
DECLARE
  v_prefix  TEXT;
  v_padding INTEGER;
BEGIN
  SELECT COALESCE(f.prefix, t.default_prefix), COALESCE(f.padding, t.default_padding)
    INTO v_prefix, v_padding
    FROM public.document_counter_types t
    LEFT JOIN public.organization_numbering_formats f
      ON f.counter_key = t.key AND f.organization_id = p_organization_id
   WHERE t.key = p_counter_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown counter key: %', p_counter_key USING ERRCODE = 'PT422';
  END IF;
  RETURN v_prefix || '-' || lpad(p_value::text, GREATEST(v_padding, length(p_value::text)), '0');
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Effective format for every counter key, for the settings screen.
CREATE OR REPLACE FUNCTION public.fn_numbering_formats(p_organization_id UUID)
RETURNS TABLE (counter_key TEXT, label TEXT, description TEXT, scope TEXT, in_use BOOLEAN, prefix TEXT, padding INTEGER) AS $$
  SELECT t.key::text, t.label::text, t.description::text, t.scope::text, t.in_use,
         COALESCE(f.prefix, t.default_prefix)::text, COALESCE(f.padding, t.default_padding)::integer
    FROM public.document_counter_types t
    LEFT JOIN public.organization_numbering_formats f
      ON f.counter_key = t.key AND f.organization_id = p_organization_id
   ORDER BY t.sort_order, t.key;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Document triggers now share the generic functions.
CREATE OR REPLACE FUNCTION public.fn_assign_contract_number()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.contract_number IS NOT NULL AND btrim(NEW.contract_number) <> '' THEN
    RETURN NEW;
  END IF;
  NEW.contract_number := public.fn_format_document_number(
    NEW.organization_id, 'contract',
    public.fn_next_document_number(NEW.organization_id, 'contract', NEW.organization_id));
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The counter is authoritative for change_number; any caller-supplied value is replaced.
CREATE OR REPLACE FUNCTION public.fn_assign_change_order_code()
RETURNS TRIGGER AS $$
BEGIN
  NEW.change_number := public.fn_next_document_number(NEW.organization_id, 'change_order', NEW.contract_id);
  NEW.change_order_code := public.fn_format_document_number(NEW.organization_id, 'change_order', NEW.change_number);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_assign_addendum_number()
RETURNS TRIGGER AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.bid_packages
                  WHERE id = NEW.bid_package_id AND organization_id = NEW.organization_id) THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  NEW.addendum_sequence := public.fn_next_document_number(NEW.organization_id, 'addendum', NEW.bid_package_id);
  NEW.addendum_number := public.fn_format_document_number(NEW.organization_id, 'addendum', NEW.addendum_sequence);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Currency (feature #1/#12): every money column is in the organization currency,
-- so it cannot change once financial records exist.
CREATE OR REPLACE FUNCTION public.fn_guard_currency_change()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.currency IS DISTINCT FROM OLD.currency AND (
       EXISTS (SELECT 1 FROM public.contracts            WHERE organization_id = NEW.organization_id)
    OR EXISTS (SELECT 1 FROM public.bid_submissions      WHERE organization_id = NEW.organization_id)
    OR EXISTS (SELECT 1 FROM public.invoices             WHERE organization_id = NEW.organization_id)
    OR EXISTS (SELECT 1 FROM public.payments             WHERE organization_id = NEW.organization_id)
    OR EXISTS (SELECT 1 FROM public.budgets              WHERE organization_id = NEW.organization_id)
    OR EXISTS (SELECT 1 FROM public.funding_sources      WHERE organization_id = NEW.organization_id)
    OR EXISTS (SELECT 1 FROM public.project_cash_entries WHERE organization_id = NEW.organization_id)
  ) THEN
    RAISE EXCEPTION 'Currency cannot change after financial records exist' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_01_settings_currency_guard
  BEFORE UPDATE OF currency ON public.organization_settings
  FOR EACH ROW EXECUTE FUNCTION public.fn_guard_currency_change();

-- Access: clients read the catalog and their own formats; only the backend writes.
ALTER TABLE public.document_counter_types ENABLE ROW LEVEL SECURITY;
CREATE POLICY catalog_read ON public.document_counter_types FOR SELECT TO authenticated USING (TRUE);
ALTER TABLE public.organization_numbering_formats ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.organization_numbering_formats
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
ALTER TABLE public.document_counters ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.document_counter_types, public.organization_numbering_formats, public.document_counters
  FROM anon, authenticated;
GRANT SELECT ON public.document_counter_types, public.organization_numbering_formats TO authenticated;
GRANT SELECT ON public.document_counter_types TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.organization_numbering_formats TO service_role;
GRANT SELECT ON public.document_counters TO service_role;

REVOKE ALL ON FUNCTION public.fn_next_document_number(UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_format_document_number(UUID, TEXT, BIGINT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_numbering_formats(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_next_document_number(UUID, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_format_document_number(UUID, TEXT, BIGINT) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_numbering_formats(UUID) TO service_role;

COMMIT;
