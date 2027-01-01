-- FAST Delivery: secure global broadcast notifications and scheduled maintenance mode.
-- This migration is additive; it does not alter existing orders, user rows, or order identifiers.

CREATE TABLE IF NOT EXISTS public.app_runtime_control (
  id smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  maintenance_enabled boolean NOT NULL DEFAULT false,
  maintenance_message text NOT NULL DEFAULT 'التطبيق متوقف مؤقتاً لإجراء أعمال الصيانة والتحسين.',
  maintenance_starts_at timestamptz,
  maintenance_ends_at timestamptz,
  updated_by uuid,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT app_runtime_control_valid_window
    CHECK (
      maintenance_starts_at IS NULL
      OR maintenance_ends_at IS NULL
      OR maintenance_ends_at > maintenance_starts_at
    )
);

INSERT INTO public.app_runtime_control (id)
VALUES (1)
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.app_runtime_control ENABLE ROW LEVEL SECURITY;
REVOKE ALL PRIVILEGES ON TABLE public.app_runtime_control FROM PUBLIC, anon, authenticated;
-- All reads and writes are exposed only through the narrowly-scoped RPCs below.
-- There are intentionally no client table policies.


CREATE TABLE IF NOT EXISTS public.admin_broadcasts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_by uuid,
  audience text NOT NULL CHECK (audience IN ('all', 'customers', 'couriers', 'admins')),
  title text NOT NULL,
  body text NOT NULL,
  recipient_count integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.admin_broadcasts ENABLE ROW LEVEL SECURITY;
REVOKE ALL PRIVILEGES ON TABLE public.admin_broadcasts FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.app_maintenance_is_active()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, private, pg_temp
AS $function$
  SELECT COALESCE(
    (
      SELECT c.maintenance_enabled
        AND (c.maintenance_starts_at IS NULL OR c.maintenance_starts_at <= now())
        AND (c.maintenance_ends_at IS NULL OR c.maintenance_ends_at > now())
      FROM public.app_runtime_control c
      WHERE c.id = 1
    ),
    false
  );
$function$;

CREATE OR REPLACE FUNCTION public.get_app_runtime_control()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, private, pg_temp
AS $function$
  SELECT jsonb_build_object(
    'maintenance_enabled', COALESCE(c.maintenance_enabled, false),
    'maintenance_active', COALESCE(
      c.maintenance_enabled
        AND (c.maintenance_starts_at IS NULL OR c.maintenance_starts_at <= now())
        AND (c.maintenance_ends_at IS NULL OR c.maintenance_ends_at > now()),
      false
    ),
    'maintenance_message', COALESCE(
      c.maintenance_message,
      'التطبيق متوقف مؤقتاً لإجراء أعمال الصيانة والتحسين.'
    ),
    'maintenance_starts_at', c.maintenance_starts_at,
    'maintenance_ends_at', c.maintenance_ends_at,
    'server_now', now(),
    'updated_at', c.updated_at
  )
  FROM (SELECT 1 AS id) seed
  LEFT JOIN public.app_runtime_control c ON c.id = seed.id;
$function$;

