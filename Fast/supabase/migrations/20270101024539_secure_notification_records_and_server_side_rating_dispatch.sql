-- Notifications are server-owned records. Clients may only read/update/delete
-- rows that belong to the authenticated Supabase identity; no client INSERT.
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.can_access_notification(
  p_recipient_role text,
  p_recipient_id text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, auth, pg_temp
AS $function$
  SELECT CASE lower(coalesce(p_recipient_role, ''))
    WHEN 'admin' THEN public.is_admin()
    WHEN 'courier' THEN EXISTS (
      SELECT 1
      FROM public.couriers c
      WHERE c.auth_user_id = auth.uid()
        AND auth.uid() IS NOT NULL
        AND lower(coalesce(c.status, '')) NOT IN ('disabled', 'suspended', 'banned')
        AND (
          c.id::text = coalesce(p_recipient_id, '')
          OR coalesce(c.delivery_man_id, '') = coalesce(p_recipient_id, '')
          OR lower(coalesce(c.name, '')) = lower(coalesce(p_recipient_id, ''))
        )
    )
    WHEN 'customer' THEN EXISTS (
      SELECT 1
      FROM auth.users u
      JOIN public.customers c
        ON right(regexp_replace(coalesce(c.phone, ''), '[^0-9]', '', 'g'), 9) =
           right(regexp_replace(coalesce(u.phone, ''), '[^0-9]', '', 'g'), 9)
      WHERE u.id = auth.uid()
        AND length(right(regexp_replace(coalesce(u.phone, ''), '[^0-9]', '', 'g'), 9)) = 9
        AND right(regexp_replace(coalesce(p_recipient_id, ''), '[^0-9]', '', 'g'), 9) =
            right(regexp_replace(coalesce(c.phone, ''), '[^0-9]', '', 'g'), 9)
    )
    ELSE false
  END;
$function$;

REVOKE EXECUTE ON FUNCTION public.can_access_notification(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_access_notification(text, text) TO authenticated;

DROP POLICY IF EXISTS "Allow insert notifications" ON public.notifications;
DROP POLICY IF EXISTS "Allow read notifications" ON public.notifications;
DROP POLICY IF EXISTS "Allow update notifications" ON public.notifications;
DROP POLICY IF EXISTS "fast_public_notifications_all" ON public.notifications;
DROP POLICY IF EXISTS "notifications_admin_all" ON public.notifications;
DROP POLICY IF EXISTS "notifications_insert" ON public.notifications;
DROP POLICY IF EXISTS "notifications_select" ON public.notifications;
DROP POLICY IF EXISTS "notifications_update_non_admin" ON public.notifications;

REVOKE ALL PRIVILEGES ON TABLE public.notifications FROM PUBLIC, anon, authenticated;
GRANT SELECT, DELETE ON TABLE public.notifications TO authenticated;
GRANT UPDATE (is_read, read_at) ON TABLE public.notifications TO authenticated;
GRANT ALL PRIVILEGES ON TABLE public.notifications TO service_role;

CREATE POLICY "notifications_recipient_select"
  ON public.notifications FOR SELECT TO authenticated
  USING (public.can_access_notification(recipient_role, recipient_id));

CREATE POLICY "notifications_recipient_update"
  ON public.notifications FOR UPDATE TO authenticated
  USING (public.can_access_notification(recipient_role, recipient_id))
  WITH CHECK (public.can_access_notification(recipient_role, recipient_id));

CREATE POLICY "notifications_recipient_delete"
  ON public.notifications FOR DELETE TO authenticated
  USING (public.can_access_notification(recipient_role, recipient_id));

-- Create idempotent notification rows from courier and restaurant rating records.
CREATE OR REPLACE FUNCTION public.notify_on_new_rating()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO public, pg_temp
AS $function$
DECLARE
  v_courier_id text;
  v_recipient_role text;
  v_recipient_id text;
  v_stars int;
  v_title text;
  v_body text;
  v_event_type text;
  v_dedupe_key text;
BEGIN
  v_stars := ROUND(NEW.rating)::int;

  IF lower(coalesce(NEW.target_type, '')) = 'courier' THEN
    SELECT id::text
      INTO v_courier_id
    FROM public.couriers
    WHERE id::text = coalesce(NEW.target_id, '')
       OR lower(name) = lower(coalesce(NEW.target_id, ''))
    LIMIT 1;

    v_recipient_role := 'courier';
    v_recipient_id := coalesce(v_courier_id, NEW.target_id, '');
    v_title := 'تقييم جديد ⭐';
    v_body := 'قيّم العميل تجربته معك بـ (' || v_stars || ') نجوم على الطلب #' || NEW.order_id ||
      CASE
        WHEN coalesce(trim(NEW.comment), '') <> ''
          THEN ' • ملاحظة: "' || trim(NEW.comment) || '"'
        ELSE ''
      END;
    v_event_type := 'courier_rating';
  ELSIF lower(coalesce(NEW.target_type, '')) = 'restaurant' THEN
    v_recipient_role := 'admin';
    v_recipient_id := 'all';
    v_title := 'تقييم جديد للمطعم ⭐';
    v_body := 'قيّم العميل المطعم (' || coalesce(NEW.target_id, 'غير محدد') ||
      ') بـ (' || v_stars || ') نجوم على الطلب #' || NEW.order_id ||
      CASE
        WHEN coalesce(trim(NEW.comment), '') <> ''
          THEN ' • ملاحظة: "' || trim(NEW.comment) || '"'
        ELSE ''
      END;
    v_event_type := 'restaurant_rating';
  ELSE
    RETURN NEW;
  END IF;

  v_dedupe_key := 'rating|' || v_event_type || '|' ||
    coalesce(v_recipient_id, '') || '|' ||
    coalesce(NEW.order_id::text, '') || '|' ||
    coalesce(NEW.customer_phone, '');

  INSERT INTO public.notifications (
    recipient_role, recipient_id, title, body, order_id,
    event_type, dedupe_key, additional_data, is_read
  )
  VALUES (
    v_recipient_role,
    v_recipient_id,
    v_title,
    v_body,
    NEW.order_id::text,
    v_event_type,
    v_dedupe_key,
    jsonb_build_object(
      'rating', v_stars,
      'target_type', NEW.target_type,
      'target_id', NEW.target_id,
      'customer_phone', NEW.customer_phone
    ),
    false
  )
  ON CONFLICT (recipient_role, recipient_id, dedupe_key)
    WHERE dedupe_key IS NOT NULL
  DO UPDATE SET
    title = EXCLUDED.title,
    body = EXCLUDED.body,
    event_type = EXCLUDED.event_type,
    additional_data = EXCLUDED.additional_data,
    is_read = false,
    read_at = NULL,
    created_at = now();

  RETURN NEW;
END;
$function$;

ALTER FUNCTION public.can_access_notification(text, text)
  SET search_path TO public, auth, pg_temp;
ALTER FUNCTION public.notify_on_new_rating()
  SET search_path TO public, pg_temp;
