-- Expiring vendor insurance and licenses, as Procore does it: "expiring soon" from
-- 14 days before the date, "expired" from the day after, and a daily email until
-- the date is updated. The vendor's primary contact gets one email per vendor; each
-- person who manages vendors gets one daily list. Only active vendors count.

ALTER TABLE public.email_log DROP CONSTRAINT chk_email_log_type;
ALTER TABLE public.email_log ADD CONSTRAINT chk_email_log_type
  CHECK (email_type IN ('bid_invitation', 'bid_deadline_changed', 'bid_cancelled', 'bid_received', 'bid_reminder',
                        'award_notification', 'decline_notification', 'milestone_alert', 'general', 'invitation',
                        'approval_waiting', 'approval_finished', 'approval_clarification', 'vendor_compliance'));

CREATE INDEX IF NOT EXISTS idx_email_log_vendor_compliance
  ON public.email_log (organization_id, reference_id, created_at) WHERE email_type = 'vendor_compliance';

-- Queues today's emails (in each company's time zone) that have not gone out yet.
-- The email worker calls it; tests pass one organization. Returns how many were queued.
CREATE OR REPLACE FUNCTION public.fn_queue_vendor_expiry_emails(p_organization_id UUID DEFAULT NULL)
RETURNS INTEGER AS $$
DECLARE
  o RECORD;
  v RECORD;
  m RECORD;
  v_today DATE;
  v_list JSONB;
  v_count INTEGER := 0;
BEGIN
  FOR o IN SELECT id, name, COALESCE(timezone, 'UTC') AS tz FROM public.organizations
            WHERE status = 'active' AND deleted_at IS NULL AND (p_organization_id IS NULL OR id = p_organization_id) LOOP
    v_today := (now() AT TIME ZONE o.tz)::date;
    v_list := '[]'::jsonb;

    FOR v IN
      SELECT x.id, x.company_name, items,
             (SELECT c FROM public.vendor_contacts c
               WHERE c.vendor_id = x.id AND c.is_primary AND c.email IS NOT NULL LIMIT 1) AS primary_contact
        FROM public.vendors x
        CROSS JOIN LATERAL (
          SELECT jsonb_agg(jsonb_build_object('document', d.document, 'date', d.expires_on, 'expired', d.expires_on < v_today)
                           ORDER BY d.expires_on) AS items
            FROM (VALUES ('Insurance', x.insurance_expiration_date), ('License', x.license_expires_on)) d(document, expires_on)
           WHERE d.expires_on IS NOT NULL AND d.expires_on <= v_today + 14) i
       WHERE x.organization_id = o.id AND x.deleted_at IS NULL AND x.status = 'active' AND i.items IS NOT NULL
       ORDER BY lower(x.company_name)
    LOOP
      v_list := v_list || jsonb_build_array(jsonb_build_object('vendor_name', v.company_name, 'items', v.items));
      IF (v.primary_contact).email IS NOT NULL AND NOT EXISTS (
           SELECT 1 FROM public.email_log e
            WHERE e.organization_id = o.id AND e.email_type = 'vendor_compliance' AND e.reference_id = v.id
              AND e.recipient_type = 'vendor_contact' AND (e.created_at AT TIME ZONE o.tz)::date = v_today) THEN
        PERFORM public.fn_queue_email(o.id, (v.primary_contact).email, 'vendor_contact', 'vendor_compliance',
                  'vendor_documents_expiring',
                  jsonb_build_object('organization_name', o.name, 'contact_name', (v.primary_contact).full_name,
                                     'vendor_name', v.company_name, 'items', v.items),
                  'vendors', v.id);
        v_count := v_count + 1;
      END IF;
    END LOOP;

    IF jsonb_array_length(v_list) > 0 THEN
      FOR m IN
        SELECT DISTINCT u.email FROM public.memberships mb JOIN public.users u ON u.id = mb.user_id
         WHERE mb.organization_id = o.id AND mb.is_active
           AND 'vendors.manage' = ANY (public.fn_member_permissions(o.id, mb.user_id))
      LOOP
        IF NOT EXISTS (
             SELECT 1 FROM public.email_log e
              WHERE e.organization_id = o.id AND e.email_type = 'vendor_compliance' AND e.reference_id = o.id
                AND lower(e.recipient_email) = lower(m.email) AND (e.created_at AT TIME ZONE o.tz)::date = v_today) THEN
          PERFORM public.fn_queue_email(o.id, m.email, 'user', 'vendor_compliance', 'vendor_expiry_list',
                    jsonb_build_object('organization_name', o.name, 'vendors', v_list), 'organizations', o.id);
          v_count := v_count + 1;
        END IF;
      END LOOP;
    END IF;
  END LOOP;
  RETURN v_count;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE EXECUTE ON FUNCTION public.fn_queue_vendor_expiry_emails(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_queue_vendor_expiry_emails(UUID) TO service_role;
