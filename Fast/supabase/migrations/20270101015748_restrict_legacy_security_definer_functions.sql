-- Harden legacy SECURITY DEFINER RPC entry points and role helpers.
-- Current app OTP access uses the whatsapp-otp Edge Function and does not invoke
-- these legacy RPCs directly.

CREATE OR REPLACE FUNCTION public.is_admin_user()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, pg_temp
AS $function$
  SELECT public.is_admin();
$function$;

CREATE OR REPLACE FUNCTION public.is_staff_user()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO public, pg_temp
AS $function$
  SELECT public.is_admin()
    OR EXISTS (
      SELECT 1
      FROM public.couriers c
      WHERE c.auth_user_id = auth.uid()
        AND auth.uid() IS NOT NULL
        AND lower(coalesce(c.status, '')) NOT IN ('disabled', 'suspended', 'banned')
    );
$function$;

REVOKE EXECUTE ON FUNCTION public.detect_staff_by_phone(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.detect_staff_by_phone(text) TO service_role;

REVOKE EXECUTE ON FUNCTION public.generate_and_store_otp(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_and_store_otp(text) TO service_role;

REVOKE EXECUTE ON FUNCTION public.verify_otp_code(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_otp_code(text, text) TO service_role;

REVOKE EXECUTE ON FUNCTION public.detect_courier_for_session() FROM anon;
GRANT EXECUTE ON FUNCTION public.detect_courier_for_session() TO authenticated, service_role;

-- These functions remain attached to their existing triggers, but cannot be
-- manually invoked through public RPC entry points.
REVOKE EXECUTE ON FUNCTION public.handle_new_courier_rating() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.handle_new_courier_rating() TO service_role;
REVOKE EXECUTE ON FUNCTION public.log_order_status_change() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.log_order_status_change() TO service_role;
REVOKE EXECUTE ON FUNCTION public.notify_on_new_chat_message() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.notify_on_new_chat_message() TO service_role;
REVOKE EXECUTE ON FUNCTION public.notify_on_new_rating() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.notify_on_new_rating() TO service_role;
REVOKE EXECUTE ON FUNCTION public.trigger_send_fcm_on_notification() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.trigger_send_fcm_on_notification() TO service_role;

ALTER FUNCTION public.generate_and_store_otp(text) SET search_path TO public, pg_temp;
ALTER FUNCTION public.handle_new_courier_rating() SET search_path TO public, pg_temp;
ALTER FUNCTION public.log_order_status_change() SET search_path TO public, pg_temp;
ALTER FUNCTION public.notify_on_new_chat_message() SET search_path TO public, pg_temp;
ALTER FUNCTION public.notify_on_new_rating() SET search_path TO public, pg_temp;
ALTER FUNCTION public.protect_courier_sensitive_columns() SET search_path TO public, pg_temp;
ALTER FUNCTION public.sync_orders_duplicate_columns() SET search_path TO public, pg_temp;
ALTER FUNCTION public.trigger_send_fcm_on_notification() SET search_path TO public, pg_temp;
ALTER FUNCTION public.update_modified_column() SET search_path TO public, pg_temp;
ALTER FUNCTION public.update_orders_timestamp() SET search_path TO public, pg_temp;
ALTER FUNCTION public.update_restaurant_average_rating() SET search_path TO public, pg_temp;
ALTER FUNCTION public.verify_otp_code(text, text) SET search_path TO public, pg_temp;
