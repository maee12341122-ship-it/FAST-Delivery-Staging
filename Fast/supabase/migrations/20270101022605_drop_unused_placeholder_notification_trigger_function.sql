-- The placeholder trigger was removed in the preceding migration.
-- Drop the now-unreferenced SECURITY DEFINER routine as well.
DROP FUNCTION IF EXISTS public.trigger_send_fcm_on_notification();
