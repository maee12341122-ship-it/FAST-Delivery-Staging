-- Rename the notification delivery endpoint to reflect the actual provider: Firebase Cloud Messaging.
-- The previous slug was only a legacy name; the implementation uses FCM HTTP v1.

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
    url := v_supabase_url || '/functions/v1/send-fcm-push',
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

ALTER FUNCTION public.dispatch_notification_push_from_vault()
  SET search_path TO public, vault, net, pg_temp;
