# FAST Delivery Taiz

## Technology

- **Flutter / Dart** for Android and Web.
- **Supabase** for database, authentication, Realtime, and hosted Edge Functions.
- **Firebase Cloud Messaging (FCM)** for Android push notifications.
- No standalone Node.js server is part of this project. The old Express prototype has been removed and `BACKEND_URL` is disabled. The app talks to Supabase and Supabase Edge Functions directly.
- Supabase Edge Functions run in Supabase's Deno environment; they are not a separately managed Node.js server.

## Android application identity

- Android `applicationId`: `com.maeen.fast_delivery`.
- Firebase Android package in `google-services.json`: `com.maeen.fast_delivery`.
- Do not change the applicationId when building an update to the existing Play Store app.
- Current Flutter version string: `1.0.6+6`. Verify that the new Android versionCode exceeds the highest version already uploaded to Google Play before publishing.

## Build configuration

The Codemagic configuration is at the repository root in `codemagic.yaml`, with `working_directory: Fast`.

Workflow ID: `fast-delivery-full-build`.

Artifacts:
- `Fast/build/app/outputs/flutter-apk/app-debug.apk`
- `Fast/build/app/outputs/flutter-apk/app-release.apk`
- `Fast/build/app/outputs/bundle/release/app-release.aab`
- `Fast/build/web/`

The workflow runs Flutter analysis and tests, then builds Debug APK, signed Release APK, signed Release AAB, and Flutter Web.

## Google Play signing

Codemagic is configured to request the signing identity `fast_delivery_upload`. The build verifies that the release APK and AAB use the expected certificate SHA-1:

`48A054B01FDDA3BE8F27906B5C338411E8B97545`

This fingerprint is pinned in the repository configuration; it is not a live inspection of the Play Console account. Compare it with the **Upload key certificate SHA-1** shown in Play Console before publishing.

Never send the keystore file or passwords in chat or commit them to GitHub. Keep the keystore in Codemagic Code signing identities or configure GitHub Actions Secrets:
- `ANDROID_KEYSTORE_BASE64`
- `ANDROID_KEYSTORE_PASSWORD`
- `ANDROID_KEY_ALIAS`
- `ANDROID_KEY_PASSWORD`

GitHub Actions no longer creates a temporary fallback signing key. Without the real signing secrets, it builds Debug/Web and publishes a release-signing notice instead of creating misleading Play Store release artifacts.

## Firebase Messaging

Android uses `firebase_core` and `firebase_messaging`. The Supabase Edge Function responsible for server-side push delivery is `send-fcm-push`, which uses Firebase Cloud Messaging HTTP v1. There is no OneSignal Flutter dependency in `pubspec.yaml`.

A successful Flutter Web compile does not enable browser push notifications. Web push still requires Firebase Web app options and a VAPID key from Firebase Console.

## Additional configuration

- Google Maps screens may require `MAPS_API_KEY` with Maps SDK for Android and Maps JavaScript API enabled.
- Product image upload supports Flutter Web using bytes rather than depending on `dart:io File`.
- `Fast/supabase/archive/standalone_api_schema_reference.sql` is a historical reference only. Do not apply it to the current Supabase project; the live app schema is managed by the current Supabase migrations.

## Local builds

Run from the `Fast` directory containing `pubspec.yaml`:

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
flutter build apk --release
flutter build appbundle --release
flutter build web --release
```

A local Release build requires a private `android/key.properties` and the correct keystore. Do not commit signing credentials to Git.
