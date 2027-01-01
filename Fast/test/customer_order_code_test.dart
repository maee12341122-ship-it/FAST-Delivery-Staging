import 'package:flutter_test/flutter_test.dart';
import 'package:fast/utils/customer_order_code.dart';

void main() {
  group('customer order reference privacy', () {
    test('uses the persisted random tracking code, not the internal sequence', () {
      const internalId = '824';
      const publicCode = 'A1B2C3D4E5F60718293A4B5C';
      final order = <String, dynamic>{'id': internalId, 'tracking_code': publicCode};

      expect(customerOrderTrackingCode(order), publicCode);
      expect(customerOrderTrackingLabel(order), publicCode);
      expect(customerOrderTrackingLabel(order), isNot(contains(internalId)));
    });

    test('never falls back to a sequential order id when a code is absent', () {
      final order = <String, dynamic>{'id': 82, 'tracking_code': null};

      expect(customerOrderTrackingCode(order), isEmpty);
      expect(customerOrderTrackingLabel(order), 'رمز التتبع غير متاح');
    });

    test('rejects malformed or sequential tracking values', () {
      expect(customerOrderTrackingCode({'id': 82, 'tracking_code': '82'}), isEmpty);
      expect(customerOrderTrackingCode({'id': 82, 'tracking_code': 'not-a-code'}), isEmpty);
    });
  });
}
