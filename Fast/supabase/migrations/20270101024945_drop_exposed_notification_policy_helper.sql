REVOKE ALL ON FUNCTION public.can_access_notification(text, text) FROM PUBLIC, anon, authenticated;
DROP FUNCTION public.can_access_notification(text, text);
