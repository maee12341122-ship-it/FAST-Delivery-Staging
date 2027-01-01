CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC;
GRANT USAGE ON SCHEMA private TO anon, authenticated, service_role;

-- Keep the actual admin lookup private and expose only an invoker wrapper
-- required by existing RLS policies.
CREATE OR REPLACE FUNCTION private.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, auth, pg_temp
AS $function$
  SELECT auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.admins a
      LEFT JOIN auth.users u
        ON lower(u.email) = lower(
          CASE
            WHEN position('@' in a.username) > 0 THEN a.username
            ELSE a.username || '@fast.com'
          END
        )
      WHERE u.id = auth.uid()
        OR (
          a.phone IS NOT NULL
          AND length(trim(a.phone)) > 0
          AND right(regexp_replace(a.phone, '\D', '', 'g'), 9) =
              right(regexp_replace(
                coalesce((SELECT phone FROM auth.users WHERE id = auth.uid()), ''),
                '\D', '', 'g'
              ), 9)
          AND length(right(regexp_replace(
            coalesce((SELECT phone FROM auth.users WHERE id = auth.uid()), ''),
            '\D', '', 'g'
          ), 9)) = 9
        )
    );
$function$;

REVOKE ALL ON FUNCTION private.is_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.is_admin() TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path TO public, pg_temp
AS $function$
  SELECT private.is_admin();
$function$;

-- Move the notification RLS predicate out of the exposed public schema.
CREATE OR REPLACE FUNCTION private.can_access_notification(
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

REVOKE ALL ON FUNCTION private.can_access_notification(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.can_access_notification(text, text) TO authenticated;

DROP POLICY IF EXISTS "notifications_recipient_select" ON public.notifications;
DROP POLICY IF EXISTS "notifications_recipient_update" ON public.notifications;
DROP POLICY IF EXISTS "notifications_recipient_delete" ON public.notifications;

CREATE POLICY "notifications_recipient_select"
  ON public.notifications FOR SELECT TO authenticated
  USING (private.can_access_notification(recipient_role, recipient_id));
CREATE POLICY "notifications_recipient_update"
  ON public.notifications FOR UPDATE TO authenticated
  USING (private.can_access_notification(recipient_role, recipient_id))
  WITH CHECK (private.can_access_notification(recipient_role, recipient_id));
CREATE POLICY "notifications_recipient_delete"
  ON public.notifications FOR DELETE TO authenticated
  USING (private.can_access_notification(recipient_role, recipient_id));

-- Trigger routines execute only through their attached triggers, not public RPC.
REVOKE EXECUTE ON FUNCTION public.dispatch_notification_push_from_vault() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.dispatch_notification_push_from_vault() TO service_role;
REVOKE EXECUTE ON FUNCTION public.is_admin_user() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_admin_user() TO service_role;
REVOKE EXECUTE ON FUNCTION public.is_staff_user() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_staff_user() TO service_role;
REVOKE EXECUTE ON FUNCTION public.detect_courier_for_session() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.detect_courier_for_session() TO service_role;

ALTER FUNCTION private.is_admin()
  SET search_path TO public, auth, pg_temp;
ALTER FUNCTION public.is_admin()
  SET search_path TO public, pg_temp;
ALTER FUNCTION private.can_access_notification(text, text)
  SET search_path TO public, auth, pg_temp;
