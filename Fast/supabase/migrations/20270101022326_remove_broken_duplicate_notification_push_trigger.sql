-- Keep the existing push_on_notification_insert trigger, which targets the
-- deployed send-onesignal-push function. Remove the duplicate trigger whose
-- function body contained placeholder project URL and service key values.
DROP TRIGGER IF EXISTS trg_send_fcm_on_notification ON public.notifications;