CREATE OR REPLACE FUNCTION public.admin_send_broadcast(
  p_audience text,
  p_title text,
  p_body text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO public, private, pg_temp
AS $function$
DECLARE
  v_audience text := lower(trim(coalesce(p_audience, '')));
  v_title text := trim(coalesce(p_title, ''));
  v_body text := trim(coalesce(p_body, ''));
  v_batch uuid := gen_random_uuid();
  v_count integer := 0;
BEGIN
  IF NOT private.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح: هذه العملية للمشرف فقط.'
      USING ERRCODE = '42501';
  END IF;

  IF v_audience NOT IN ('all', 'customers', 'couriers', 'admins') THEN
    RAISE EXCEPTION 'فئة المستلمين غير صالحة.'
      USING ERRCODE = '22023';
  END IF;

  IF length(v_title) < 1 OR length(v_title) > 100 THEN
    RAISE EXCEPTION 'عنوان الإشعار يجب أن يكون بين حرف واحد و100 حرف.'
      USING ERRCODE = '22023';
  END IF;

  IF length(v_body) < 1 OR length(v_body) > 1500 THEN
    RAISE EXCEPTION 'نص الإشعار يجب أن يكون بين حرف واحد و1500 حرف.'
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.admin_broadcasts (
    id, created_by, audience, title, body, recipient_count
  ) VALUES (
    v_batch, auth.uid(), v_audience, v_title, v_body, 0
  );

  WITH recipients AS (
    -- Preserve each customer's exact stored phone value so the existing FCM
    -- token resolver can match domestic and international number formats.
    SELECT DISTINCT
      'customer'::text AS recipient_role,
      trim(c.phone) AS recipient_id
    FROM public.customers c
    WHERE v_audience IN ('all', 'customers')
      AND nullif(trim(c.phone), '') IS NOT NULL
    UNION
    SELECT DISTINCT
      'courier'::text,
      c.id::text
    FROM public.couriers c
    WHERE v_audience IN ('all', 'couriers')
      AND c.id IS NOT NULL
    UNION
    SELECT
      'admin'::text,
      'all'::text
    WHERE v_audience IN ('all', 'admins')
      AND EXISTS (SELECT 1 FROM public.admins)
  )
  INSERT INTO public.notifications (
    recipient_role,
    recipient_id,
    title,
    body,
    event_type,
    dedupe_key,
    additional_data,
    is_read
  )
  SELECT
    r.recipient_role,
    r.recipient_id,
    v_title,
    v_body,
    'admin_broadcast',
    'broadcast:' || v_batch::text || ':' || r.recipient_role || ':' ||
      md5(r.recipient_id),
    jsonb_build_object(
      'broadcast_id', v_batch,
      'audience', v_audience,
      'source', 'admin_control_center'
    ),
    false
  FROM recipients r
  WHERE nullif(trim(r.recipient_id), '') IS NOT NULL
  ON CONFLICT (recipient_role, recipient_id, dedupe_key)
    WHERE dedupe_key IS NOT NULL
  DO NOTHING;

  GET DIAGNOSTICS v_count = ROW_COUNT;

  UPDATE public.admin_broadcasts
  SET recipient_count = v_count
  WHERE id = v_batch;

  RETURN jsonb_build_object(
    'ok', true,
    'broadcast_id', v_batch,
    'audience', v_audience,
    'recipient_count', v_count
  );
END;
$function$;


CREATE OR REPLACE FUNCTION public.admin_list_broadcasts()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO public, private, pg_temp
AS $function$
BEGIN
  IF NOT private.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح: سجل الإشعارات للمشرف فقط.'
      USING ERRCODE = '42501';
  END IF;

  RETURN COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', b.id,
          'audience', b.audience,
          'title', b.title,
          'body', b.body,
          'recipient_count', b.recipient_count,
          'created_at', b.created_at
        )
        ORDER BY b.created_at DESC
      )
      FROM (
        SELECT *
        FROM public.admin_broadcasts
        ORDER BY created_at DESC
        LIMIT 40
      ) b
    ),
    '[]'::jsonb
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_app_runtime_control(
  p_enabled boolean,
  p_message text,
  p_starts_at timestamptz DEFAULT NULL,
  p_ends_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO public, private, pg_temp
AS $function$
DECLARE
  v_previous_enabled boolean := false;
  v_message text := trim(coalesce(p_message, ''));
  v_notice_title text;
  v_notice_body text;
BEGIN
  IF NOT private.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح: التحكم في حالة التطبيق للمشرف فقط.'
      USING ERRCODE = '42501';
  END IF;

  IF p_enabled IS NULL THEN
    RAISE EXCEPTION 'حالة الصيانة غير محددة.'
      USING ERRCODE = '22023';
  END IF;

  IF v_message = '' THEN
    v_message := 'التطبيق متوقف مؤقتاً لإجراء أعمال الصيانة والتحسين.';
  END IF;

  IF length(v_message) > 500 THEN
    RAISE EXCEPTION 'رسالة الصيانة لا يمكن أن تتجاوز 500 حرف.'
      USING ERRCODE = '22023';
  END IF;

  IF p_enabled
     AND p_starts_at IS NOT NULL
     AND p_ends_at IS NOT NULL
     AND p_ends_at <= p_starts_at THEN
    RAISE EXCEPTION 'موعد إعادة الفتح يجب أن يكون بعد موعد الإغلاق.'
      USING ERRCODE = '22023';
  END IF;

  SELECT maintenance_enabled
    INTO v_previous_enabled
  FROM public.app_runtime_control
  WHERE id = 1
  FOR UPDATE;

  UPDATE public.app_runtime_control
  SET
    maintenance_enabled = p_enabled,
    maintenance_message = v_message,
    maintenance_starts_at = CASE WHEN p_enabled THEN p_starts_at ELSE NULL END,
    maintenance_ends_at = CASE WHEN p_enabled THEN p_ends_at ELSE NULL END,
    updated_by = auth.uid(),
    updated_at = now()
  WHERE id = 1;

  -- Notify all registered roles when maintenance is enabled/changed, and
  -- announce service restoration when an active/scheduled maintenance is canceled.
  IF p_enabled THEN
    IF p_starts_at IS NOT NULL AND p_starts_at > now() THEN
      v_notice_title := 'تنبيه: صيانة مجدولة لتطبيق FAST';
      v_notice_body := v_message || E'\nموعد الإغلاق: ' ||
        to_char(p_starts_at AT TIME ZONE 'Asia/Aden', 'DD/MM/YYYY HH24:MI');
    ELSE
      v_notice_title := 'تنبيه: توقف مؤقت لتطبيق FAST';
      v_notice_body := v_message;
    END IF;

    IF p_ends_at IS NOT NULL THEN
      v_notice_body := v_notice_body || E'\nموعد العودة المتوقع: ' ||
        to_char(p_ends_at AT TIME ZONE 'Asia/Aden', 'DD/MM/YYYY HH24:MI');
    END IF;

    PERFORM public.admin_send_broadcast('all', v_notice_title, v_notice_body);
  ELSIF COALESCE(v_previous_enabled, false) THEN
    PERFORM public.admin_send_broadcast(
      'all',
      'تمت إعادة فتح تطبيق FAST',
      'عادت خدمات التطبيق للعمل. شكراً لصبركم وتفهمكم.'
    );
  END IF;

  RETURN public.get_app_runtime_control();
END;
$function$;

CREATE OR REPLACE FUNCTION private.guard_app_business_writes_during_maintenance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO public, private, pg_temp
AS $function$
DECLARE
  v_message text;
BEGIN
  -- Authenticated administrators retain access to manage and reopen the service.
  IF private.is_admin() THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF private.app_maintenance_is_active() THEN
    SELECT maintenance_message
      INTO v_message
    FROM public.app_runtime_control
    WHERE id = 1;

    RAISE EXCEPTION 'APP_MAINTENANCE: %',
      COALESCE(v_message, 'التطبيق متوقف مؤقتاً للصيانة.')
      USING ERRCODE = '55000';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_guard_orders_during_app_maintenance ON public.orders;
CREATE TRIGGER trg_guard_orders_during_app_maintenance
BEFORE INSERT OR UPDATE OR DELETE ON public.orders
FOR EACH ROW
EXECUTE FUNCTION private.guard_app_business_writes_during_maintenance();

DROP TRIGGER IF EXISTS trg_guard_messages_during_app_maintenance ON public.messages;
CREATE TRIGGER trg_guard_messages_during_app_maintenance
BEFORE INSERT OR UPDATE OR DELETE ON public.messages
FOR EACH ROW
EXECUTE FUNCTION private.guard_app_business_writes_during_maintenance();




-- Canonicalize phone identities for domestic Yemen formats and full E.164
-- international numbers; do not authorize notifications on a 9-digit suffix alone.
CREATE OR REPLACE FUNCTION private.normalize_notification_phone(p_phone text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO public, private, pg_temp
AS $function$
DECLARE
  v_digits text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
BEGIN
  IF v_digits = '' THEN
    RETURN '';
  END IF;

  IF left(v_digits, 2) = '00' THEN
    v_digits := substring(v_digits FROM 3);
  END IF;

  IF left(v_digits, 3) = '967' AND length(v_digits) = 12 THEN
    RETURN v_digits;
  END IF;

  IF length(v_digits) = 9 AND left(v_digits, 1) = '7' THEN
    RETURN '967' || v_digits;
  END IF;

  IF length(v_digits) = 10 AND left(v_digits, 1) = '0' THEN
    RETURN '967' || substring(v_digits FROM 2);
  END IF;

  RETURN v_digits;
END;
$function$;

CREATE OR REPLACE FUNCTION private.can_access_notification(
  p_recipient_role text,
  p_recipient_id text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, private, auth, pg_temp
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
        ON private.normalize_notification_phone(c.phone) =
           private.normalize_notification_phone(u.phone)
      WHERE u.id = auth.uid()
        AND private.normalize_notification_phone(u.phone) <> ''
        AND private.normalize_notification_phone(p_recipient_id) =
            private.normalize_notification_phone(c.phone)
    )
    ELSE false
  END;
$function$;

REVOKE ALL ON FUNCTION private.normalize_notification_phone(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.can_access_notification(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.can_access_notification(text, text) TO authenticated;
ALTER FUNCTION private.normalize_notification_phone(text)
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION private.can_access_notification(text, text)
  SET search_path TO public, private, auth, pg_temp;

-- During maintenance also stop profile, courier, location, address, rating and
-- order-detail writes from older app versions. Admins retain access.
DO $block$
DECLARE
  v_table text;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'customers',
    'couriers',
    'customer_addresses',
    'user_addresses',
    'courier_locations',
    'order_items',
    'order_status_history',
    'ratings_and_reviews',
    'courier_ratings'
  ] LOOP
    IF to_regclass(format('public.%I', v_table)) IS NOT NULL THEN
      EXECUTE format(
        'DROP TRIGGER IF EXISTS %I ON public.%I',
        'trg_guard_' || v_table || '_during_app_maintenance',
        v_table
      );
      EXECUTE format(
        'CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION private.guard_app_business_writes_during_maintenance()',
        'trg_guard_' || v_table || '_during_app_maintenance',
        v_table
      );
    END IF;
  END LOOP;
END;
$block$;

REVOKE ALL ON FUNCTION private.app_maintenance_is_active() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.guard_app_business_writes_during_maintenance() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_app_runtime_control() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_send_broadcast(text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_list_broadcasts() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.get_app_runtime_control() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_send_broadcast(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_broadcasts() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz) TO authenticated;

ALTER FUNCTION private.app_maintenance_is_active()
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION private.guard_app_business_writes_during_maintenance()
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.get_app_runtime_control()
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.admin_send_broadcast(text, text, text)
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.admin_list_broadcasts()
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz)
  SET search_path TO public, private, pg_temp;
