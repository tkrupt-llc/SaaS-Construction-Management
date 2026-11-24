-- Task 8.1: trades. A starter list shared by every company (organization_id NULL); a
-- company adds its own and turns off the starter trades it does not use. Vendors stay
-- private to one company. The old due diligence/development setting is dropped.
BEGIN;

ALTER TABLE public.trades DROP CONSTRAINT trades_name_key;
ALTER TABLE public.trades
  DROP COLUMN phase,
  ADD COLUMN organization_id UUID REFERENCES public.organizations(id) ON DELETE RESTRICT,
  ADD CONSTRAINT chk_trades_name CHECK (btrim(name) <> '');
COMMENT ON TABLE public.trades IS 'Trades: the starter list (organization_id NULL, shared by every company) and each company''s own.';
CREATE UNIQUE INDEX uq_trades_name ON public.trades
  (COALESCE(organization_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(btrim(name)));
CREATE INDEX idx_trades_organization ON public.trades (organization_id) WHERE organization_id IS NOT NULL;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.trades
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();

DROP POLICY trades_read_all ON public.trades;
CREATE POLICY trades_read ON public.trades FOR SELECT TO authenticated
  USING (organization_id IS NULL OR organization_id IN (SELECT public.fn_user_org_ids()));

CREATE TABLE public.organization_hidden_trades (
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  trade_id        UUID NOT NULL REFERENCES public.trades(id)        ON DELETE CASCADE,
  PRIMARY KEY (organization_id, trade_id)
);
COMMENT ON TABLE public.organization_hidden_trades IS 'Starter trades a company has turned off.';
ALTER TABLE public.organization_hidden_trades ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.organization_hidden_trades FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
REVOKE ALL ON public.organization_hidden_trades FROM anon, authenticated;
GRANT SELECT ON public.organization_hidden_trades TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.organization_hidden_trades TO service_role;

INSERT INTO public.trades (name)
SELECT t FROM unnest(ARRAY[
  'General Contractor', 'Architecture', 'Civil Engineering', 'Structural Engineering', 'MEP Engineering',
  'Surveying', 'Geotechnical', 'Environmental', 'Legal and Permitting', 'Demolition', 'Earthwork and Grading',
  'Site Utilities', 'Paving', 'Concrete', 'Masonry', 'Structural Steel', 'Framing and Carpentry', 'Roofing',
  'Waterproofing', 'Insulation', 'Windows and Doors', 'Drywall', 'Painting', 'Flooring', 'Tile and Stone',
  'Millwork and Cabinets', 'Plumbing', 'HVAC', 'Electrical', 'Low Voltage and Security', 'Fire Protection',
  'Elevators', 'Landscaping', 'Fencing', 'Cleaning', 'Materials Supplier', 'Equipment Rental']) AS t
 WHERE NOT EXISTS (SELECT 1 FROM public.trades x WHERE lower(btrim(x.name)) = lower(t));

-- A record may use a starter trade or its own company's.
CREATE OR REPLACE FUNCTION public.fn_trade_same_org()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.trade_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.trades WHERE id = NEW.trade_id
          AND (organization_id IS NULL OR organization_id = NEW.organization_id)) THEN
    RAISE EXCEPTION 'Trade not found' USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_trade_same_org BEFORE INSERT OR UPDATE OF trade_id, organization_id ON public.vendor_trades
  FOR EACH ROW EXECUTE FUNCTION public.fn_trade_same_org();
CREATE TRIGGER trg_02_trade_same_org BEFORE INSERT OR UPDATE OF trade_id, organization_id ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION public.fn_trade_same_org();
CREATE TRIGGER trg_02_trade_same_org BEFORE INSERT OR UPDATE OF trade_id, organization_id ON public.bid_templates
  FOR EACH ROW EXECUTE FUNCTION public.fn_trade_same_org();

