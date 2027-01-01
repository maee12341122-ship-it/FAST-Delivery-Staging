import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/app_control_service.dart';

class AdminControlCenterScreen extends StatefulWidget {
  const AdminControlCenterScreen({super.key});

  @override
  State<AdminControlCenterScreen> createState() =>
      _AdminControlCenterScreenState();
}

class _AdminControlCenterScreenState extends State<AdminControlCenterScreen> {
  final _maintenanceMessageController = TextEditingController(
    text: 'نعتذر لكم، التطبيق متوقف مؤقتاً لأعمال الصيانة والتحسين. سنعود للعمل في أقرب وقت.',
  );
  final _noticeTitleController = TextEditingController();
  final _noticeBodyController = TextEditingController();

  AppRuntimeControl? _control;
  List<Map<String, dynamic>> _broadcastHistory = <Map<String, dynamic>>[];
  DateTime _startAt = _adenNow().add(const Duration(minutes: 20));
  DateTime _endAt = _adenNow().add(const Duration(hours: 2));
  String _audience = 'all';
  bool _loading = true;
  bool _savingMaintenance = false;
  bool _sendingNotice = false;

  static DateTime _adenNow() {
    final now = DateTime.now().toUtc().add(const Duration(hours: 3));
    return DateTime(now.year, now.month, now.day, now.hour, now.minute);
  }

  static DateTime _adenWallTimeToUtc(DateTime value) {
    return DateTime.utc(
      value.year,
      value.month,
      value.day,
      value.hour,
      value.minute,
    ).subtract(const Duration(hours: 3));
  }

