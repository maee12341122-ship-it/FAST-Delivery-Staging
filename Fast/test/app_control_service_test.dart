import 'package:flutter_test/flutter_test.dart';
import 'package:fast/services/app_control_service.dart';

void main() {
  group('AppRuntimeControl maintenance gate', () {
    test('fails closed until server state is verified', () {
      expect(
        AppControlService.shouldBlockCustomerAccess(
          isAdmin: false,
          adminLoginRouteAllowed: false,
          control: null,
        ),
        isTrue,
      );
    });

    test('allows the administrator and admin login route during maintenance', () {
      final control = AppRuntimeControl(
        maintenanceEnabled: true,
        maintenanceActive: true,
        maintenanceMessage: 'صيانة',
      );
      expect(
        AppControlService.shouldBlockCustomerAccess(
          isAdmin: true,
          adminLoginRouteAllowed: false,
          control: control,
        ),
        isFalse,
      );
      expect(
        AppControlService.shouldBlockCustomerAccess(
          isAdmin: false,
          adminLoginRouteAllowed: true,
          control: control,
        ),
        isFalse,
      );
    });

    test('blocks customers when verified maintenance is active', () {
      final control = AppRuntimeControl(
        maintenanceEnabled: true,
        maintenanceActive: true,
        maintenanceMessage: 'صيانة',
      );
      expect(
        AppControlService.shouldBlockCustomerAccess(
          isAdmin: false,
          adminLoginRouteAllowed: false,
          control: control,
        ),
        isTrue,
      );
    });
  });

  group('AppRuntimeControl maintenance schedule', () {
    final start = DateTime.utc(2027, 1, 1, 18);
    final end = DateTime.utc(2027, 1, 1, 20);

    test('does not close before the scheduled start', () {
      expect(
        AppRuntimeControl.isMaintenanceActiveAt(
          enabled: true,
          startsAt: start,
          endsAt: end,
          now: start.subtract(const Duration(seconds: 1)),
        ),
        isFalse,
      );
    });

    test('closes at the exact start and remains closed before the end', () {
      expect(
        AppRuntimeControl.isMaintenanceActiveAt(
          enabled: true,
          startsAt: start,
          endsAt: end,
          now: start,
        ),
        isTrue,
      );
      expect(
        AppRuntimeControl.isMaintenanceActiveAt(
          enabled: true,
          startsAt: start,
          endsAt: end,
          now: end.subtract(const Duration(seconds: 1)),
        ),
        isTrue,
      );
    });

    test('automatically reopens at the exact end', () {
      expect(
        AppRuntimeControl.isMaintenanceActiveAt(
          enabled: true,
          startsAt: start,
          endsAt: end,
          now: end,
        ),
        isFalse,
      );
    });

    test('supports immediate indefinite maintenance', () {
      expect(
        AppRuntimeControl.isMaintenanceActiveAt(
          enabled: true,
          startsAt: null,
          endsAt: null,
          now: start,
        ),
        isTrue,
      );
    });

    test('disabled maintenance never blocks the application', () {
      expect(
        AppRuntimeControl.isMaintenanceActiveAt(
          enabled: false,
          startsAt: null,
          endsAt: null,
          now: start,
        ),
        isFalse,
      );
    });
  });
}