-- Whether the company's records use the trade.
CREATE OR REPLACE FUNCTION public.fn_trade_in_use(p_organization_id UUID, p_trade_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.vendor_trades WHERE organization_id = p_organization_id AND trade_id = p_trade_id)
      OR EXISTS (SELECT 1 FROM public.tasks WHERE organization_id = p_organization_id AND trade_id = p_trade_id)
      OR EXISTS (SELECT 1 FROM public.bid_templates WHERE organization_id = p_organization_id AND trade_id = p_trade_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_trade_rows(p_organization_id UUID)
RETURNS TABLE (id UUID, name TEXT, is_own BOOLEAN, is_active BOOLEAN, in_use BOOLEAN) AS $$
  SELECT t.id, t.name::text, t.organization_id IS NOT NULL,
         t.is_active AND NOT EXISTS (SELECT 1 FROM public.organization_hidden_trades h
                                      WHERE h.organization_id = p_organization_id AND h.trade_id = t.id),
         public.fn_trade_in_use(p_organization_id, t.id)
    FROM public.trades t
   WHERE t.organization_id = p_organization_id OR (t.organization_id IS NULL AND t.is_active)
   ORDER BY lower(t.name);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- p_trade_id NULL adds the company's own trade. A starter trade only turns on or off.
CREATE OR REPLACE FUNCTION public.fn_save_trade(
  p_organization_id UUID, p_trade_id UUID, p_name TEXT, p_is_active BOOLEAN, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_trade  public.trades;
  v_name   TEXT    := btrim(COALESCE(p_name, ''));
  v_active BOOLEAN := COALESCE(p_is_active, TRUE);
  v_id     UUID    := p_trade_id;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'vendors.manage');
  IF v_name = '' THEN
    RAISE EXCEPTION 'Give the trade a name' USING ERRCODE = 'PT422';
  END IF;
  IF v_id IS NOT NULL THEN
    SELECT * INTO v_trade FROM public.trades
     WHERE id = v_id AND (organization_id = p_organization_id OR (organization_id IS NULL AND is_active));
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Trade not found' USING ERRCODE = 'PT404';
    END IF;
    IF v_trade.organization_id IS NULL THEN
      IF v_name <> v_trade.name THEN
        RAISE EXCEPTION 'A starter trade cannot be renamed; turn it off and add your own' USING ERRCODE = 'PT409';
      END IF;
      IF v_active THEN
        DELETE FROM public.organization_hidden_trades WHERE organization_id = p_organization_id AND trade_id = v_id;
      ELSE
        INSERT INTO public.organization_hidden_trades (organization_id, trade_id) VALUES (p_organization_id, v_id)
        ON CONFLICT DO NOTHING;
      END IF;
      RETURN v_id;
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.trades
              WHERE (organization_id IS NULL OR organization_id = p_organization_id)
                AND id IS DISTINCT FROM v_id AND lower(btrim(name)) = lower(v_name)) THEN
    RAISE EXCEPTION 'A trade with this name already exists' USING ERRCODE = 'PT409';
  END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.trades (organization_id, name, is_active) VALUES (p_organization_id, v_name, v_active)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.trades SET name = v_name, is_active = v_active WHERE id = v_id;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_trade(p_organization_id UUID, p_trade_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_trade public.trades;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'vendors.manage');
  SELECT * INTO v_trade FROM public.trades
   WHERE id = p_trade_id AND (organization_id = p_organization_id OR organization_id IS NULL);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Trade not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_trade.organization_id IS NULL THEN
    RAISE EXCEPTION 'A starter trade cannot be deleted; turn it off instead' USING ERRCODE = 'PT409';
  END IF;
  IF public.fn_trade_in_use(p_organization_id, p_trade_id) THEN
    RAISE EXCEPTION 'This trade is in use; turn it off instead' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.trades WHERE id = p_trade_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Manage vendors: Admin (every permission) and the Procurement Manager starter role.
INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('vendors.manage', 'Vendors', 'Manage vendors', 'Add and edit vendors, their documents and the trades list.', 120);
INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
SELECT r.id, r.organization_id, 'vendors.manage' FROM public.roles r WHERE r.key IN ('admin', 'procurement_manager')
ON CONFLICT DO NOTHING;

-- 20261135's function plus Manage vendors for the Procurement Manager.
CREATE OR REPLACE FUNCTION public.fn_seed_starter_roles(p_organization_id UUID)
RETURNS VOID AS $$
  WITH starter(key, name, description, sort_order) AS (
    VALUES ('executive', 'Executive', 'Oversees every project; read-only by default.', 1),
           ('development_manager', 'Development Manager', 'Starts and develops projects.', 2),
           ('procurement_manager', 'Procurement Manager', 'Runs bidding and vendor selection.', 3),
           ('cost_controller', 'Cost Controller/QS', 'Owns the cost structure and cost control.', 4),
           ('finance_manager', 'Finance Manager', 'Reviews invoices and payments.', 5),
           ('site_engineer', 'Site Engineer', 'Works on the projects they are assigned to.', 6),
           ('auditor', 'Auditor', 'Read-only access, including audit history.', 7)
  ), grants(role_key, permission_key) AS (
    VALUES ('executive', 'members.view'), ('executive', 'projects.view_all'), ('executive', 'audit.view'),
           ('development_manager', 'members.view'), ('development_manager', 'projects.view_all'),
           ('development_manager', 'projects.create'),
           ('procurement_manager', 'members.view'), ('procurement_manager', 'projects.view_all'),
           ('procurement_manager', 'vendors.manage'),
           ('cost_controller', 'members.view'), ('cost_controller', 'projects.view_all'),
           ('cost_controller', 'cost_codes.manage'),
           ('finance_manager', 'members.view'), ('finance_manager', 'projects.view_all'),
           ('finance_manager', 'cost_codes.manage'),
           ('site_engineer', 'members.view'),
           ('auditor', 'members.view'), ('auditor', 'projects.view_all'), ('auditor', 'audit.view')
  ), added AS (
    INSERT INTO public.roles (organization_id, key, name, description, is_system)
    SELECT p_organization_id, s.key, s.name, s.description, FALSE
      FROM starter s
     WHERE NOT EXISTS (SELECT 1 FROM public.roles r
                        WHERE r.organization_id = p_organization_id
                          AND (r.key = s.key OR lower(r.name) = lower(s.name)))
     ORDER BY s.sort_order
    RETURNING id, organization_id, key
  )
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT a.id, a.organization_id, g.permission_key
    FROM added a JOIN grants g ON g.role_key = a.key
    JOIN public.permissions p ON p.key = g.permission_key
  ON CONFLICT DO NOTHING;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_trade_same_org(), public.fn_trade_in_use(UUID, UUID), public.fn_trade_rows(UUID),
  public.fn_save_trade(UUID, UUID, TEXT, BOOLEAN, UUID), public.fn_delete_trade(UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_trade_in_use(UUID, UUID), public.fn_trade_rows(UUID),
  public.fn_save_trade(UUID, UUID, TEXT, BOOLEAN, UUID), public.fn_delete_trade(UUID, UUID, UUID)
  TO service_role;

COMMIT;
