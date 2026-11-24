-- Task 8.2: the vendor registry. A vendor belongs to one company and is saved together
-- with its trades and contacts. Every member reads; Manage vendors edits.
BEGIN;

ALTER TABLE public.vendors
  ADD COLUMN phone              VARCHAR(50),
  ADD COLUMN license_number     VARCHAR(80),
  ADD COLUMN license_expires_on DATE,
  ADD COLUMN rating_performance SMALLINT CHECK (rating_performance BETWEEN 1 AND 5),
  ADD COLUMN rating_quality     SMALLINT CHECK (rating_quality     BETWEEN 1 AND 5),
  ADD COLUMN rating_payment     SMALLINT CHECK (rating_payment     BETWEEN 1 AND 5),
  ADD COLUMN rating_note        TEXT     CHECK (length(rating_note) <= 2000);
COMMENT ON COLUMN public.vendors.rating_performance IS 'Set by staff, 1 to 5; with rating_quality and rating_payment (payment terms).';

-- One vendor, or all of the company's, with trades and contacts.
CREATE OR REPLACE FUNCTION public.fn_vendor_rows(p_organization_id UUID, p_vendor_id UUID DEFAULT NULL)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', v.id, 'company_name', v.company_name, 'phone', v.phone, 'address', v.address, 'city', v.city,
           'state', v.state, 'zip_code', v.zip_code, 'license_number', v.license_number,
           'license_expires_on', v.license_expires_on, 'insurance_expires_on', v.insurance_expiration_date,
           'rating_performance', v.rating_performance, 'rating_quality', v.rating_quality,
           'rating_payment', v.rating_payment, 'rating_note', v.rating_note, 'is_active', v.status = 'active',
           'trades', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name) ORDER BY lower(t.name)), '[]'::jsonb)
                        FROM public.vendor_trades vt JOIN public.trades t ON t.id = vt.trade_id WHERE vt.vendor_id = v.id),
           'contacts', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', c.id, 'full_name', c.full_name, 'email', c.email,
                                                    'phone', c.phone, 'is_primary', c.is_primary)
                                                  ORDER BY c.is_primary DESC, lower(c.full_name)), '[]'::jsonb)
                          FROM public.vendor_contacts c WHERE c.vendor_id = v.id))
           ORDER BY lower(v.company_name)), '[]'::jsonb)
    FROM public.vendors v
   WHERE v.organization_id = p_organization_id AND v.deleted_at IS NULL
     AND (p_vendor_id IS NULL OR v.id = p_vendor_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- p_vendor_id NULL adds one. p_data holds only the fields being changed; trade_ids and
-- contacts, when sent, replace the whole list (a contact keeps its id).
CREATE OR REPLACE FUNCTION public.fn_save_vendor(
  p_organization_id UUID, p_vendor_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v        public.vendors;
  v_id     UUID := p_vendor_id;
  c        JSONB;
  v_keep   UUID[] := '{}';
  v_cid    UUID;
  v_first  BOOLEAN;
  v_trades UUID[];
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'vendors.manage');
  IF v_id IS NOT NULL THEN
    SELECT * INTO v FROM public.vendors
     WHERE id = v_id AND organization_id = p_organization_id AND deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Vendor not found' USING ERRCODE = 'PT404';
    END IF;
  ELSE
    v.status := 'active';
  END IF;

  IF p_data ? 'company_name' THEN v.company_name := btrim(p_data ->> 'company_name'); END IF;
  IF p_data ? 'phone' THEN v.phone := NULLIF(btrim(p_data ->> 'phone'), ''); END IF;
  IF p_data ? 'address' THEN v.address := NULLIF(btrim(p_data ->> 'address'), ''); END IF;
  IF p_data ? 'city' THEN v.city := NULLIF(btrim(p_data ->> 'city'), ''); END IF;
  IF p_data ? 'state' THEN v.state := NULLIF(btrim(p_data ->> 'state'), ''); END IF;
  IF p_data ? 'zip_code' THEN v.zip_code := NULLIF(btrim(p_data ->> 'zip_code'), ''); END IF;
  IF p_data ? 'license_number' THEN v.license_number := NULLIF(btrim(p_data ->> 'license_number'), ''); END IF;
  IF p_data ? 'license_expires_on' THEN v.license_expires_on := (p_data ->> 'license_expires_on')::date; END IF;
  IF p_data ? 'insurance_expires_on' THEN v.insurance_expiration_date := (p_data ->> 'insurance_expires_on')::date; END IF;
  IF p_data ? 'rating_performance' THEN v.rating_performance := (p_data ->> 'rating_performance')::smallint; END IF;
  IF p_data ? 'rating_quality' THEN v.rating_quality := (p_data ->> 'rating_quality')::smallint; END IF;
  IF p_data ? 'rating_payment' THEN v.rating_payment := (p_data ->> 'rating_payment')::smallint; END IF;
  IF p_data ? 'rating_note' THEN v.rating_note := NULLIF(btrim(p_data ->> 'rating_note'), ''); END IF;
  IF p_data ? 'is_active' THEN
    v.status := CASE WHEN (p_data ->> 'is_active')::boolean THEN 'active' ELSE 'inactive' END;
  END IF;

  IF btrim(COALESCE(v.company_name, '')) = '' THEN
    RAISE EXCEPTION 'Give the vendor a company name' USING ERRCODE = 'PT422';
  END IF;
  -- Two people adding the same vendor at once: one waits, then is refused.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_organization_id::text || ':vendor:' || lower(v.company_name), 0));
  IF EXISTS (SELECT 1 FROM public.vendors
              WHERE organization_id = p_organization_id AND deleted_at IS NULL AND id IS DISTINCT FROM v_id
                AND lower(btrim(company_name)) = lower(v.company_name)) THEN
    RAISE EXCEPTION 'A vendor with this name already exists' USING ERRCODE = 'PT409';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.vendors (organization_id, company_name, phone, address, city, state, zip_code, license_number,
                                license_expires_on, insurance_expiration_date, rating_performance, rating_quality,
                                rating_payment, rating_note, status)
    VALUES (p_organization_id, v.company_name, v.phone, v.address, v.city, v.state, v.zip_code, v.license_number,
            v.license_expires_on, v.insurance_expiration_date, v.rating_performance, v.rating_quality,
            v.rating_payment, v.rating_note, v.status)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.vendors
       SET company_name = v.company_name, phone = v.phone, address = v.address, city = v.city, state = v.state,
           zip_code = v.zip_code, license_number = v.license_number, license_expires_on = v.license_expires_on,
           insurance_expiration_date = v.insurance_expiration_date, rating_performance = v.rating_performance,
           rating_quality = v.rating_quality, rating_payment = v.rating_payment, rating_note = v.rating_note,
           status = v.status
     WHERE id = v_id;
  END IF;

  IF p_data ? 'trade_ids' THEN
    SELECT COALESCE(array_agg(DISTINCT x::uuid), '{}') INTO v_trades FROM jsonb_array_elements_text(p_data -> 'trade_ids') x;
    IF EXISTS (SELECT 1 FROM unnest(v_trades) t
                WHERE NOT EXISTS (SELECT 1 FROM public.vendor_trades vt WHERE vt.vendor_id = v_id AND vt.trade_id = t)
                  AND NOT EXISTS (SELECT 1 FROM public.fn_trade_rows(p_organization_id) r WHERE r.id = t AND r.is_active)) THEN
      RAISE EXCEPTION 'Choose trades that are on your list and active' USING ERRCODE = 'PT422';
    END IF;
    DELETE FROM public.vendor_trades WHERE vendor_id = v_id AND NOT trade_id = ANY (v_trades);
    INSERT INTO public.vendor_trades (organization_id, vendor_id, trade_id)
    SELECT p_organization_id, v_id, t FROM unnest(v_trades) t ON CONFLICT (vendor_id, trade_id) DO NOTHING;
  END IF;

  IF p_data ? 'contacts' THEN
    IF (SELECT count(*) <> count(DISTINCT lower(btrim(x ->> 'email'))) FROM jsonb_array_elements(p_data -> 'contacts') x) THEN
      RAISE EXCEPTION 'Two contacts have the same email' USING ERRCODE = 'PT422';
    END IF;
    IF (SELECT count(*) > 1 FROM jsonb_array_elements(p_data -> 'contacts') x WHERE (x ->> 'is_primary')::boolean) THEN
      RAISE EXCEPTION 'Choose one primary contact' USING ERRCODE = 'PT422';
    END IF;
    -- With none marked, the first contact is the primary.
    v_first := NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_data -> 'contacts') x WHERE (x ->> 'is_primary')::boolean);
    FOR c IN SELECT value FROM jsonb_array_elements(p_data -> 'contacts') LOOP
      v_cid := (c ->> 'id')::uuid;
      IF v_cid IS NOT NULL THEN
        UPDATE public.vendor_contacts
           SET full_name = btrim(c ->> 'full_name'), email = lower(btrim(c ->> 'email')),
               phone = NULLIF(btrim(c ->> 'phone'), ''), is_primary = v_first OR COALESCE((c ->> 'is_primary')::boolean, FALSE)
         WHERE id = v_cid AND vendor_id = v_id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'Contact not found' USING ERRCODE = 'PT404';
        END IF;
      ELSE
        INSERT INTO public.vendor_contacts (organization_id, vendor_id, full_name, email, phone, is_primary)
        VALUES (p_organization_id, v_id, btrim(c ->> 'full_name'), lower(btrim(c ->> 'email')),
                NULLIF(btrim(c ->> 'phone'), ''), v_first OR COALESCE((c ->> 'is_primary')::boolean, FALSE))
        RETURNING id INTO v_cid;
      END IF;
      v_keep := v_keep || v_cid;
      v_first := FALSE;
    END LOOP;
    BEGIN
      DELETE FROM public.vendor_contacts WHERE vendor_id = v_id AND NOT id = ANY (v_keep);
    EXCEPTION WHEN foreign_key_violation THEN
      RAISE EXCEPTION 'A contact with bids or messages cannot be removed' USING ERRCODE = 'PT409';
    END;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_vendor_rows(UUID, UUID), public.fn_save_vendor(UUID, UUID, JSONB, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_vendor_rows(UUID, UUID), public.fn_save_vendor(UUID, UUID, JSONB, UUID)
  TO service_role;

COMMIT;
