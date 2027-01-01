# FAST Delivery Taiz — Flutter + Supabase + Firebase Messaging

## التقنية المعتمدة

- **Flutter / Dart** لتطبيق Android والويب.
- **Supabase** لقاعدة البيانات والمصادقة وRealtime وEdge Functions.
- **Firebase Cloud Messaging (FCM)** لإشعارات Android.
- لا يوجد خادم Node.js مستقل في هذا المشروع. تم حذف نموذج Express القديم وتعطيل عنوان `BACKEND_URL`; التطبيق يتعامل مباشرة مع Supabase وSupabase Edge Functions.
- وظائف Supabase Edge Functions تعمل داخل بيئة Supabase (Deno)، وليست خادم Node.js مستقلًا.

## هوية تطبيق Android

- Android `applicationId`: `com.maeen.fast_delivery`.
- Firebase Android package في `google-services.json`: `com.maeen.fast_delivery`.
- **لا تغيّر applicationId** عند بناء تحديث للتطبيق المنشور على Google Play.
- إصدار Flutter الحالي: `1.0.6+6`. تأكد أن `versionCode` في Google Play أقل من رقم البناء الجديد قبل رفع AAB؛ يجب أن يكون رقم البناء أعلى من آخر إصدار مرفوع.

## ملفات البناء

ملف Codemagic موجود في جذر مستودع GitHub: `codemagic.yaml`، ويحدد `working_directory: Fast`.

Workflow: `fast-delivery-full-build`

النواتج:
- `Fast/build/app/outputs/flutter-apk/app-debug.apk` — APK Debug للتجربة.
- `Fast/build/app/outputs/flutter-apk/app-release.apk` — APK Release موقّع.
- `Fast/build/app/outputs/bundle/release/app-release.aab` — AAB Release للنشر.
- `Fast/build/web/` — ملفات Flutter Web.

البناء ينفذ `flutter analyze` والاختبارات ثم يجهّز Debug APK وRelease APK وRelease AAB والويب.

## توقيع Google Play

يستخدم Codemagic هوية التوقيع المحفوظة لديه باسم `fast_delivery_upload`. يتحقق ملف البناء من أن بصمة شهادة التوقيع تطابق:

`48A054B01FDDA3BE8F27906B5C338411E8B97545`

هذا تحقق من بصمة الشهادة المسجلة داخل إعدادات المشروع، وليس فحصًا مباشرًا لحساب Play Console. قارنها مع **Upload key certificate SHA-1** في Play Console قبل رفع التحديث.

لا ترسل ملف keystore أو كلمات مروره في المحادثة، ولا ترفعها إلى GitHub. اتركها في Code signing identities في Codemagic أو خزّن القيم اللازمة في GitHub Actions Secrets:
- `ANDROID_KEYSTORE_BASE64`
- `ANDROID_KEYSTORE_PASSWORD`
- `ANDROID_KEY_ALIAS`
- `ANDROID_KEY_PASSWORD`

GitHub Actions لا يستخدم مفتاحًا مؤقتًا بديلًا. إذا لم تكن أسرار التوقيع مضبوطة، سيبني Debug/Web فقط ويظهر إشعار بأن Release يحتاج إعداد التوقيع.

## Firebase Messaging

تطبيق Android يستخدم `firebase_core` و`firebase_messaging`. وظيفة Supabase المسؤولة عن إرسال الإشعارات اسمها `send-fcm-push`، وتستخدم Firebase Cloud Messaging HTTP v1. لا توجد حزمة OneSignal في `pubspec.yaml`.

إشعارات المتصفح Web ليست مفعّلة بمجرد نجاح تجميع الويب؛ تفعيلها يحتاج إعداد Firebase Web app options ومفتاح VAPID من Firebase Console.

## إعدادات إضافية

- خرائط Google: شاشة لوحة التوصيل تستخدم `google_maps_flutter`. قد تحتاج إلى `MAPS_API_KEY` في إعدادات البناء مع تفعيل Maps SDK for Android وMaps JavaScript API.
- صور المنتجات: يدعم المشروع تجميع Flutter Web باستخدام bytes بدل الاعتماد على `dart:io File` في مسار رفع الصور.
- ملف `Fast/supabase/archive/standalone_api_schema_reference.sql` محفوظ كمرجع تاريخي فقط. **لا تنفّذه** على قاعدة بيانات Supabase الحالية؛ مخطط التطبيق الفعلي تديره ملفات Supabase migrations الحالية.

## بناء محلي

من داخل مجلد `Fast` الذي يحتوي `pubspec.yaml`:

```bash
flutter --version
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
flutter build apk --release
flutter build appbundle --release
flutter build web --release
```

لبناء Release محليًا تحتاج ملف `android/key.properties` ومفتاح keystore الصحيح، أو استخدم Codemagic بهوية التوقيع المحفوظة. لا تحفظ ملف التوقيع داخل Git.
