BEGIN;

-- Organization admins configure prefixes and minimum digit widths. Sequences
-- are monotonic and never reset; changing a prefix affects future records only.
ALTER TABLE public.organization_settings
  ADD COLUMN contract_number_prefix VARCHAR(16) NOT NULL DEFAULT 'CON'
    CHECK (contract_number_prefix ~ '^[A-Z0-9]+(-[A-Z0-9]+)*$'),
  ADD COLUMN contract_number_padding SMALLINT NOT NULL DEFAULT 4
    CHECK (contract_number_padding BETWEEN 1 AND 12),
  ADD COLUMN change_order_number_prefix VARCHAR(16) NOT NULL DEFAULT 'CO'
    CHECK (change_order_number_prefix ~ '^[A-Z0-9]+(-[A-Z0-9]+)*$'),
  ADD COLUMN change_order_number_padding SMALLINT NOT NULL DEFAULT 3
    CHECK (change_order_number_padding BETWEEN 1 AND 12),
  ADD COLUMN addendum_number_prefix VARCHAR(16) NOT NULL DEFAULT 'ADD'
    CHECK (addendum_number_prefix ~ '^[A-Z0-9]+(-[A-Z0-9]+)*$'),
  ADD COLUMN addendum_number_padding SMALLINT NOT NULL DEFAULT 3
    CHECK (addendum_number_padding BETWEEN 1 AND 12);

COMMENT ON COLUMN public.organization_settings.contract_number_prefix IS 'Prefix used for newly generated organization-wide contract numbers.';
COMMENT ON COLUMN public.organization_settings.contract_number_padding IS 'Minimum digit width for newly generated contract numbers; values are never truncated.';
COMMENT ON COLUMN public.organization_settings.change_order_number_prefix IS 'Prefix used for newly generated change-order numbers.';
COMMENT ON COLUMN public.organization_settings.change_order_number_padding IS 'Minimum digit width for newly generated change-order numbers; values are never truncated.';
COMMENT ON COLUMN public.organization_settings.addendum_number_prefix IS 'Prefix used for newly generated bid-package addendum numbers.';
COMMENT ON COLUMN public.organization_settings.addendum_number_padding IS 'Minimum digit width for newly generated addendum numbers; values are never truncated.';

-- Replace the hard-coded contract prefix while preserving the existing atomic,
-- organization-scoped counter and any explicitly supplied historical number.
CREATE OR REPLACE FUNCTION public.fn_assign_contract_number()
RETURNS TRIGGER AS $$
DECLARE
  v_n BIGINT;
  v_prefix TEXT;
  v_padding INTEGER;
BEGIN
  IF NEW.contract_number IS NOT NULL AND btrim(NEW.contract_number) <> '' THEN
    RETURN NEW;
  END IF;

  SELECT contract_number_prefix, contract_number_padding
    INTO v_prefix, v_padding
    FROM public.organization_settings
   WHERE organization_id = NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Organization numbering settings not found' USING ERRCODE = 'PT404';
  END IF;

  INSERT INTO public.organization_counters (organization_id, next_contract_number)
  VALUES (NEW.organization_id, 2)
  ON CONFLICT (organization_id) DO UPDATE
     SET next_contract_number = public.organization_counters.next_contract_number + 1,
         updated_at = NOW()
  RETURNING next_contract_number - 1 INTO v_n;

  NEW.contract_number := v_prefix || '-' || lpad(v_n::text, GREATEST(v_padding, length(v_n::text)), '0');
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_guard_contract_number_immutable()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.contract_number IS DISTINCT FROM OLD.contract_number THEN
    RAISE EXCEPTION 'A contract number cannot be changed' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER trg_02_contract_number_immutable
  BEFORE UPDATE OF contract_number ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.fn_guard_contract_number_immutable();

-- Existing change orders keep their numeric sequence; this code is an
-- immutable display identifier generated from that sequence and org settings.
ALTER TABLE public.change_orders ADD COLUMN change_order_code VARCHAR(50);
UPDATE public.change_orders co
   SET change_order_code = s.change_order_number_prefix || '-' ||
       lpad(co.change_number::text,
            GREATEST(s.change_order_number_padding, length(co.change_number::text)), '0')
  FROM public.organization_settings s
 WHERE s.organization_id = co.organization_id;
ALTER TABLE public.change_orders ALTER COLUMN change_order_code SET NOT NULL;
ALTER TABLE public.change_orders
  ADD CONSTRAINT uq_change_orders_contract_code UNIQUE (contract_id, change_order_code);

CREATE OR REPLACE FUNCTION public.fn_assign_change_order_code()
RETURNS TRIGGER AS $$
DECLARE
  v_prefix TEXT;
  v_padding INTEGER;
BEGIN
  SELECT change_order_number_prefix, change_order_number_padding
    INTO v_prefix, v_padding
    FROM public.organization_settings
   WHERE organization_id = NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Organization numbering settings not found' USING ERRCODE = 'PT404';
  END IF;

  NEW.change_order_code := v_prefix || '-' ||
    lpad(NEW.change_number::text, GREATEST(v_padding, length(NEW.change_number::text)), '0');
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_change_orders_assign_code
  BEFORE INSERT ON public.change_orders
  FOR EACH ROW EXECUTE FUNCTION public.fn_assign_change_order_code();

