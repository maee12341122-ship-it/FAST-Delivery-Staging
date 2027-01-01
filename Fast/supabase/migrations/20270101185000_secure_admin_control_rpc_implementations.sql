
-- Keep the public RPC surface SECURITY INVOKER. Privileged access to protected
-- maintenance/broadcast tables is delegated to private-schema implementations.

GRANT USAGE ON SCHEMA private TO anon, authenticated;

ALTER FUNCTION public.get_app_runtime_control() SET SCHEMA private;
ALTER FUNCTION private.get_app_runtime_control() RENAME TO get_app_runtime_control_impl;
ALTER FUNCTION private.get_app_runtime_control_impl() SECURITY DEFINER;
ALTER FUNCTION private.get_app_runtime_control_impl()
  SET search_path TO public, private, pg_temp;

ALTER FUNCTION public.admin_list_broadcasts() SET SCHEMA private;
ALTER FUNCTION private.admin_list_broadcasts() RENAME TO admin_list_broadcasts_impl;
ALTER FUNCTION private.admin_list_broadcasts_impl() SECURITY DEFINER;
ALTER FUNCTION private.admin_list_broadcasts_impl()
  SET search_path TO public, private, pg_temp;

ALTER FUNCTION public.admin_send_broadcast(text, text, text) SET SCHEMA private;
ALTER FUNCTION private.admin_send_broadcast(text, text, text)
  RENAME TO admin_send_broadcast_impl;
ALTER FUNCTION private.admin_send_broadcast_impl(text, text, text) SECURITY DEFINER;
ALTER FUNCTION private.admin_send_broadcast_impl(text, text, text)
  SET search_path TO public, private, pg_temp;

ALTER FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz)
  SET SCHEMA private;
ALTER FUNCTION private.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz)
  RENAME TO admin_update_app_runtime_control_impl;
ALTER FUNCTION private.admin_update_app_runtime_control_impl(boolean, text, timestamptz, timestamptz)
  SECURITY DEFINER;
ALTER FUNCTION private.admin_update_app_runtime_control_impl(boolean, text, timestamptz, timestamptz)
  SET search_path TO public, private, pg_temp;

CREATE OR REPLACE FUNCTION public.get_app_runtime_control()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
  SELECT private.get_app_runtime_control_impl();
$function$;

CREATE OR REPLACE FUNCTION public.admin_list_broadcasts()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
  SELECT private.admin_list_broadcasts_impl();
$function$;

CREATE OR REPLACE FUNCTION public.admin_send_broadcast(
  p_audience text,
  p_title text,
  p_body text
)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
  SELECT private.admin_send_broadcast_impl(p_audience, p_title, p_body);
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_app_runtime_control(
  p_enabled boolean,
  p_message text,
  p_starts_at timestamptz DEFAULT NULL,
  p_ends_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
  SELECT private.admin_update_app_runtime_control_impl(
    p_enabled, p_message, p_starts_at, p_ends_at
  );
$function$;

REVOKE ALL ON FUNCTION private.get_app_runtime_control_impl() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.admin_list_broadcasts_impl() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.admin_send_broadcast_impl(text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.admin_update_app_runtime_control_impl(boolean, text, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION private.get_app_runtime_control_impl() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION private.admin_list_broadcasts_impl() TO authenticated;
GRANT EXECUTE ON FUNCTION private.admin_send_broadcast_impl(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION private.admin_update_app_runtime_control_impl(boolean, text, timestamptz, timestamptz) TO authenticated;

REVOKE ALL ON FUNCTION public.get_app_runtime_control() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_list_broadcasts() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_send_broadcast(text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.get_app_runtime_control() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_broadcasts() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_send_broadcast(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz) TO authenticated;
