// ملف: lib/services/location_service.dart (الخطوة 3 - محسّن للأداء والبطارية)
import 'package:geolocator/geolocator.dart';

class LocationService {
  /// جلب الموقع الحالي بدقة عالية مع التحقق الكامل من الأذونات والـ GPS
  Future<Position> getCurrentPosition() async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      throw StateError('خدمة الموقع GPS مغلقة. يرجى تفعيلها من إعدادات الهاتف 📍');
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }

    if (permission == LocationPermission.denied) {
      throw StateError('لم تقم بمنح إذن الوصول للموقع للتطبيق ❌');
    }

    if (permission == LocationPermission.deniedForever) {
      throw StateError('تم رفض إذن الموقع نهائياً. يرجى فتحه يدوياً من إعدادات التطبيق ⚙️');
    }

    return await Geolocator.getCurrentPosition(
      desiredAccuracy: LocationAccuracy.best,
      timeLimit: const Duration(seconds: 15),
    );
  }

  /// بث موقع المندوب أثناء الطلبات النشطة فقط لتوفير البطارية والبيانات
  Stream<Position> watchActiveCourierPosition({
    int distanceFilterMeters = 25,
  }) {
    const settings = LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 25,
    );
    return Geolocator.getPositionStream(locationSettings: settings);
  }
}