CREATE OR REPLACE FUNCTION public.fn_change_order_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.contract_id            IS DISTINCT FROM OLD.contract_id
     OR NEW.change_number       IS DISTINCT FROM OLD.change_number
     OR NEW.change_order_code   IS DISTINCT FROM OLD.change_order_code
     OR NEW.amount_change       IS DISTINCT FROM OLD.amount_change
     OR NEW.schedule_change_days IS DISTINCT FROM OLD.schedule_change_days
     OR NEW.requested_by        IS DISTINCT FROM OLD.requested_by THEN
    RAISE EXCEPTION 'A change order cannot be edited: cancel it and raise a new one' USING ERRCODE = 'PT409';
  END IF;
  IF OLD.status <> 'submitted' AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'A % change order is final', OLD.status USING ERRCODE = 'PT409';
  END IF;
  IF NEW.status = 'approved' AND OLD.status <> 'approved'
     AND COALESCE(current_setting('app.change_order_apply', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Change orders are approved through fn_decide_change_order' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- An addendum is numbered within its bid package. The package row is locked
-- while assigning the next sequence, so concurrent inserts cannot collide.
CREATE TABLE public.bid_package_addenda (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  bid_package_id     UUID NOT NULL REFERENCES public.bid_packages(id) ON DELETE RESTRICT,
  addendum_sequence  INTEGER NOT NULL CHECK (addendum_sequence > 0),
  addendum_number    VARCHAR(50) NOT NULL,
  title              VARCHAR(200) NOT NULL CHECK (btrim(title) <> ''),
  description        TEXT,
  issued_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  issued_by          UUID NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_addenda_package_sequence UNIQUE (bid_package_id, addendum_sequence),
  CONSTRAINT uq_addenda_package_number UNIQUE (bid_package_id, addendum_number)
);
CREATE INDEX idx_bid_package_addenda_org ON public.bid_package_addenda (organization_id, bid_package_id);

COMMENT ON TABLE public.bid_package_addenda IS 'Issued bid-package addenda. Numbers are sequential within a package and remain immutable after creation.';

CREATE OR REPLACE FUNCTION public.fn_assign_addendum_number()
RETURNS TRIGGER AS $$
DECLARE
  v_next INTEGER;
  v_prefix TEXT;
  v_padding INTEGER;
BEGIN
  PERFORM 1 FROM public.bid_packages
   WHERE id = NEW.bid_package_id AND organization_id = NEW.organization_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;

  SELECT COALESCE(MAX(addendum_sequence), 0) + 1 INTO v_next
    FROM public.bid_package_addenda WHERE bid_package_id = NEW.bid_package_id;
  SELECT addendum_number_prefix, addendum_number_padding
    INTO v_prefix, v_padding
    FROM public.organization_settings WHERE organization_id = NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Organization numbering settings not found' USING ERRCODE = 'PT404';
  END IF;

  NEW.addendum_sequence := v_next;
  NEW.addendum_number := v_prefix || '-' ||
    lpad(v_next::text, GREATEST(v_padding, length(v_next::text)), '0');
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_addenda_inherit_organization
  BEFORE INSERT OR UPDATE OF organization_id, bid_package_id ON public.bid_package_addenda
  FOR EACH ROW EXECUTE FUNCTION public.fn_inherit_organization('bid_packages', 'bid_package_id');
CREATE TRIGGER trg_00_addenda_freeze_organization
  BEFORE UPDATE OF organization_id ON public.bid_package_addenda
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_02_addenda_assign_number
  BEFORE INSERT ON public.bid_package_addenda
  FOR EACH ROW EXECUTE FUNCTION public.fn_assign_addendum_number();
CREATE TRIGGER trg_03_addenda_member_issued_by
  BEFORE INSERT OR UPDATE OF issued_by ON public.bid_package_addenda
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('issued_by');
CREATE TRIGGER trg_addenda_updated_at
  BEFORE UPDATE ON public.bid_package_addenda
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();

CREATE OR REPLACE FUNCTION public.fn_guard_addendum_identity()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.bid_package_id IS DISTINCT FROM OLD.bid_package_id
     OR NEW.addendum_sequence IS DISTINCT FROM OLD.addendum_sequence
     OR NEW.addendum_number IS DISTINCT FROM OLD.addendum_number
     OR NEW.issued_by IS DISTINCT FROM OLD.issued_by THEN
    RAISE EXCEPTION 'An addendum number and package cannot be changed' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER trg_02_addenda_identity_immutable
  BEFORE UPDATE ON public.bid_package_addenda
  FOR EACH ROW EXECUTE FUNCTION public.fn_guard_addendum_identity();

ALTER TABLE public.bid_package_addenda ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.bid_package_addenda
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
GRANT SELECT ON public.bid_package_addenda TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.bid_package_addenda TO service_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.bid_package_addenda FROM authenticated, anon;
REVOKE ALL ON public.bid_package_addenda FROM anon;
REVOKE DELETE, TRUNCATE ON public.bid_package_addenda FROM service_role;

CREATE OR REPLACE FUNCTION public.fn_create_bid_package_addendum(
  p_organization_id UUID,
  p_bid_package_id UUID,
  p_title TEXT,
  p_description TEXT,
  p_issued_by UUID
)
RETURNS SETOF public.bid_package_addenda AS $$
DECLARE
  v_result public.bid_package_addenda;
BEGIN
  PERFORM public.fn_assert_in_org('bid_packages', p_bid_package_id, p_organization_id);
  IF NOT EXISTS (
    SELECT 1 FROM public.memberships
     WHERE organization_id = p_organization_id AND user_id = p_issued_by AND is_active
  ) THEN
    RAISE EXCEPTION 'User is not an active organization member' USING ERRCODE = 'PT403';
  END IF;

  INSERT INTO public.bid_package_addenda (
    organization_id, bid_package_id, title, description, issued_by
  ) VALUES (
    p_organization_id, p_bid_package_id, p_title, p_description, p_issued_by
  ) RETURNING * INTO v_result;
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_create_bid_package_addendum(UUID, UUID, TEXT, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_create_bid_package_addendum(UUID, UUID, TEXT, TEXT, UUID)
  TO service_role;

COMMIT;
