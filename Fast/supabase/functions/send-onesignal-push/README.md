# Push notification Edge Function

Deployed slug: `send-onesignal-push`

The Supabase gateway must keep `verify_jwt = true`. The handler additionally requires the verified JWT claim `role = service_role`, so ordinary anonymous or signed-in clients cannot send arbitrary push notifications.

Required Supabase function secrets:
- `SUPABASE_URL`
- `SUPABASE_SERVICE_ROLE_KEY`
- `FIREBASE_SERVICE_ACCOUNT_JSON` (or the legacy `FIREBASE_SERVICE_ACCOUNT` name)

Database notification inserts are dispatched by the single `push_on_notification_insert` trigger. Its service-role credential is stored in Supabase Vault, not in the trigger definition. The Flutter client must not invoke this function directly.
