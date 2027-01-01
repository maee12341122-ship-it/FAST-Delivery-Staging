# Firebase Cloud Messaging (FCM) push delivery

This Supabase Edge Function sends push notifications through **Firebase Cloud Messaging HTTP v1**.

- Deployed slug: `send-fcm-push`
- Runtime: Supabase Edge Functions (Deno)
- Credential: `FIREBASE_SERVICE_ACCOUNT_JSON` (or the existing legacy secret name `FIREBASE_SERVICE_ACCOUNT`)
- Firebase scope: `https://www.googleapis.com/auth/firebase.messaging`
- Delivery endpoint: `https://fcm.googleapis.com/v1/projects/{project_id}/messages:send`

This function does not use OneSignal. Keep the Firebase service-account JSON in Supabase Function Secrets only; never commit it to GitHub.
