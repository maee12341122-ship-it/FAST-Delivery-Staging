-- Restrict privileged admin RPC execution to signed-in users.
-- Each RPC still performs its own private.is_admin() authorization check.
REVOKE ALL ON FUNCTION public.admin_send_broadcast(text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_send_broadcast(text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_list_broadcasts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_broadcasts() TO authenticated;

REVOKE ALL ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_app_runtime_control(boolean, text, timestamptz, timestamptz) TO authenticated;

-- get_app_runtime_control intentionally remains available to anon/authenticated:
-- the customer/courier app needs this read-only state to show maintenance UI.
REVOKE ALL ON FUNCTION public.get_app_runtime_control() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_app_runtime_control() TO anon, authenticated;
