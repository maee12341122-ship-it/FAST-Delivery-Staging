-- Make public admin RPCs SECURITY INVOKER and rely on narrow RLS policies.
-- This removes public SECURITY DEFINER endpoints while preserving admin UI behaviour.

ALTER TABLE public.app_runtime_control ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS app_runtime_control_public_read ON public.app_runtime_control;
DROP POLICY IF EXISTS app_runtime_control_admin_update ON public.app_runtime_control;

CREATE POLICY app_runtime_control_public_read
  ON public.app_runtime_control
  FOR SELECT
  TO anon, authenticated
  USING (id = 1);

CREATE POLICY app_runtime_control_admin_update
  ON public.app_runtime_control
  FOR UPDATE
  TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

REVOKE ALL PRIVILEGES ON TABLE public.app_runtime_control
  FROM PUBLIC, anon, authenticated;

GRANT SELECT (
  id,
  maintenance_enabled,
  maintenance_message,
  maintenance_starts_at,
  maintenance_ends_at,
  updated_at
)
ON TABLE public.app_runtime_control TO anon, authenticated;

GRANT UPDATE (
  maintenance_enabled,
  maintenance_message,
  maintenance_starts_at,
  maintenance_ends_at,
  updated_by,
  updated_at
)
ON TABLE public.app_runtime_control TO authenticated;


ALTER TABLE public.admin_broadcasts ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS admin_broadcasts_admin_select ON public.admin_broadcasts;
DROP POLICY IF EXISTS admin_broadcasts_admin_insert ON public.admin_broadcasts;
DROP POLICY IF EXISTS admin_broadcasts_admin_update ON public.admin_broadcasts;

CREATE POLICY admin_broadcasts_admin_select
  ON public.admin_broadcasts
  FOR SELECT
  TO authenticated
  USING (public.is_admin());

CREATE POLICY admin_broadcasts_admin_insert
  ON public.admin_broadcasts
  FOR INSERT
  TO authenticated
  WITH CHECK (public.is_admin());

CREATE POLICY admin_broadcasts_admin_update
  ON public.admin_broadcasts
  FOR UPDATE
  TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

REVOKE ALL PRIVILEGES ON TABLE public.admin_broadcasts
  FROM PUBLIC, anon, authenticated;

GRANT SELECT (
  id,
  audience,
  title,
  body,
  recipient_count,
  created_at
)
ON TABLE public.admin_broadcasts TO authenticated;

GRANT INSERT (
  id,
  created_by,
  audience,
  title,
  body,
  recipient_count
)
ON TABLE public.admin_broadcasts TO authenticated;

GRANT UPDATE (recipient_count)
ON TABLE public.admin_broadcasts TO authenticated;


DROP POLICY IF EXISTS notifications_admin_broadcast_insert
  ON public.notifications;

CREATE POLICY notifications_admin_broadcast_insert
  ON public.notifications
  FOR INSERT
  TO authenticated
  WITH CHECK (
    public.is_admin()
    AND recipient_role IN ('customer', 'courier', 'admin')
    AND event_type = 'admin_broadcast'
    AND order_id IS NULL
    AND chat_id IS NULL
  );

GRANT INSERT (
  recipient_role,
  recipient_id,
  title,
  body,
  event_type,
  dedupe_key,
  additional_data,
  is_read
)
ON TABLE public.notifications TO authenticated;


CREATE OR REPLACE FUNCTION public.get_app_runtime_control()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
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
VOLATILE
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
DECLARE
  v_audience text := lower(trim(coalesce(p_audience, '')));
  v_title text := trim(coalesce(p_title, ''));
  v_body text := trim(coalesce(p_body, ''));
  v_batch uuid := gen_random_uuid();
  v_count integer := 0;
BEGIN
  IF NOT public.is_admin() THEN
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
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
BEGIN
  IF NOT public.is_admin() THEN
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
VOLATILE
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
DECLARE
  v_previous_enabled boolean := false;
  v_message text := trim(coalesce(p_message, ''));
  v_notice_title text;
  v_notice_body text;
BEGIN
  IF NOT public.is_admin() THEN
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

  IF p_enabled THEN
    IF p_starts_at IS NOT NULL AND p_starts_at > now() THEN
      v_notice_title := 'تنبيه: صيانة مجدولة لتطبيق FAST';
      v_notice_body := v_message || E'\\nموعد الإغلاق: ' ||
        to_char(p_starts_at AT TIME ZONE 'Asia/Aden', 'DD/MM/YYYY HH24:MI');
    ELSE
      v_notice_title := 'تنبيه: توقف مؤقت لتطبيق FAST';
      v_notice_body := v_message;
    END IF;

    IF p_ends_at IS NOT NULL THEN
      v_notice_body := v_notice_body || E'\\nموعد العودة المتوقع: ' ||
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

REVOKE ALL ON FUNCTION public.get_app_runtime_control() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_send_broadcast(text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_broadcasts() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz)
  FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.get_app_runtime_control() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_send_broadcast(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_broadcasts() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz)
  TO authenticated;

ALTER FUNCTION public.get_app_runtime_control()
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.admin_send_broadcast(text, text, text)
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.admin_list_broadcasts()
  SET search_path TO public, private, pg_temp;
ALTER FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz)
  SET search_path TO public, private, pg_temp;
