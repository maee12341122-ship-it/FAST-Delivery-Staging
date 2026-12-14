import 'package:flutter/material.dart';

class AppConstants {
  // اللون الذهبي الأساسي لتصميم التطبيق الفاخر 🌟
  static const Color gold = Color(0xFFFFD700);

  // الألوان الثابتة للخلفيات
  static const Color darkBackground = Color(0xFF121212);
  static const Color surfaceColor = Color(0xFF1E1E1E);

  // رابط الخادم الأساسي الموحد (يتم تعديله إلى رابط الإنتاج السحابي عند النشر النهائي)
  static const String baseUrl = 'https://your-node-backend-url.com/api';

  // روابط مطلوبة من Google Play (ضع رابط صفحتيك هنا أو مرّرها عند البناء:
  // --dart-define=PRIVACY_URL=https://... --dart-define=DELETE_ACCOUNT_URL=https://...)
  // إن تُركت فارغة تختفي الأزرار الخاصة بها من التطبيق.
  static const String privacyPolicyUrl =
      String.fromEnvironment('PRIVACY_URL', defaultValue: '');
  static const String accountDeletionUrl =
      String.fromEnvironment('DELETE_ACCOUNT_URL', defaultValue: '');

  // أوقات الدوام الرسمي
  static const int openingHour = 11; // 11 صباحاً
  static const int closingHour = 22; // 10 مساءً

  // مفاتيح التخزين المحلي (SharedPreferences)
  static const String acceptedTermsKey = 'ACCEPTED_TERMS';
  static const String hoursStartKey = 'HOURS_START';
}

// تصنيفات الأقسام والمنتجات لتجنب خطأ Undefined name
class ProductCategories {
  static const String restaurants = 'المطاعم';
  static const String groceries = 'البقالات';
  static const String vegetables = 'الخضار والفواكه';
  static const String produce = 'الخضار والفواكه';
  static const String pharmacy = 'الصيدلية الآمنة';
  static const String gifts = 'هدايا واكسسوارات';
  static const String others = 'أخرى';
}
