import 'dart:async';

import 'package:flutter/material.dart';

import '../providers/app_state.dart';
import '../services/app_control_service.dart';
import '../widgets/fast_app_logo.dart';

class AppMaintenanceGate extends StatefulWidget {
  final AppState appState;
  final Widget child;
  final Future<void> Function() onAdminLogin;

  const AppMaintenanceGate({
    super.key,
    required this.appState,
    required this.child,
    required this.onAdminLogin,
  });

  @override
  State<AppMaintenanceGate> createState() => _AppMaintenanceGateState();
}

class _AppMaintenanceGateState extends State<AppMaintenanceGate>
    with WidgetsBindingObserver {
  AppRuntimeControl? _control;
  Timer? _pollTimer;
  bool _loading = false;
  bool _verificationFailed = false;
  bool _allowAdminLoginRoute = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    _pollTimer = Timer.periodic(
      const Duration(seconds: 12),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    if (_loading) return;
    _loading = true;
    try {
      final result = await AppControlService.fetch();
      if (!mounted) return;
      setState(() {
        _control = result;
        _verificationFailed = false;
      });
    } catch (error) {
      // Fail closed: an unverified customer session must not bypass maintenance.
      if (mounted) {
        setState(() {
          _control = null;
          _verificationFailed = true;
        });
      }
      debugPrint('تعذر تحديث حالة الصيانة: $error');
    } finally {
      _loading = false;
    }
  }

  Future<void> _openAdminLogin() async {
    setState(() => _allowAdminLoginRoute = true);
    try {
      await widget.onAdminLogin();
    } finally {
      if (mounted) {
        setState(() => _allowAdminLoginRoute = false);
      }
    }
  }

  String _formatAdenTime(DateTime value) {
    final aden = value.toUtc().add(const Duration(hours: 3));
    final day = aden.day.toString().padLeft(2, '0');
    final month = aden.month.toString().padLeft(2, '0');
    final hour = aden.hour.toString().padLeft(2, '0');
    final minute = aden.minute.toString().padLeft(2, '0');
    return '$day/$month/' + aden.year.toString() + ' - $hour:$minute';
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.appState,
      builder: (context, _) {
        final locked = AppControlService.shouldBlockCustomerAccess(
          isAdmin: widget.appState.isAdminLoggedIn,
          adminLoginRouteAllowed: _allowAdminLoginRoute,
          control: _control,
        );

        if (!locked) return widget.child;
        final control = _control;

        return Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            Positioned.fill(
              child: Material(
                color: const Color(0xFF0B1118),
                child: SafeArea(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(26),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 480),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 112,
                              height: 112,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.amber.withValues(alpha: 0.10),
                                border: Border.all(
                                  color: Colors.amber.withValues(alpha: 0.35),
                                ),
                              ),
                              child: const FastAppLogo(
                                iconSize: 80,
                                textSize: 0,
                                padding: EdgeInsets.zero,
                              ),
                            ),
                            const SizedBox(height: 28),
                            const Text(
                              'FAST Delivery',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 25,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              _verificationFailed
                                  ? 'تعذر التحقق من حالة الخدمة'
                                  : control == null
                                      ? 'جارٍ التحقق من حالة الخدمة'
                                      : 'التطبيق متوقف مؤقتاً',
                              style: TextStyle(
                                color: Colors.amber,
                                fontSize: 19,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 14),
                            Text(
                              control?.maintenanceMessage ??
                                  (_verificationFailed
                                      ? 'تعذر الاتصال بالخادم للتحقق من حالة التطبيق. حفاظاً على سلامة الطلبات، تم إيقاف الوصول مؤقتاً. تحقق من اتصال الإنترنت ثم أعد المحاولة.'
                                      : 'يرجى الانتظار حتى يتم التحقق من حالة الخدمة.'),
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white70,
                                height: 1.7,
                                fontSize: 14,
                              ),
                            ),
                            if (control?.endsAt != null) ...[
                              const SizedBox(height: 22),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 12,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.06),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: 0.10),
                                  ),
                                ),
                                child: Column(
                                  children: [
                                    const Text(
                                      'موعد العودة المتوقع بتوقيت اليمن',
                                      style: TextStyle(
                                        color: Colors.white54,
                                        fontSize: 12,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      _formatAdenTime(control!.endsAt!),
                                      style: const TextStyle(
                                        color: Colors.amber,
                                        fontSize: 18,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(height: 26),
                            OutlinedButton.icon(
                              onPressed: _openAdminLogin,
                              icon: const Icon(Icons.admin_panel_settings),
                              label: const Text('دخول المشرف'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                side: BorderSide(
                                  color: Colors.white.withValues(alpha: 0.35),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                  vertical: 13,
                                ),
                              ),
                            ),
                            const SizedBox(height: 14),
                            TextButton.icon(
                              onPressed: () => unawaited(_refresh()),
                              icon: const Icon(Icons.refresh, size: 18),
                              label: const Text('تحقق من حالة الخدمة'),
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.white54,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
