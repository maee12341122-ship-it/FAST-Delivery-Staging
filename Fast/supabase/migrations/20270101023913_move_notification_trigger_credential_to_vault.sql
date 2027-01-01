-- Move the existing service-role authorization out of trigger arguments
-- and into Supabase Vault without returning or printing the credential.
SELECT vault.create_secret(
  (
    SELECT (regexp_match(encode(tgargs, 'escape'), 'Bearer ([A-Za-z0-9._-]+)'))[1]
    FROM pg_trigger
    WHERE tgname = 'push_on_notification_insert'
      AND tgrelid = 'public.notifications'::regclass
    LIMIT 1
  ),
  'fcm_service_role_authorization',
  'Authorization credential for the notifications database push trigger.'
)
WHERE NOT EXISTS (
  SELECT 1 FROM vault.secrets WHERE name = 'fcm_service_role_authorization'
);

CREATE OR REPLACE FUNCTION public.dispatch_notification_push_from_vault()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO public, vault, net, pg_temp
AS $function$
DECLARE
  v_service_key text;
  v_supabase_url text := 'https://pzokmpthkpuofrntufyp.supabase.co';
BEGIN
  SELECT decrypted_secret
    INTO v_service_key
  FROM vault.decrypted_secrets
  WHERE name = 'fcm_service_role_authorization'
  LIMIT 1;

  IF COALESCE(v_service_key, '') = '' THEN
    RAISE WARNING 'Notification push skipped because Vault credential is unavailable.';
    RETURN NEW;
  END IF;

  PERFORM net.http_post(
    url := v_supabase_url || '/functions/v1/send-onesignal-push',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || v_service_key,
      'apikey', v_service_key
    ),
    body := jsonb_build_object(
      'target_role', NEW.recipient_role,
      'recipient_role', NEW.recipient_role,
      'recipient_type', NEW.recipient_role,
      'recipient_id', NEW.recipient_id,
      'title', NEW.title,
      'body', NEW.body,
      'event_type', COALESCE(NEW.event_type, 'general'),
      'order_id', COALESCE(NEW.order_id, ''),
      'chat_id', COALESCE(NEW.chat_id, ''),
      'data', COALESCE(NEW.additional_data, '{}'::jsonb)
    )
  );

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS push_on_notification_insert ON public.notifications;
CREATE TRIGGER push_on_notification_insert
  AFTER INSERT ON public.notifications
  FOR EACH ROW
  EXECUTE FUNCTION public.dispatch_notification_push_from_vault();

ALTER FUNCTION public.dispatch_notification_push_from_vault()
  SET search_path TO public, vault, net, pg_temp;