  static DateTime _utcToAdenWallTime(DateTime value) {
    final aden = value.toUtc().add(const Duration(hours: 3));
    return DateTime(
      aden.year,
      aden.month,
      aden.day,
      aden.hour,
      aden.minute,
    );
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadControl());
  }

  @override
  void dispose() {
    _maintenanceMessageController.dispose();
    _noticeTitleController.dispose();
    _noticeBodyController.dispose();
    super.dispose();
  }

  Future<void> _loadControl() async {
    try {
      final results = await Future.wait<dynamic>([
        AppControlService.fetch(),
        AppControlService.fetchBroadcastHistory(),
      ]);
      final result = results[0] as AppRuntimeControl;
      final history = results[1] as List<Map<String, dynamic>>;
      if (!mounted) return;
      setState(() {
        _control = result;
        _broadcastHistory = history;
        if (result.maintenanceMessage.trim().isNotEmpty) {
          _maintenanceMessageController.text = result.maintenanceMessage;
        }
        if (result.startsAt != null) {
          _startAt = _utcToAdenWallTime(result.startsAt!);
        }
        if (result.endsAt != null) {
          _endAt = _utcToAdenWallTime(result.endsAt!);
        }
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showMessage('تعذر تحميل حالة التطبيق: $error', isError: true);
    }
  }

  Future<DateTime?> _pickDateTime(DateTime initial) async {
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2025),
      lastDate: DateTime(2035),
      helpText: 'اختر التاريخ',
    );
    if (date == null || !mounted) return null;

    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
      helpText: 'اختر الساعة',
    );
    if (time == null) return null;

    return DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
  }

  String _formatAdenTime(DateTime value) {
    final aden = _utcToAdenWallTime(value);
    final day = aden.day.toString().padLeft(2, '0');
    final month = aden.month.toString().padLeft(2, '0');
    final hour = aden.hour.toString().padLeft(2, '0');
    final minute = aden.minute.toString().padLeft(2, '0');
    return '$day/$month/' + aden.year.toString() + '  $hour:$minute';
  }

  void _showMessage(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.red.shade800 : Colors.green.shade800,
      ),
    );
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
  }) async {
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            backgroundColor: const Color(0xFF20242B),
            title: Text(title, style: const TextStyle(color: Colors.amber)),
            content: Text(
              message,
              style: const TextStyle(color: Colors.white70, height: 1.5),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('تراجع'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                  foregroundColor: Colors.white,
                ),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _saveMaintenance({
    required bool enabled,
    DateTime? startsAt,
    DateTime? endsAt,
  }) async {
    if (_savingMaintenance) return;
    final message = _maintenanceMessageController.text.trim();
    if (enabled && message.isEmpty) {
      _showMessage('اكتب رسالة الصيانة التي ستظهر للمستخدمين.', isError: true);
      return;
    }

    setState(() => _savingMaintenance = true);
    try {
      final updated = await AppControlService.updateMaintenance(
        enabled: enabled,
        message: message,
        startsAt: startsAt,
        endsAt: endsAt,
      );
      if (!mounted) return;
      setState(() => _control = updated);
      _showMessage(
        enabled
            ? (startsAt == null
                ? 'تم تفعيل وضع الصيانة فوراً وإرسال تنبيه للمستخدمين.'
                : 'تم حفظ جدول الصيانة وإرسال إشعار مسبق للمستخدمين.')
            : 'تم فتح التطبيق وإرسال إشعار عودة الخدمة.',
      );
    } catch (error) {
      _showMessage('تعذر تحديث حالة التطبيق: $error', isError: true);
    } finally {
      if (mounted) setState(() => _savingMaintenance = false);
    }
  }

  Future<void> _closeImmediately() async {
    final confirmed = await _confirm(
      title: 'إغلاق التطبيق فوراً',
      message:
          'سيتم إيقاف استخدام التطبيق للعملاء والمندوبين مباشرة، مع إبقاء صلاحية المشرف. هل تريد المتابعة؟',
      action: 'إغلاق الآن',
    );
    if (!confirmed || !mounted) return;
    await _saveMaintenance(enabled: true);
  }

  Future<void> _scheduleMaintenance() async {
    final startUtc = _adenWallTimeToUtc(_startAt);
    final endUtc = _adenWallTimeToUtc(_endAt);
    if (!endUtc.isAfter(startUtc)) {
      _showMessage('موعد إعادة الفتح يجب أن يكون بعد موعد الإغلاق.', isError: true);
      return;
    }
    if (!startUtc.isAfter(DateTime.now().toUtc())) {
      _showMessage('اختر موعد إغلاق قادماً بتوقيت اليمن.', isError: true);
      return;
    }
    final confirmed = await _confirm(
      title: 'جدولة الصيانة',
      message:
          'سيبدأ الإغلاق في ' + _formatAdenTime(startUtc) +
          '، وستعود الخدمة تلقائياً في ' + _formatAdenTime(endUtc) +
          '. سيتم إرسال تنبيه مسبق للمستخدمين.',
      action: 'حفظ الجدول',
    );
    if (!confirmed || !mounted) return;
    await _saveMaintenance(
      enabled: true,
      startsAt: startUtc,
      endsAt: endUtc,
    );
  }

  Future<void> _reopenApplication() async {
    if (_savingMaintenance) return;
    final confirmed = await _confirm(
      title: 'إعادة فتح التطبيق',
      message: 'سيتم إلغاء وضع الصيانة وإعادة السماح باستخدام خدمات التطبيق.',
      action: 'إعادة الفتح',
    );
    if (!confirmed || !mounted) return;
    await _saveMaintenance(enabled: false);
  }

  Future<void> _sendBroadcast() async {
    if (_sendingNotice) return;
    final title = _noticeTitleController.text.trim();
    final body = _noticeBodyController.text.trim();
    if (title.isEmpty || body.isEmpty) {
      _showMessage('اكتب عنوان الإشعار ونص الرسالة أولاً.', isError: true);
      return;
    }
    final confirmed = await _confirm(
      title: 'تأكيد إرسال الإشعار',
      message:
          'سيتم إنشاء إشعار داخل التطبيق وإطلاق إشعار Push للأجهزة المسجلة ضمن الفئة المحددة. الإرسال يشمل الأجهزة المحلية والخارجية.',
      action: 'إرسال الإشعار',
    );
    if (!confirmed || !mounted) return;

    setState(() => _sendingNotice = true);
    try {
      final count = await AppControlService.sendBroadcast(
        audience: _audience,
        title: title,
        body: body,
      );
      if (!mounted) return;
      final history = await AppControlService.fetchBroadcastHistory();
      if (!mounted) return;
      setState(() => _broadcastHistory = history);
      _showMessage('تم إنشاء الإشعار لـ $count مستلماً وإدخاله في مسار FCM.');
      _noticeTitleController.clear();
      _noticeBodyController.clear();
    } catch (error) {
      _showMessage('تعذر إرسال الإشعار: $error', isError: true);
    } finally {
      if (mounted) setState(() => _sendingNotice = false);
    }
  }

  Widget _sectionCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget child,
  }) {
    return Card(
      color: const Color(0xFF1D232B),
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.07)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: Colors.amber, size: 23),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            child,
          ],
        ),
      ),
    );
  }

  Widget _dateTimeTile({
    required String label,
    required DateTime value,
    required VoidCallback onTap,
    required IconData icon,
  }) {
    final day = value.day.toString().padLeft(2, '0');
    final month = value.month.toString().padLeft(2, '0');
    final year = value.year.toString();
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    final dateLabel = '$day/$month/$year  $hour:$minute';

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
      tileColor: const Color(0xFF121820),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      leading: Icon(icon, color: Colors.amber),
      title: Text(label, style: const TextStyle(color: Colors.white70)),
      subtitle: Text(
        dateLabel,
        style: const TextStyle(
          color: Colors.amber,
          fontWeight: FontWeight.bold,
        ),
      ),
      trailing: const Icon(Icons.edit_calendar, color: Colors.white54),
      onTap: onTap,
    );
  }

  @override
  Widget build(BuildContext context) {
    final control = _control;
    final statusText = control == null
        ? 'لم يتم تحميل الحالة'
        : control.maintenanceActive
            ? 'التطبيق مغلق للصيانة'
            : control.maintenanceEnabled && control.startsAt != null
                ? 'الصيانة مجدولة ولم تبدأ بعد'
                : control.maintenanceEnabled && control.endsAt != null
                    ? 'انتهى موعد الصيانة والتطبيق مفتوح'
                    : 'التطبيق يعمل بشكل طبيعي';

    final statusColor = control?.maintenanceActive == true
        ? Colors.redAccent
        : Colors.greenAccent;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: const Color(0xFF10151B),
        appBar: AppBar(
          backgroundColor: const Color(0xFF1B222B),
          title: const Text(
            'مركز التحكم والإشعارات',
            style: TextStyle(color: Colors.white, fontSize: 17),
          ),
          iconTheme: const IconThemeData(color: Colors.white),
          actions: [
            IconButton(
              onPressed: _loading ? null : _loadControl,
              icon: const Icon(Icons.refresh),
              tooltip: 'تحديث الحالة',
            ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator(color: Colors.amber))
            : ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  Container(
                    padding: const EdgeInsets.all(16),
                    margin: const EdgeInsets.only(bottom: 16),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1D232B),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: statusColor.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          control?.maintenanceActive == true
                              ? Icons.pause_circle_filled
                              : Icons.check_circle,
                          color: statusColor,
                          size: 32,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'الحالة الحالية',
                                style: TextStyle(
                                  color: Colors.white54,
                                  fontSize: 11,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                statusText,
                                style: TextStyle(
                                  color: statusColor,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 15,
                                ),
                              ),
                              if (control?.endsAt != null) ...[
                                const SizedBox(height: 4),
                                Text(
                                  'موعد الفتح: ' +
                                      _formatAdenTime(control!.endsAt!) +
                                      ' بتوقيت اليمن',
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  _sectionCard(
                    icon: Icons.campaign_outlined,
                    title: 'إرسال إشعار عام',
                    subtitle:
                        'رسائل إدارية عاجلة أو إعلانات تصل للأجهزة المسجلة محلياً وخارجياً.',
                    child: Column(
                      children: [
                        DropdownButtonFormField<String>(
                          value: _audience,
                          dropdownColor: const Color(0xFF202832),
                          style: const TextStyle(color: Colors.white),
                          decoration: const InputDecoration(
                            labelText: 'الفئة المستهدفة',
                            labelStyle: TextStyle(color: Colors.white60),
                            border: OutlineInputBorder(),
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 'all',
                              child: Text('جميع المستخدمين'),
                            ),
                            DropdownMenuItem(
                              value: 'customers',
                              child: Text('العملاء فقط'),
                            ),
                            DropdownMenuItem(
                              value: 'couriers',
                              child: Text('المندوبون فقط'),
                            ),
                            DropdownMenuItem(
                              value: 'admins',
                              child: Text('المشرفون فقط'),
                            ),
                          ],
                          onChanged: _sendingNotice
                              ? null
                              : (value) {
                                  if (value != null) {
                                    setState(() => _audience = value);
                                  }
                                },
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _noticeTitleController,
                          maxLength: 100,
                          style: const TextStyle(color: Colors.white),
                          decoration: const InputDecoration(
                            labelText: 'عنوان الإشعار',
                            labelStyle: TextStyle(color: Colors.white60),
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: _noticeBodyController,
                          maxLength: 1500,
                          minLines: 3,
                          maxLines: 5,
                          style: const TextStyle(color: Colors.white),
                          decoration: const InputDecoration(
                            labelText: 'نص الإشعار',
                            alignLabelWithHint: true,
                            labelStyle: TextStyle(color: Colors.white60),
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: _sendingNotice ? null : _sendBroadcast,
                            style: FilledButton.styleFrom(
                              backgroundColor: Colors.amber,
                              foregroundColor: Colors.black,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                            ),
                            icon: _sendingNotice
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.black,
                                    ),
                                  )
                                : const Icon(Icons.send),
                            label: Text(
                              _sendingNotice ? 'جارٍ الإرسال...' : 'إرسال للجمهور المحدد',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'يحفظ النظام نسخة داخل الإشعارات ويبدأ إرسال Push عبر FCM. عدد المستلمين يعني السجلات التي أُنشئت، وليس ضمان وصول كل جهاز.',
                          style: TextStyle(
                            color: Colors.white38,
                            fontSize: 10,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  _sectionCard(
                    icon: Icons.history,
                    title: 'سجل الإشعارات المرسلة',
                    subtitle:
                        'آخر الإشعارات العامة التي أنشأتها لوحة المشرف وعدد سجلات المستلمين.',
                    child: _broadcastHistory.isEmpty
                        ? const Text(
                            'لا توجد إشعارات عامة سابقة.',
                            style: TextStyle(color: Colors.white54),
                          )
                        : Column(
                            children: _broadcastHistory.map((item) {
                              final audience = (item['audience'] ?? 'all').toString();
                              final count = (item['recipient_count'] ?? 0).toString();
                              final createdRaw = item['created_at']?.toString() ?? '';
                              final created = DateTime.tryParse(createdRaw);
                              var adenLabel = 'وقت غير معروف';
                              if (created != null) {
                                final aden = created.toUtc().add(
                                  const Duration(hours: 3),
                                );
                                final day = aden.day.toString().padLeft(2, '0');
                                final month = aden.month.toString().padLeft(2, '0');
                                final hour = aden.hour.toString().padLeft(2, '0');
                                final minute = aden.minute.toString().padLeft(2, '0');
                                adenLabel = '$day/$month/' +
                                    aden.year.toString() + ' $hour:$minute';
                              }
                              final audienceLabel = switch (audience) {
                                'customers' => 'العملاء',
                                'couriers' => 'المندوبون',
                                'admins' => 'المشرفون',
                                _ => 'الجميع',
                              };
                              return Container(
                                width: double.infinity,
                                margin: const EdgeInsets.only(bottom: 8),
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF121820),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            (item['title'] ?? '').toString(),
                                            style: const TextStyle(
                                              color: Colors.amber,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          '$count مستلم',
                                          style: const TextStyle(
                                            color: Colors.greenAccent,
                                            fontSize: 11,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      (item['body'] ?? '').toString(),
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                        height: 1.4,
                                      ),
                                    ),
                                    const SizedBox(height: 7),
                                    Text(
                                      '$audienceLabel • $adenLabel بتوقيت اليمن',
                                      style: const TextStyle(
                                        color: Colors.white38,
                                        fontSize: 10,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            }).toList(),
                          ),
                  ),
                  _sectionCard(
                    icon: Icons.build_circle_outlined,
                    title: 'التحكم في الصيانة وفتح التطبيق',
                    subtitle:
                        'الإغلاق الفوري أو تحديد موعد إغلاق وموعد عودة تلقائية. المشرف يستطيع الدخول أثناء الصيانة.',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        TextField(
                          controller: _maintenanceMessageController,
                          maxLength: 500,
                          minLines: 2,
                          maxLines: 4,
                          style: const TextStyle(color: Colors.white),
                          decoration: const InputDecoration(
                            labelText: 'رسالة الصيانة التي ستظهر للمستخدمين',
                            alignLabelWithHint: true,
                            labelStyle: TextStyle(color: Colors.white60),
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        _dateTimeTile(
                          label: 'موعد إغلاق التطبيق',
                          value: _startAt,
                          icon: Icons.schedule,
                          onTap: () async {
                            final picked = await _pickDateTime(_startAt);
                            if (picked != null && mounted) {
                              setState(() => _startAt = picked);
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                        _dateTimeTile(
                          label: 'موعد إعادة فتح التطبيق',
                          value: _endAt,
                          icon: Icons.lock_open,
                          onTap: () async {
                            final picked = await _pickDateTime(_endAt);
                            if (picked != null && mounted) {
                              setState(() => _endAt = picked);
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'جميع المواعيد أعلاه بتوقيت اليمن (UTC+3). عند بلوغ موعد الفتح، يعود التطبيق تلقائياً دون الحاجة إلى فتح لوحة المشرف.',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.48),
                            fontSize: 11,
                            height: 1.5,
                          ),
                        ),
                        const SizedBox(height: 14),
                        FilledButton.icon(
                          onPressed: _savingMaintenance
                              ? null
                              : _scheduleMaintenance,
                          style: FilledButton.styleFrom(
                            backgroundColor: Colors.amber,
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(vertical: 13),
                          ),
                          icon: const Icon(Icons.event_available),
                          label: const Text(
                            'جدولة الإغلاق والفتح التلقائي',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed:
                              _savingMaintenance ? null : _closeImmediately,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.redAccent,
                            side: const BorderSide(color: Colors.redAccent),
                            padding: const EdgeInsets.symmetric(vertical: 13),
                          ),
                          icon: const Icon(Icons.power_settings_new),
                          label: const Text('إغلاق فوري للطوارئ'),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed:
                              _savingMaintenance ? null : _reopenApplication,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.greenAccent,
                            side: const BorderSide(color: Colors.greenAccent),
                            padding: const EdgeInsets.symmetric(vertical: 13),
                          ),
                          icon: const Icon(Icons.lock_open),
                          label: const Text('إلغاء الصيانة وفتح التطبيق الآن'),
                        ),
                        if (_savingMaintenance) ...[
                          const SizedBox(height: 12),
                          const LinearProgressIndicator(color: Colors.amber),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
