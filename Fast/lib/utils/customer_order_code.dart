/// Customer-safe order reference helpers.
String customerOrderTrackingCode(Map<String, dynamic> order) {
  final code = (order['tracking_code'] ?? '').toString().trim().toUpperCase();
  return RegExp(r'^[A-F0-9]{24}$').hasMatch(code) ? code : '';
}

String customerOrderTrackingLabel(Map<String, dynamic> order) {
  final code = customerOrderTrackingCode(order);
  return code.isEmpty ? 'رمز التتبع غير متاح' : code;
}
