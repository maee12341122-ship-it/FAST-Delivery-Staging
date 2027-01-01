import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../providers/app_state.dart';
import 'order_time_helper.dart';
import 'order_tracking_screen.dart';
import 'chat_screen.dart';
import 'notifications_screen.dart';
import 'admin/admin_products_screen.dart';
import 'admin/admin_reports_screen.dart';
import 'admin/admin_control_center_screen.dart';
import 'home_screen.dart';
import '../utils/order_text_utils.dart';

class _AdminOrderLineItem {
  final String name;
  final String quantityText;
  final String priceText;

  const _AdminOrderLineItem({
    required this.name,
    required this.quantityText,
    required this.priceText,
  });
}

class _AdminOrderSectionGroup {
  final String sectionTitle;
  final String sectionKind;
  final List<_AdminOrderLineItem> items;

  const _AdminOrderSectionGroup({
    required this.sectionTitle,
    required this.sectionKind,
    required this.items,
  });
}

String formatUnifiedOrderCode(dynamic rawOrderId, {bool isAdmin = false}) {
  final cleanId = (rawOrderId ?? '').toString().trim();
  if (cleanId.isEmpty) return 'طلب';

  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  int hash = 2166136261;
  for (final codeUnit in cleanId.codeUnits) {
    hash ^= codeUnit;
    hash = (hash * 16777619) & 0x7fffffff;
  }

  final buf = StringBuffer();
  int current = hash;
  for (int i = 0; i < 4; i++) {
    buf.write(chars[current % chars.length]);
    current ~/= chars.length;
    if (current == 0) current = hash + (i + 1) * 31;
  }

  final unifiedCode = buf.toString();
  if (isAdmin) {
    return '#$unifiedCode (#$cleanId)';
  }
  return '#$unifiedCode';
}

class AdminScreen extends StatefulWidget {
  const AdminScreen({super.key});

  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen>
    with SingleTickerProviderStateMixin {
  int _selectedNavIndex = 0;
  late final TabController _ordersTabController;

  final Map<String, TextEditingController> _feeControllers = {};
  final Map<String, String> _selectedCouriersForOrder = {};
  final Set<String> _pricingOrderIds = {};
  final Set<String> _settlingCourierKeys = {};
  late final TextEditingController _startHourController;
  late final TextEditingController _endHourController;
  bool _hoursControllersInitialized = false;
  bool _isRedirectingUnauthorized = false;

  String _ordersPeriodFilter = 'all'; // all, today, custom
  DateTime? _customStartDate;
  DateTime? _customEndDate;

  @override
  void initState() {
    super.initState();
    _ordersTabController = TabController(length: 3, vsync: this);
    _startHourController = TextEditingController(text: '8');
    _endHourController = TextEditingController(text: '23');

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = context.read<AppState>();
      if (!_hoursControllersInitialized) {
        _startHourController.text = appState.startHour.toString();
        _endHourController.text = appState.endHour.toString();
        _hoursControllersInitialized = true;
      }
      unawaited(_verifyAdminSecurity());
      appState.listenToCouriersRealtime();
      unawaited(appState.fetchCourierAverages());
      unawaited(appState.fetchCouriersFromSupabase());
      if (appState.orders.isEmpty) {
        unawaited(appState.fetchOrders());
      }
    });
  }

  Future<void> _verifyAdminSecurity() async {
    try {
      final appState = context.read<AppState>();
      final session = Supabase.instance.client.auth.currentSession;

      if (session != null &&
          session.user.appMetadata['role']?.toString() == 'admin') {
        appState.isAdminLoggedIn = true;
        appState.listenToCouriersRealtime();
        unawaited(appState.fetchCouriersFromSupabase());
        return;
      }

      final currentPhone = appState.userProfile?['phone']?.toString() ?? '';

      if (currentPhone.isEmpty && !appState.isAdminLoggedIn) {
        _kickOutUnauthorizedUser('جلسة غير صالحة، يرجى تسجيل الدخول مجدداً ⚠️');
        return;
      }

      if (appState.isAdminLoggedIn) {
        appState.listenToCouriersRealtime();
        unawaited(appState.fetchCouriersFromSupabase());
        return;
      }

      var cleanPhone = currentPhone.replaceAll(' ', '');
      if (cleanPhone.startsWith('+967')) cleanPhone = cleanPhone.substring(4);
      if (cleanPhone.startsWith('0')) cleanPhone = cleanPhone.substring(1);
      if (cleanPhone.startsWith('967')) cleanPhone = cleanPhone.substring(3);
      final formattedPhone = '+967$cleanPhone';

      final adminRes = await Supabase.instance.client
          .from('admins')
          .select('id, username, phone')
          .or('phone.eq.$cleanPhone,phone.eq.$formattedPhone')
          .maybeSingle();

      if (adminRes == null) {
        _kickOutUnauthorizedUser(
            'عذراً، لا تمتلك صلاحيات مشرف للوصول إلى هذه اللوحة 🚫');
      } else {
        appState.isAdminLoggedIn = true;
        appState.listenToCouriersRealtime();
        unawaited(appState.fetchCouriersFromSupabase());
      }
    } catch (e) {
      debugPrint('❌ خطأ في التحقق الأمني للأدمن: $e');
    }
  }

  void _kickOutUnauthorizedUser(String message) {
    if (!mounted || _isRedirectingUnauthorized) return;
    _isRedirectingUnauthorized = true;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const HomeScreen()),
      (route) => false,
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red),
    );
  }

  @override
  void dispose() {
    _ordersTabController.dispose();
    _startHourController.dispose();
    _endHourController.dispose();
    for (final controller in _feeControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  bool _isStoreCurrentlyOpen(AppState appState) {
    return appState.isStoreOpen ||
        OrderTimeHelper.isWithinStoreHours(
          appState.startHour,
          appState.endHour,
        );
  }

  bool _isCourierPricedCategoryOrder(AppState appState, Map order) {
    return appState.orderHasUnpricedItems(order);
  }

  String _getArabicStatus(AppState appState, String status) {
    return appState.getArabicStatus(status);
  }

  String _resolveCourierStatus(AppState appState, Map courier) {
    if (!_isStoreCurrentlyOpen(appState)) return 'غير مداوم';
    return appState.resolveCourierEffectiveStatus(
      Map<String, dynamic>.from(courier),
      appState.orders,
    );
  }

  bool _isCourierBusy(AppState appState, Map courier) {
    return _resolveCourierStatus(appState, courier) == 'مشغول';
  }

  bool _isCourierCheckedInToday(AppState appState, Map courier) {
    if (!_isStoreCurrentlyOpen(appState)) return false;
    return appState.isCourierCheckedInToday(Map<String, dynamic>.from(courier));
  }

  String _cleanOrderAddress(Map order) {
    final rawAddr = order['address']?.toString().trim() ?? '';
    if (rawAddr.isEmpty) return 'غير محدد';
    final cleaned = rawAddr
        .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
        .replaceAll(
            RegExp(r'\(\s*[+-]?\d+(?:\.\d+)?\s*,\s*[+-]?\d+(?:\.\d+)?\s*\)'),
            '')
        .replaceAll(RegExp(r'\s+-\s*$'), '')
        .trim();
    return cleaned.isNotEmpty ? cleaned : 'غير محدد';
  }

  String _classifySectionKind(String rawSectionTitle) {
    final lower = rawSectionTitle.toLowerCase();
    if (lower.contains('حلو') ||
        lower.contains('كيك') ||
        lower.contains('معجن') ||
        lower.contains('sweet')) {
      return 'sweets';
    }
    if (lower.contains('مطعم') ||
        lower.contains('مشاو') ||
        lower.contains('بروست') ||
        lower.contains('وجب') ||
        lower.contains('restaurant')) {
      return 'restaurant';
    }
    return 'store';
  }

  IconData _sectionIcon(String kind) {
    switch (kind) {
      case 'sweets':
        return Icons.cake_rounded;
      case 'restaurant':
        return Icons.restaurant_rounded;
      default:
        return Icons.storefront_rounded;
    }
  }

  List<_AdminOrderSectionGroup> _parseOrderSections(Map order) {
    final raw = OrderTextUtils.normalizeItemsDescription((order[
                'items_description'] ??
            order['items_desc'] ??
            order['itemsDesc'] ??
            '')
        .toString());
    if (raw.isEmpty) return const [];

    // اسم المطعم المحفوظ في الطلب يُستخدم عند غياب وسم المطعم داخل الصنف.
    final String orderStoreName =
        (order['restaurant_name'] ?? '').toString().trim();
    final String defaultSectionName = (orderStoreName.isNotEmpty &&
            orderStoreName != 'طلب خاص' &&
            orderStoreName != 'المطعم')
        ? orderStoreName
        : 'الأصناف المطلوبة';

    // إصلاح: كان الوصف يُقصّ عند أول " — " فتضيع تفاصيل الصنف (الوصف: ...)
    // وكل الأصناف التي بعده في الطلبات غير المسعّرة. الآن نقسّم الأصناف أولاً
    // (الفاصل " / " بين الأصناف) ثم نعالج تفاصيل كل صنف على حدة.
    final List<String> tokens = raw
        .split(RegExp(r'\s+/\s+|\n+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    final Map<String, List<_AdminOrderLineItem>> grouped = {};
    final Map<String, String> kindsBySection = {};
    final List<String> sectionOrder = [];

    for (var token in tokens) {
      String sectionName = defaultSectionName;

      // تفاصيل الصنف التي كتبها العميل: "... — الوصف: ... (السعر يحدد لاحقاً ...) x1"
      String itemDetails = '';
      final detailsMatch = RegExp(
        r'\s+—\s+الوصف\s*:\s*(.*?)(?=\s*\(\s*(?:السعر\s*)?يحدد|\s+[x×X]\s*\d|\s*$)',
        dotAll: true,
      ).firstMatch(token);
      if (detailsMatch != null) {
        itemDetails = (detailsMatch.group(1) ?? '').trim();
        token = token.replaceRange(detailsMatch.start, detailsMatch.end, '');
      }
      // أي " — ملاحظة" قديمة في آخر الصنف تُهمل كما كان سابقاً.
      token = token.split(' — ').first.trim();

      final bracketMatch = RegExp(r'\[([^\]]+)\]').firstMatch(token);
      if (bracketMatch != null) {
        final inside = (bracketMatch.group(1) ?? '').trim();
        if (inside.isNotEmpty && inside != 'طلب خاص') {
          sectionName = inside;
        }
        token = token.replaceAll(RegExp(r'\[[^\]]+\]\s*'), '').trim();
      } else {
        final storeMatch = RegExp(
          r'^(مطعم\s+[^:\-–—(]+|قسم\s+[^:\-–—(]+|حلويات\s+[^:\-–—(]+)\s*[:\-–—]\s*(.+)$',
        ).firstMatch(token);
        if (storeMatch != null) {
          sectionName = (storeMatch.group(1) ?? sectionName).trim();
          token = (storeMatch.group(2) ?? token).trim();
        }
      }

      if (token.isEmpty) continue;

      String qtyText = '1';
      String working = token;

      final xMatch = RegExp(
        r'(?:\(|×|x|X)\s*(\d+(?:\.\d+)?)\s*\)?',
      ).firstMatch(working);
      if (xMatch != null) {
        qtyText = (xMatch.group(1) ?? '1').trim();
        working = working
            .replaceAll(
              RegExp(r'\s*(?:\(|×|x|X)\s*\d+(?:\.\d+)?\s*\)?'),
              ' ',
            )
            .trim();
      } else {
        final leadQtyMatch = RegExp(r'^(\d+(?:\.\d+)?)\s*[-–—]\s*(.+)$')
            .firstMatch(working);
        if (leadQtyMatch != null) {
          qtyText = (leadQtyMatch.group(1) ?? '1').trim();
          working = (leadQtyMatch.group(2) ?? working).trim();
        }
      }

      String priceText = '';
      final isVariable = working.contains('يحدد') ||
          working.contains('متغير') ||
          raw.contains('السعر يحدد لاحقاً من المندوب');

      final priceMatch = RegExp(
        r'\(\s*([0-9][0-9,\.]*\s*(?:ر\.ي|ريال)?)\s*\)',
      ).allMatches(working).toList();
      if (priceMatch.isNotEmpty) {
        final lastPrice = priceMatch.last;
        priceText = (lastPrice.group(1) ?? '').trim();
        working =
            working.replaceRange(lastPrice.start, lastPrice.end, '').trim();
      }

      working = working
          .replaceAll(
              RegExp(
                  r'\(?\s*(?:السعر\s*)?يحدده?\s*(?:لاحقاً\s*)?(?:من\s*)?المندوب\s*\)?'),
              '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .replaceAll(RegExp(r'^[-–—/,\s]+|[-–—/,\s]+$'), '')
          .trim();

      if (working.isEmpty) continue;

      if (priceText.isEmpty && isVariable) {
        priceText = 'يحدده المندوب';
      }

      if (!grouped.containsKey(sectionName)) {
        grouped[sectionName] = [];
        kindsBySection[sectionName] = _classifySectionKind(sectionName);
        sectionOrder.add(sectionName);
      }

      grouped[sectionName]!.add(
        _AdminOrderLineItem(
          name: itemDetails.isNotEmpty ? '$working\n📝 $itemDetails' : working,
          quantityText: qtyText,
          priceText: priceText,
        ),
      );
    }

    return sectionOrder
        .map(
          (sec) => _AdminOrderSectionGroup(
            sectionTitle: sec,
            sectionKind: kindsBySection[sec] ?? 'store',
            items: grouped[sec] ?? const [],
          ),
        )
        .where((g) => g.items.isNotEmpty)
        .toList();
  }

  Widget _buildStructuredAdminItemsView(Map order) {
    final sections = _parseOrderSections(order);
    if (sections.isEmpty) {
      return const Text(
        'بدون وصف',
        style: TextStyle(color: Colors.amberAccent, fontSize: 12),
      );
    }

    int serial = 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '🛒 تفاصيل الطلب:',
          style: TextStyle(
              color: Colors.amberAccent,
              fontSize: 12,
              fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        ...sections.map((group) {
          final accent = group.sectionKind == 'restaurant'
              ? Colors.orangeAccent
              : (group.sectionKind == 'sweets'
                  ? Colors.pinkAccent
                  : Colors.amber);
          return Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: accent.withValues(alpha: 0.35)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(_sectionIcon(group.sectionKind),
                        color: accent, size: 15),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        group.sectionTitle,
                        style: TextStyle(
                          color: accent,
                          fontSize: 11.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    Text(
                      '${group.items.length} صنف',
                      style: TextStyle(color: accent, fontSize: 10.5),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                ...group.items.map((item) {
                  final idx = serial++;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Container(
                          width: 20,
                          height: 20,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            '$idx',
                            style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 10.5,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            item.name,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'الكمية: ${item.quantityText}',
                          style: const TextStyle(
                            color: Colors.amberAccent,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        if (item.priceText.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Text(
                            item.priceText,
                            style: TextStyle(
                              color: item.priceText.contains('مندوب')
                                  ? Colors.orangeAccent
                                  : Colors.greenAccent,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ],
                    ),
                  );
                }),
              ],
            ),
          );
        }),
      ],
    );
  }

  void _openAdminChatPicker(BuildContext context, String orderId) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          orderId: orderId,
          userRole: 'admin',
          targetChat: 'unified_order_chat',
        ),
      ),
    );
  }

  String? _extractOrderIdFromText(String text) {
    final match = RegExp(r'(?:طلب|#)\s*(\d+)').firstMatch(text);
    return (match != null && match.groupCount >= 1) ? match.group(1) : null;
  }

  void _handleAdminNotificationTap(
      BuildContext context, Map<String, dynamic> notification) {
    final Map<String, dynamic> nestedData = <String, dynamic>{};
    for (final key in ['data', 'additionalData', 'payload']) {
      if (notification[key] is Map) {
        nestedData.addAll(Map<String, dynamic>.from(notification[key] as Map));
      }
    }
    final Map<String, dynamic> merged = <String, dynamic>{
      ...notification,
      ...nestedData,
    };

    final String title = (merged['title'] ?? '').toString().trim();
    final String body =
        (merged['body'] ?? merged['message'] ?? '').toString().trim();
    final String notifType = (merged['type'] ??
            merged['event_type'] ??
            merged['screen'] ??
            merged['route'] ??
            merged['target'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();

    final String? chatId = (merged['chat_id'] ??
            merged['chatId'] ??
            merged['room_id'] ??
            merged['roomId'])
        ?.toString()
        .trim();

    final String? orderId = (merged['order_id'] ??
            merged['orderId'] ??
            merged['related_id'] ??
            _extractOrderIdFromText('$title $body'))
        ?.toString()
        .trim();

    final bool isChat = notifType.contains('chat') ||
        notifType.contains('message') ||
        (chatId != null && chatId.isNotEmpty) ||
        title.contains('رسالة جديدة') ||
        body.contains('رسالة جديدة');

    if (isChat &&
        ((orderId != null && orderId.isNotEmpty) ||
            (chatId != null && chatId.isNotEmpty))) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ChatScreen(
            orderId: (orderId != null && orderId.isNotEmpty) ? orderId : chatId!,
            userRole: 'admin',
            targetChat: (merged['target_chat']?.toString().trim().isNotEmpty ==
                    true)
                ? merged['target_chat'].toString().trim()
                : 'unified_order_chat',
          ),
        ),
      );
      return;
    }

    if (orderId != null && orderId.isNotEmpty) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) => OrderTrackingScreen(orderIdParam: orderId),
        ),
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const NotificationsScreen()),
    );
  }

  void _showAddOrEditBannerDialog(
    BuildContext context,
    AppState appState,
    Map<String, dynamic>? banner,
  ) {
    final titleController =
        TextEditingController(text: banner?['title']?.toString() ?? '');
    final subtitleController =
        TextEditingController(text: banner?['subtitle']?.toString() ?? '');
    final codeController =
        TextEditingController(text: banner?['code']?.toString() ?? '');

    showDialog(
      context: context,
      builder: (dialogContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          title: Text(
            banner == null
                ? 'إضافة بنر ترويجي جديد 📢'
                : 'تعديل البنر الترويجي ✏️',
            style: const TextStyle(color: Colors.amber),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleController,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                    labelText: 'عنوان البنر',
                    labelStyle: TextStyle(color: Colors.grey)),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: subtitleController,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                    labelText: 'الوصف أو التفاصيل',
                    labelStyle: TextStyle(color: Colors.grey)),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: codeController,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                    labelText: 'كود الخصم (اختياري)',
                    labelStyle: TextStyle(color: Colors.grey)),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.amber),
              onPressed: () async {
                if (titleController.text.trim().isNotEmpty) {
                  try {
                    if (banner == null) {
                      await Supabase.instance.client
                          .from('promo_banners')
                          .insert({
                        'title': titleController.text.trim(),
                        'subtitle': subtitleController.text.trim(),
                        'code': codeController.text.trim(),
                        'is_active': true,
                      });
                    } else {
                      await Supabase.instance.client
                          .from('promo_banners')
                          .update({
                        'title': titleController.text.trim(),
                        'subtitle': subtitleController.text.trim(),
                        'code': codeController.text.trim(),
                      }).eq('id', banner['id']);
                    }
                    if (!dialogContext.mounted) return;
                    Navigator.pop(dialogContext);
                    if (mounted) setState(() {});
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('تم حفظ البنر بنجاح ✅')));
                    }
                  } catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('تعذر حفظ البنر: $e')),
                      );
                    }
                  }
                }
              },
              child: const Text('حفظ',
                  style: TextStyle(
                      color: Colors.black, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        titleController.dispose();
        subtitleController.dispose();
        codeController.dispose();
      });
    });
  }

  void _showBannersManagementDialog(BuildContext context, AppState appState) {
    showDialog(
      context: context,
      builder: (dialogContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            title: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('إدارة البنرات الترويجية 📢',
                    style: TextStyle(
                        color: Colors.amber,
                        fontSize: 16,
                        fontWeight: FontWeight.bold)),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.amber,
                      foregroundColor: Colors.black),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('إضافة بنر'),
                  onPressed: () {
                    Navigator.pop(dialogContext);
                    _showAddOrEditBannerDialog(context, appState, null);
                  },
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 400,
              child: FutureBuilder<List<dynamic>>(
                future: Supabase.instance.client
                    .from('promo_banners')
                    .select()
                    .order('id', ascending: false),
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(
                        child: CircularProgressIndicator(color: Colors.amber));
                  }
                  final banners = snapshot.data ?? [];
                  if (banners.isEmpty) {
                    return const Center(
                        child: Text('لا توجد بنرات مضافة حالياً 📭',
                            style: TextStyle(color: Colors.grey)));
                  }

                  return ListView.builder(
                    shrinkWrap: true,
                    itemCount: banners.length,
                    itemBuilder: (context, index) {
                      final banner = banners[index];
                      return Card(
                        color: const Color(0xFF121212),
                        margin: const EdgeInsets.symmetric(vertical: 6),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: BorderSide(
                                color: Colors.amber.withValues(alpha: 0.3))),
                        child: ListTile(
                          title: Text(banner['title']?.toString() ?? '',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold)),
                          subtitle: Text(
                              '${banner['subtitle'] ?? ''}\nكود الخصم: ${banner['code'] ?? "لا يوجد"}',
                              style: const TextStyle(
                                  color: Colors.grey, fontSize: 12)),
                          isThreeLine: true,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: const Icon(Icons.edit,
                                    color: Colors.blueAccent, size: 20),
                                onPressed: () {
                                  Navigator.pop(dialogContext);
                                  _showAddOrEditBannerDialog(
                                      context, appState, banner);
                                },
                              ),
                              IconButton(
                                icon: const Icon(Icons.delete,
                                    color: Colors.redAccent, size: 20),
                                onPressed: () async {
                                  await Supabase.instance.client
                                      .from('promo_banners')
                                      .delete()
                                      .eq('id', banner['id']);
                                  setDialogState(() {});
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                            content:
                                                Text('تم حذف البنر بنجاح 🗑️')));
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showRestaurantRatingsDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (BuildContext dialogContext) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Row(
              children: [
                Icon(Icons.star, color: Colors.amber),
                SizedBox(width: 8),
                Text('تقييمات وملاحظات المطاعم الشهرية ⭐',
                    style: TextStyle(color: Colors.amber, fontSize: 16)),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 400,
              child: FutureBuilder<List<dynamic>>(
                future: Supabase.instance.client
                    .from('ratings_and_reviews')
                    .select(
                        'id, order_id, customer_phone, target_id, rating, comment, created_at')
                    .eq('target_type', 'restaurant')
                    .order('created_at', ascending: false),
                builder: (BuildContext context,
                    AsyncSnapshot<List<dynamic>> snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(
                        child: CircularProgressIndicator(color: Colors.amber));
                  }
                  if (snapshot.hasError) {
                    return const Center(
                        child: Text('تعذر جلب تقييمات المطاعم حالياً',
                            style: TextStyle(color: Colors.grey)));
                  }

                  final List<dynamic> listData = snapshot.data ?? [];
                  if (listData.isEmpty) {
                    return const Center(
                        child: Text('لا توجد تقييمات مطاعم مسجلة حتى الآن 📭',
                            style: TextStyle(color: Colors.grey)));
                  }

                  return ListView.builder(
                    itemCount: listData.length,
                    itemBuilder: (BuildContext context, int index) {
                      final dynamic item = listData[index];
                      final Map<String, dynamic> r =
                          item is Map<String, dynamic> ? item : {};
                      final targetLabel =
                          (r['target_id'] ?? 'مطعم').toString().trim();
                      final commentText =
                          (r['comment'] ?? '').toString().trim();

                      return Card(
                        color: const Color(0xFF121212),
                        margin: const EdgeInsets.symmetric(vertical: 6),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(
                              color: Colors.amber.withValues(alpha: 0.3)),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(12.0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    '🍽️ $targetLabel',
                                    style: const TextStyle(
                                        color: Colors.amber,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 15),
                                  ),
                                  Row(
                                    children: [
                                      const Icon(Icons.star,
                                          color: Colors.amber, size: 18),
                                      const SizedBox(width: 4),
                                      Text(
                                        '${r['rating'] ?? 0}',
                                        style: const TextStyle(
                                            color: Colors.white,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 15),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '💬 الملاحظة: ${commentText.isNotEmpty ? commentText : 'بدون تعليق'}',
                                style: const TextStyle(
                                    color: Colors.white70, fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showCourierReviewsAdminDialog(
    BuildContext context,
    AppState appState,
    String courierId,
    String courierName,
    double avgRating,
    int totalRatings,
  ) {
    final reviews = appState.getCourierReviewsList(
      courierId: courierId,
      courierName: courierName,
    );

    showDialog(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.amber.withValues(alpha: 0.45)),
          ),
          title: Row(
            children: [
              const Icon(Icons.star_rounded, color: Colors.amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  totalRatings > 0
                      ? 'تقييمات $courierName: ${avgRating.toStringAsFixed(1)} ⭐ ($totalRatings)'
                      : 'تقييمات $courierName',
                  style: const TextStyle(
                    color: Colors.amber,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 320,
            child: reviews.isEmpty
                ? const Center(
                    child: Text(
                      'لا توجد تقييمات مسجلة لهذا المندوب حتى الآن 📭',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey, fontSize: 13),
                    ),
                  )
                : ListView.builder(
                    itemCount: reviews.length,
                    itemBuilder: (_, idx) {
                      final r = reviews[idx];
                      final rVal =
                          double.tryParse(r['rating']?.toString() ?? '0') ??
                              0.0;
                      final comment = (r['comment'] ?? '').toString().trim();
                      final orderRef = (r['order_id'] ?? '').toString().trim();
                      return Card(
                        color: const Color(0xFF121212),
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        child: ListTile(
                          leading: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.amber.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '${rVal.toStringAsFixed(1)} ⭐',
                              style: const TextStyle(
                                color: Colors.amber,
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          title: Text(
                            comment.isNotEmpty
                                ? comment
                                : 'تقييم بدون تعليق إضافي',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                            ),
                          ),
                          subtitle: orderRef.isNotEmpty
                              ? Text(
                                  'طلب ${formatUnifiedOrderCode(orderRef, isAdmin: true)}',
                                  style: const TextStyle(
                                    color: Colors.white54,
                                    fontSize: 11,
                                  ),
                                )
                              : null,
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إغلاق', style: TextStyle(color: Colors.amber)),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _settleCourierSafely({
    required BuildContext context,
    required AppState appState,
    required String courierName,
    required List unsettledOrders,
    required double totalCourierEarnings,
    required double adminCommission,
    required double netCourierEarnings,
  }) async {
    final orderIds = unsettledOrders
        .map((o) => o['id'])
        .where((id) => id != null)
        .toList();

    await appState.settleCourierEarnings(courierName);

    if (orderIds.isNotEmpty) {
      await Supabase.instance.client
          .from('orders')
          .update({'is_settled': true}).inFilter('id', orderIds);
      await appState.fetchOrders();
    }

    if (mounted) {
      setState(() {});
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              'تم تصفير حساب المندوب $courierName بنجاح ✅ (صافي العمولة لك: ${adminCommission.toStringAsFixed(0)} ر.ي)'),
          backgroundColor: Colors.green[700],
        ),
      );
    }
  }

  Widget _buildCouriersManagement(AppState appState) {
    final couriers = appState.couriers;
    if (couriers.isEmpty) {
      return const Center(
          child: Text('لا يوجد مناديب مسجلين حالياً 🛵',
              style: TextStyle(color: Colors.grey)));
    }

    return RefreshIndicator(
      color: Colors.amber,
      onRefresh: () async {
        await appState.fetchCouriersFromSupabase();
        await appState.fetchCourierAverages();
      },
      child: ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: couriers.length,
        itemBuilder: (context, index) {
          final courierMap = Map<String, dynamic>.from(couriers[index]);
          final courierId = courierMap['id']?.toString().trim() ?? '';
          final courierName = courierMap['name']?.toString().trim() ??
              courierMap['full_name']?.toString().trim() ??
              '';
          final courierKey =
              courierId.isNotEmpty ? courierId : '$courierName-$index';
          final isSettlingThis = _settlingCourierKeys.contains(courierKey);
          final isBusy = _isCourierBusy(appState, courierMap);
          final isCheckedIn = _isCourierCheckedInToday(appState, courierMap);

          final ratingInfo = appState.getCourierRatingInfo(
            courierId: courierId,
            courierName: courierName,
          );
          final double avgRating =
              double.tryParse(ratingInfo?['avg']?.toString() ?? '0.0') ?? 0.0;
          final int totalRatings =
              int.tryParse(ratingInfo?['total']?.toString() ?? '0') ?? 0;

          final courierUnsettledOrders = appState.orders.where((o) {
            final assigned = o['assigned_courier']?.toString().trim() ?? '';
            final name = o['courier_name']?.toString().trim() ?? '';
            final isDelivered =
                o['status']?.toString().trim() == 'delivered';
            final isSettled = o['is_settled'] == true;
            return (assigned == courierName || name == courierName) &&
                isDelivered &&
                !isSettled;
          }).toList();

          var totalCourierEarnings = 0.0;
          for (final order in courierUnsettledOrders) {
            totalCourierEarnings += _parseDouble(order['delivery_fee']);
          }

          final adminCommission = totalCourierEarnings * 0.20;
          final netCourierEarnings = totalCourierEarnings - adminCommission;

          return Card(
            color: const Color(0xFF1E1E1E),
            margin: const EdgeInsets.symmetric(vertical: 8),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: Colors.amber.withValues(alpha: 0.4)),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.two_wheeler,
                              color: Colors.amber, size: 24),
                          const SizedBox(width: 10),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                  courierName.isNotEmpty
                                      ? courierName
                                      : 'مندوب',
                                  style: const TextStyle(
                                      color: Colors.amber,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16)),
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: !isCheckedIn
                                          ? Colors.red.withValues(alpha: 0.18)
                                          : isBusy
                                              ? Colors.orange
                                                  .withValues(alpha: 0.2)
                                              : Colors.green
                                                  .withValues(alpha: 0.2),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      !isCheckedIn
                                          ? 'غير مداوم اليوم'
                                          : isBusy
                                              ? 'مشغول بطلب'
                                              : 'متاح',
                                      style: TextStyle(
                                        color: !isCheckedIn
                                            ? Colors.redAccent
                                            : isBusy
                                                ? Colors.orangeAccent
                                                : Colors.greenAccent,
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                  InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: () => _showCourierReviewsAdminDialog(
                                      context,
                                      appState,
                                      courierId,
                                      courierName,
                                      avgRating,
                                      totalRatings,
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 2),
                                      decoration: BoxDecoration(
                                        color:
                                            Colors.amber.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                            color: Colors.amber
                                                .withValues(alpha: 0.45)),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(Icons.star_rounded,
                                              color: Colors.amber, size: 14),
                                          const SizedBox(width: 3),
                                          Text(
                                            totalRatings > 0
                                                ? '${avgRating.toStringAsFixed(1)} ($totalRatings)'
                                                : 'لا يوجد',
                                            style: const TextStyle(
                                              color: Colors.amber,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.green.withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.green),
                            ),
                            child: Text(
                                '📞 ${courierMap['phone'] ?? 'غير متوفر'}',
                                style: const TextStyle(
                                    color: Colors.greenAccent,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold)),
                          ),
                          const SizedBox(width: 8),
                          IconButton(
                            icon: isSettlingThis
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.redAccent),
                                  )
                                : const Icon(Icons.delete_sweep,
                                    color: Colors.redAccent, size: 24),
                            tooltip: 'تصفير الحساب والعمولات',
                            onPressed: isSettlingThis
                                ? null
                                : () {
                                    showDialog(
                                      context: context,
                                      builder: (ctx) => Directionality(
                                        textDirection: TextDirection.rtl,
                                        child: AlertDialog(
                                          backgroundColor:
                                              const Color(0xFF1E1E1E),
                                          title: const Text(
                                              'تصفير حساب المندوب ⚠️',
                                              style: TextStyle(
                                                  color: Colors.amber,
                                                  fontSize: 16)),
                                          content: Text(
                                              'هل أنت متأكد من رغبتك في تصفير حساب العمولة والطلبات للمندوب "$courierName"؟\n\n• صافي لك (20%): ${adminCommission.toStringAsFixed(0)} ر.ي\n• صافي المندوب (80%): ${netCourierEarnings.toStringAsFixed(0)} ر.ي',
                                              style: const TextStyle(
                                                  color: Colors.white70,
                                                  fontSize: 13)),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx),
                                              child: const Text('إلغاء',
                                                  style: TextStyle(
                                                      color: Colors.grey)),
                                            ),
                                            ElevatedButton(
                                              style: ElevatedButton.styleFrom(
                                                  backgroundColor:
                                                      Colors.redAccent,
                                                  foregroundColor:
                                                      Colors.white),
                                              onPressed: () async {
                                                Navigator.pop(ctx);
                                                if (mounted) {
                                                  setState(() =>
                                                      _settlingCourierKeys
                                                          .add(courierKey));
                                                }
                                                try {
                                                  await _settleCourierSafely(
                                                    context: context,
                                                    appState: appState,
                                                    courierName: courierName,
                                                    unsettledOrders:
                                                        courierUnsettledOrders,
                                                    totalCourierEarnings:
                                                        totalCourierEarnings,
                                                    adminCommission:
                                                        adminCommission,
                                                    netCourierEarnings:
                                                        netCourierEarnings,
                                                  );
                                                } catch (e) {
                                                  if (context.mounted) {
                                                    ScaffoldMessenger.of(
                                                            context)
                                                        .showSnackBar(
                                                      SnackBar(
                                                        content: Text(e
                                                            .toString()
                                                            .replaceAll(
                                                                'Exception: ',
                                                                '')),
                                                        backgroundColor:
                                                            Colors.orange,
                                                      ),
                                                    );
                                                  }
                                                } finally {
                                                  if (mounted) {
                                                    setState(() =>
                                                        _settlingCourierKeys
                                                            .remove(
                                                                courierKey));
                                                  }
                                                }
                                              },
                                              child: const Text(
                                                  'نعم، تصفير الحساب'),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                          ),
                        ],
                      ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _buildStatColumn(
                          'طلبات غير مسوية',
                          '${courierUnsettledOrders.length} طلب',
                          Colors.white70),
                      _buildStatColumn(
                          'إجمالي التوصيل',
                          '${totalCourierEarnings.toStringAsFixed(0)} ر.ي',
                          Colors.amber),
                      _buildStatColumn(
                          'صافي المندوب (80%)',
                          '${netCourierEarnings.toStringAsFixed(0)} ر.ي',
                          Colors.greenAccent),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: Colors.amber.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          '💰 الصافي لك بعد خصم العمولة (20%):',
                          style: TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                              fontWeight: FontWeight.bold),
                        ),
                        Text(
                          '${adminCommission.toStringAsFixed(0)} ر.ي',
                          style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 14,
                              fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildStatColumn(String title, String value, Color valueColor) {
    return Column(
      children: [
        Text(title, style: const TextStyle(color: Colors.grey, fontSize: 11)),
        const SizedBox(height: 4),
        Text(value,
            style: TextStyle(
                color: valueColor, fontWeight: FontWeight.bold, fontSize: 14)),
      ],
    );
  }

  Widget _buildSettingsTab(AppState appState) {
    final bool isOpenNow = _isStoreCurrentlyOpen(appState);

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: ListView(
        children: [
          const Text('إعدادات ومواعيد عمل التطبيق ⏰',
              style: TextStyle(
                  color: Colors.amber,
                  fontSize: 16,
                  fontWeight: FontWeight.bold)),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF1E1E1E),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('تحديد ساعات فتح وإغلاق التطبيق يومياً:',
                    style: TextStyle(color: Colors.white70, fontSize: 13)),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _startHourController,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: Colors.white),
                        decoration: const InputDecoration(
                            labelText: 'ساعة الفتح (مثال: 8)',
                            labelStyle: TextStyle(color: Colors.grey),
                            border: OutlineInputBorder()),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _endHourController,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: Colors.white),
                        decoration: const InputDecoration(
                            labelText: 'ساعة الإغلاق (مثال: 23)',
                            labelStyle: TextStyle(color: Colors.grey),
                            border: OutlineInputBorder()),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.amber,
                      minimumSize: const Size(double.infinity, 44)),
                  onPressed: () async {
                    final newStart = int.tryParse(_startHourController.text);
                    final newEnd = int.tryParse(_endHourController.text);
                    if (newStart != null && newEnd != null) {
                      await appState.updateStoreHours(newStart, newEnd);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                                content:
                                    Text('تم تحديث أوقات العمل بنجاح ✅')));
                      }
                    }
                  },
                  child: const Text('حفظ وتحديث أوقات العمل 💾',
                      style: TextStyle(
                          color: Colors.black, fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      isOpenNow ? Icons.check_circle : Icons.schedule,
                      size: 16,
                      color:
                          isOpenNow ? Colors.greenAccent : Colors.orangeAccent,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        isOpenNow
                            ? 'الحالة الآن: التطبيق مفتوح لاستقبال الطلبات'
                            : 'الحالة الآن: التطبيق خارج أوقات العمل',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          ListTile(
            tileColor: const Color(0xFF1E1E1E),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            leading: const Icon(Icons.fastfood, color: Colors.amber),
            title: const Text(
                'إضافة المنتجات واللوجو (URL) من قسم المنتجات 🍔',
                style: TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold)),
            trailing: const Icon(Icons.arrow_forward_ios,
                size: 16, color: Colors.amber),
            onTap: () => setState(() => _selectedNavIndex = 1),
          ),
          const SizedBox(height: 10),
          ListTile(
            tileColor: const Color(0xFF1E1E1E),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            leading: const Icon(Icons.star, color: Colors.amber),
            title: const Text('عرض تقييمات المطاعم الشهرية ⭐',
                style: TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold)),
            trailing: const Icon(Icons.arrow_forward_ios,
                size: 16, color: Colors.grey),
            onTap: () => _showRestaurantRatingsDialog(context),
          ),
          const SizedBox(height: 10),
          ListTile(
            tileColor: const Color(0xFF1E1E1E),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            leading: const Icon(Icons.campaign, color: Colors.amber),
            title: const Text('إدارة البنرات الترويجية 📢',
                style: TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold)),
            trailing: const Icon(Icons.arrow_forward_ios,
                size: 16, color: Colors.grey),
            onTap: () => _showBannersManagementDialog(context, appState),
          ),
          const SizedBox(height: 10),
          ListTile(
            tileColor: const Color(0xFF1E1E1E),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            leading: const Icon(Icons.admin_panel_settings, color: Colors.amber),
            title: const Text(
              'مركز التحكم والإشعارات والصيانة',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
            subtitle: const Text(
              'إرسال إشعارات عامة وإغلاق التطبيق أو جدولة الصيانة',
              style: TextStyle(color: Colors.white54, fontSize: 11),
            ),
            trailing: const Icon(
              Icons.arrow_forward_ios,
              size: 16,
              color: Colors.amber,
            ),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const AdminControlCenterScreen(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNetworkStatusBar(AppState appState) {
    if (appState.isConnectedToInternet) {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
      color: Colors.red[800],
      child: const Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.wifi_off, color: Colors.white, size: 16),
          SizedBox(width: 8),
          Text(
            'تنبيه: انقطع الاتصال بالإنترنت! يرجى التحقق من الشبكة ⚠️',
            style: TextStyle(
                color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }

  void _showNotificationsDialog(BuildContext context, AppState appState) {
    showDialog(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          title: const Row(
            children: [
              Icon(Icons.notifications, color: Colors.amber),
              SizedBox(width: 8),
              Text('إشعارات النظام الفورية 🛎️',
                  style: TextStyle(color: Colors.amber, fontSize: 16)),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 350,
            child: appState.notifications.isEmpty
                ? const Center(
                    child: Text('لا توجد إشعارات جديدة حالياً 📭',
                        style: TextStyle(color: Colors.grey)))
                : ListView.builder(
                    itemCount: appState.notifications.length,
                    itemBuilder: (_, idx) {
                      final notif = appState.notifications[idx];
                      return Card(
                        color: const Color(0xFF121212),
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        child: ListTile(
                          title: Text(notif['title']?.toString() ?? '',
                              style: const TextStyle(
                                  color: Colors.amber,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13)),
                          subtitle: Text(notif['body']?.toString() ?? '',
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                          trailing: const Icon(Icons.arrow_forward_ios,
                              color: Colors.amber, size: 14),
                          onTap: () {
                            Navigator.pop(ctx);
                            _handleAdminNotificationTap(context, notif);
                          },
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();

    final totalCompletedOrdersCount =
        appState.orders.where((o) => o['status'] == 'delivered').length;
    final urgentOrdersCount = appState.orders
        .where((o) =>
            o['status'] == 'waitingForPricing' ||
            o['status'] == 'rejectedByCourier')
        .length;

    final adminPages = <Widget>[
      _buildOrdersManagementWithTabs(appState),
      _buildProductsManagement(appState),
      _buildCouriersManagement(appState),
      const AdminReportsScreen(),
      _buildSettingsTab(appState),
    ];

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: const Color(0xFF121212),
        appBar: AppBar(
          backgroundColor: const Color(0xFF1E1E1E),
          elevation: 2,
          title: const Text('لوحة تحكم المشرف FAST',
              style: TextStyle(
                  color: Colors.amber,
                  fontSize: 16,
                  fontWeight: FontWeight.bold)),
          actions: [
            Stack(
              alignment: Alignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.notifications_active,
                      color: Colors.amber, size: 24),
                  tooltip: 'سجل الإشعارات والطلبات الجديدة',
                  onPressed: () => _showNotificationsDialog(context, appState),
                ),
                if (urgentOrdersCount > 0)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: const BoxDecoration(
                          color: Colors.red, shape: BoxShape.circle),
                      constraints:
                          const BoxConstraints(minWidth: 18, minHeight: 18),
                      child: Text(
                        '$urgentOrdersCount',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
              ],
            ),
            IconButton(
              icon: const Icon(Icons.logout, color: Colors.redAccent),
              tooltip: 'تسجيل خروج المشرف',
              onPressed: () {
                appState.logoutAdmin();
                Navigator.pop(context);
              },
            ),
          ],
        ),
        body: Column(
          children: [
            _buildNetworkStatusBar(appState),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E1E1E),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                            color: Colors.amber.withValues(alpha: 0.4),
                            width: 1.5),
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                                color: Colors.amber.withValues(alpha: 0.2),
                                shape: BoxShape.circle),
                            child: const Icon(Icons.remove_red_eye,
                                color: Colors.amber, size: 20),
                          ),
                          const SizedBox(width: 10),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('إجمالي الزوار',
                                  style: TextStyle(
                                      color: Colors.grey, fontSize: 11)),
                              const SizedBox(height: 2),
                              Text('${appState.totalVisitorsCount} زائر',
                                  style: const TextStyle(
                                      color: Colors.amber,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16)),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E1E1E),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                            color: Colors.green.withValues(alpha: 0.4),
                            width: 1.5),
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                                color: Colors.green.withValues(alpha: 0.2),
                                shape: BoxShape.circle),
                            child: const Icon(Icons.check_circle,
                                color: Colors.greenAccent, size: 20),
                          ),
                          const SizedBox(width: 10),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('الطلبات المكتملة',
                                  style: TextStyle(
                                      color: Colors.grey, fontSize: 11)),
                              const SizedBox(height: 2),
                              Text('$totalCompletedOrdersCount طلب',
                                  style: const TextStyle(
                                      color: Colors.greenAccent,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16)),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: adminPages[_selectedNavIndex],
            ),
          ],
        ),
        bottomNavigationBar: BottomNavigationBar(
          currentIndex: _selectedNavIndex,
          onTap: (index) {
            setState(() => _selectedNavIndex = index);
            if (index == 2) {
              final st = context.read<AppState>();
              st.listenToCouriersRealtime();
              unawaited(st.fetchCouriersFromSupabase());
            }
          },
          backgroundColor: const Color(0xFF1E1E1E),
          selectedItemColor: Colors.amber,
          unselectedItemColor: Colors.grey,
          type: BottomNavigationBarType.fixed,
          selectedFontSize: 11,
          unselectedFontSize: 10,
          items: const [
            BottomNavigationBarItem(
                icon: Icon(Icons.receipt_long), label: 'الطلبات'),
            BottomNavigationBarItem(
                icon: Icon(Icons.fastfood), label: 'المنتجات'),
            BottomNavigationBarItem(
                icon: Icon(Icons.delivery_dining), label: 'المناديب'),
            BottomNavigationBarItem(
                icon: Icon(Icons.bar_chart), label: 'التقارير'),
            BottomNavigationBarItem(
                icon: Icon(Icons.settings), label: 'الإعدادات'),
          ],
        ),
      ),
    );
  }

  List _filterOrdersByPeriod(List sourceOrders) {
    if (_ordersPeriodFilter == 'today') {
      return sourceOrders
          .where((o) => OrderTimeHelper.isToday(o['created_at']))
          .toList();
    }
    if (_ordersPeriodFilter == 'custom' &&
        (_customStartDate != null || _customEndDate != null)) {
      final start = _customStartDate != null
          ? DateTime(_customStartDate!.year, _customStartDate!.month,
              _customStartDate!.day, 0, 0, 0)
          : null;
      final end = _customEndDate != null
          ? DateTime(_customEndDate!.year, _customEndDate!.month,
              _customEndDate!.day, 23, 59, 59)
          : null;
      return sourceOrders
          .where((o) => OrderTimeHelper.isWithinRange(o['created_at'],
              start: start, end: end))
          .toList();
    }
    return sourceOrders;
  }

  Future<void> _pickOrdersDateRange() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 2),
      lastDate: DateTime(now.year + 1),
      initialDateRange: DateTimeRange(
        start: _customStartDate ?? now,
        end: _customEndDate ?? now,
      ),
      builder: (context, child) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: Theme(
            data: ThemeData.dark().copyWith(
              colorScheme: const ColorScheme.dark(
                primary: Colors.amber,
                onPrimary: Colors.black,
                surface: Color(0xFF1E1E1E),
                onSurface: Colors.white,
              ),
            ),
            child: child!,
          ),
        );
      },
    );

    if (picked != null && mounted) {
      setState(() {
        _ordersPeriodFilter = 'custom';
        _customStartDate = picked.start;
        _customEndDate = picked.end;
      });
    }
  }

  Widget _buildOrdersManagementWithTabs(AppState appState) {
    final periodFilteredOrders = _filterOrdersByPeriod(appState.orders);

    final activeOrders = periodFilteredOrders
        .where((o) =>
            o['status'] != 'delivered' &&
            o['status'] != 'cancelled' &&
            o['status'] != 'cancelledByCustomer')
        .toList();
    final completedOrders =
        periodFilteredOrders.where((o) => o['status'] == 'delivered').toList();
    final cancelledOrders = periodFilteredOrders
        .where((o) =>
            o['status'] == 'cancelled' || o['status'] == 'cancelledByCustomer')
        .toList();

    return Column(
      children: [
        Container(
          color: const Color(0xFF1E1E1E),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              ChoiceChip(
                label: const Text('الكل', style: TextStyle(fontSize: 12)),
                selected: _ordersPeriodFilter == 'all',
                selectedColor: Colors.amber,
                backgroundColor: const Color(0xFF121212),
                labelStyle: TextStyle(
                  color: _ordersPeriodFilter == 'all'
                      ? Colors.black
                      : Colors.white70,
                  fontWeight: FontWeight.bold,
                ),
                onSelected: (_) => setState(() => _ordersPeriodFilter = 'all'),
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                label: const Text('اليوم', style: TextStyle(fontSize: 12)),
                selected: _ordersPeriodFilter == 'today',
                selectedColor: Colors.amber,
                backgroundColor: const Color(0xFF121212),
                labelStyle: TextStyle(
                  color: _ordersPeriodFilter == 'today'
                      ? Colors.black
                      : Colors.white70,
                  fontWeight: FontWeight.bold,
                ),
                onSelected: (_) => setState(() => _ordersPeriodFilter = 'today'),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(
                        color: _ordersPeriodFilter == 'custom'
                            ? Colors.amber
                            : Colors.white24),
                    foregroundColor: _ordersPeriodFilter == 'custom'
                        ? Colors.amber
                        : Colors.white70,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  onPressed: _pickOrdersDateRange,
                  icon: const Icon(Icons.date_range, size: 16),
                  label: Text(
                    _ordersPeriodFilter == 'custom' &&
                            _customStartDate != null &&
                            _customEndDate != null
                        ? '${_customStartDate!.month}/${_customStartDate!.day} - ${_customEndDate!.month}/${_customEndDate!.day}'
                        : 'تحديد فترة',
                    style: const TextStyle(fontSize: 12),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ),
        Container(
          color: const Color(0xFF1E1E1E),
          child: TabBar(
            controller: _ordersTabController,
            labelColor: Colors.amber,
            unselectedLabelColor: Colors.grey,
            indicatorColor: Colors.amber,
            tabs: [
              Tab(text: 'النشطة (${activeOrders.length})'),
              Tab(text: 'المكتملة (${completedOrders.length})'),
              Tab(text: 'الملغية (${cancelledOrders.length})'),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _ordersTabController,
            children: [
              _buildOrdersList(
                  appState, activeOrders, 'لا توجد طلبات نشطة حالياً 📦'),
              _buildOrdersList(
                  appState, completedOrders, 'لا توجد طلبات مكتملة 📭'),
              _buildOrdersList(
                  appState, cancelledOrders, 'لا توجد طلبات ملغية 🚫'),
            ],
          ),
        ),
      ],
    );
  }

  double _parseDouble(dynamic value) {
    if (value == null) return 0.0;
    return double.tryParse(value.toString().trim()) ?? 0.0;
  }

  Widget _buildOrdersList(
      AppState appState, List ordersList, String emptyMessage) {
    if (ordersList.isEmpty) {
      return Center(
          child: Text(emptyMessage,
              style: const TextStyle(color: Colors.grey, fontSize: 15)));
    }

    final couriersInTurn = appState.couriersInTurnOrder;

    return RefreshIndicator(
      color: Colors.amber,
      onRefresh: appState.fetchOrders,
      child: ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: ordersList.length,
        itemBuilder: (context, index) {
          final order = ordersList[index];
          final orderId = order['id'].toString();
          final adminOrderLabel = formatUnifiedOrderCode(orderId, isAdmin: true);
          final intOrderId = int.tryParse(orderId);
          final rawStatus = order['status']?.toString().trim() ?? '';
          final arabicStatus = _getArabicStatus(appState, rawStatus);
          final isCourierPriced = _isCourierPricedCategoryOrder(appState, order);

          final needsPricingOrReassign = rawStatus == 'waitingForPricing' ||
              rawStatus == 'rejectedByCourier';
          final isPricingThisOrder = _pricingOrderIds.contains(orderId);

          final projectName = (order['home_project_name'] ??
                  order['project_name'] ??
                  order['store_name'] ??
                  '')
              .toString()
              .trim();
          final isHomeProjectOrder = order['is_home_project'] == true ||
              projectName == 'عنباتي' ||
              projectName.toUpperCase() == 'TWISTA';

          final deliveryFeeAmount = _parseDouble(order['delivery_fee']);

          final explicitProductsPrice = _parseDouble(
            order['products_total'] ??
                order['items_price'] ??
                order['products_price'],
          );

          final rawTotalPrice = _parseDouble(
            order['total_price'] ?? order['total_amount'] ?? order['total'],
          );

          var finalProductsPrice = explicitProductsPrice;
          if (finalProductsPrice <= 0 && rawTotalPrice > 0) {
            finalProductsPrice = rawTotalPrice > deliveryFeeAmount &&
                    rawStatus != 'waitingForPricing'
                ? (rawTotalPrice - deliveryFeeAmount)
                : rawTotalPrice;
          }

          final grandTotal = rawTotalPrice > 0
              ? rawTotalPrice
              : (finalProductsPrice + deliveryFeeAmount);

          if (!_feeControllers.containsKey(orderId)) {
            _feeControllers[orderId] = TextEditingController(
                text: order['delivery_fee']?.toString() ?? '0');
          }

          final assignedCourierDisplay =
              (order['assigned_courier'] ?? '').toString().trim();
          final cleanAddressDisplay = _cleanOrderAddress(order);

          return Card(
            color: const Color(0xFF1E1E1E),
            margin: const EdgeInsets.symmetric(vertical: 8),
            elevation: 4,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(
                  color: needsPricingOrReassign
                      ? Colors.amber
                      : Colors.green.withValues(alpha: 0.4),
                  width: 1.5),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                        OrderTrackingScreen(orderIdParam: orderId),
                  ),
                );
              },
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('طلب $adminOrderLabel',
                            style: const TextStyle(
                                color: Colors.amber,
                                fontWeight: FontWeight.bold,
                                fontSize: 15)),
                        Row(
                          children: [
                            IconButton(
                              style: IconButton.styleFrom(
                                  backgroundColor:
                                      Colors.red.withValues(alpha: 0.2)),
                              icon: const Icon(Icons.delete_forever,
                                  color: Colors.redAccent, size: 20),
                              tooltip: 'حذف الطلب',
                              onPressed: () {
                                showDialog(
                                  context: context,
                                  builder: (ctx) => Directionality(
                                    textDirection: TextDirection.rtl,
                                    child: AlertDialog(
                                      backgroundColor:
                                          const Color(0xFF1E1E1E),
                                      title: const Row(
                                        children: [
                                          Icon(Icons.warning_amber_rounded,
                                              color: Colors.redAccent),
                                          SizedBox(width: 8),
                                          Text('تأكيد الحذف 🗑️',
                                              style: TextStyle(
                                                  color: Colors.amber,
                                                  fontSize: 16)),
                                        ],
                                      ),
                                      content: Text(
                                          'هل تريد الحذف حقاً للطلب $adminOrderLabel؟\n(لن يمكنك التراجع عن هذا الإجراء بعد الحذف).',
                                          style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 13)),
                                      actions: [
                                        TextButton(
                                          onPressed: () => Navigator.pop(ctx),
                                          child: const Text('إلغاء',
                                              style: TextStyle(
                                                  color: Colors.grey)),
                                        ),
                                        ElevatedButton(
                                          style: ElevatedButton.styleFrom(
                                              backgroundColor:
                                                  Colors.redAccent,
                                              foregroundColor: Colors.white),
                                          onPressed: () async {
                                            Navigator.pop(ctx);
                                            try {
                                              if (intOrderId != null) {
                                                await Supabase.instance.client
                                                    .from('orders')
                                                    .delete()
                                                    .eq('id', intOrderId);
                                              }
                                              await appState.fetchOrders();
                                              if (context.mounted) {
                                                ScaffoldMessenger.of(context)
                                                    .showSnackBar(
                                                  SnackBar(
                                                      content: Text(
                                                          'تم حذف الطلب $adminOrderLabel بنجاح ✅'),
                                                      backgroundColor:
                                                          Colors.green),
                                                );
                                              }
                                            } catch (e) {
                                              if (context.mounted) {
                                                ScaffoldMessenger.of(context)
                                                    .showSnackBar(
                                                  SnackBar(
                                                      content: Text(
                                                          'فشل حذف الطلب: $e'),
                                                      backgroundColor:
                                                          Colors.red),
                                                );
                                              }
                                            }
                                          },
                                          child: const Text('نعم، احذف الطلب'),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(width: 4),
                            IconButton(
                              style: IconButton.styleFrom(
                                  backgroundColor:
                                      Colors.amber.withValues(alpha: 0.2)),
                              icon: const Icon(Icons.map,
                                  color: Colors.amber, size: 20),
                              tooltip: 'تتبع الطلب',
                              onPressed: () {
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (context) => OrderTrackingScreen(
                                        orderIdParam: orderId),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(width: 6),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor:
                                    Colors.amber.withValues(alpha: 0.16),
                                foregroundColor: Colors.amber,
                                elevation: 0,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                minimumSize: Size.zero,
                                tapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  side: BorderSide(
                                      color:
                                          Colors.amber.withValues(alpha: 0.45)),
                                ),
                              ),
                              icon: const Icon(Icons.chat_rounded,
                                  color: Colors.amber, size: 16),
                              label: const Text(
                                'المحادثة',
                                style: TextStyle(
                                  color: Colors.amber,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              onPressed: () =>
                                  _openAdminChatPicker(context, orderId),
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: needsPricingOrReassign
                            ? Colors.amber.withValues(alpha: 0.15)
                            : Colors.green.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                            color: needsPricingOrReassign
                                ? Colors.amber
                                : Colors.green),
                      ),
                      child: Text(arabicStatus,
                          style: TextStyle(
                              color: needsPricingOrReassign
                                  ? Colors.amber
                                  : Colors.greenAccent,
                              fontSize: 11,
                              fontWeight: FontWeight.bold)),
                    ),
                    if (isHomeProjectOrder || projectName.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.amber.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: Colors.amber.withValues(alpha: 0.5)),
                        ),
                        child: Text(
                          '🏠 مشروع منزلي: ${projectName.isNotEmpty ? projectName : 'مشاريع منزلية'}',
                          style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 11,
                              fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                    if (isCourierPriced) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: Colors.deepOrangeAccent.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color:
                                  Colors.deepOrangeAccent.withValues(alpha: 0.6)),
                        ),
                        child: const Row(
                          children: [
                            Icon(Icons.price_change,
                                color: Colors.orangeAccent, size: 16),
                            SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'طلب يحتوي على منتجات غير مسعّرة — يتم تسعيرها من المندوب عند المحل',
                                style: TextStyle(
                                    color: Colors.orangeAccent,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const Divider(color: Colors.white12, height: 16),
                    Text(
                        '👤 العميل: ${order['customer_name'] ?? 'غير معروف'} \n📞 ${order['phone'] ?? ''}',
                        style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13)),
                    const SizedBox(height: 6),
                    Text('📍 العنوان: $cleanAddressDisplay',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12)),
                    if (assignedCourierDisplay.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text('🛵 المندوب المعين: $assignedCourierDisplay',
                          style: const TextStyle(
                              color: Colors.lightBlueAccent,
                              fontSize: 12,
                              fontWeight: FontWeight.bold)),
                    ],
                    const SizedBox(height: 6),
                    _buildStructuredAdminItemsView(order),
                    const SizedBox(height: 6),
                    Text(
                        '🕒 وقت الطلب: ${OrderTimeHelper.formatDateTime(order['created_at'])}',
                        style:
                            const TextStyle(color: Colors.grey, fontSize: 12)),
                    const Divider(color: Colors.white12, height: 16),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                          color: Colors.black26,
                          borderRadius: BorderRadius.circular(8)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              (isCourierPriced && finalProductsPrice <= 0)
                                  ? '🛒 سعر المنتجات: سيحدده المندوب من المحل 🏷️'
                                  : '🛒 سعر المنتجات: ${finalProductsPrice.toStringAsFixed(0)} ر.ي',
                              style: TextStyle(
                                  color: (isCourierPriced &&
                                          finalProductsPrice <= 0)
                                      ? Colors.orangeAccent
                                      : Colors.white70,
                                  fontSize: 13,
                                  fontWeight: (isCourierPriced &&
                                          finalProductsPrice <= 0)
                                      ? FontWeight.bold
                                      : FontWeight.normal)),
                          const SizedBox(height: 4),
                          Text(
                              '🏍️ رسوم التوصيل: ${deliveryFeeAmount.toStringAsFixed(0)} ر.ي',
                              style: const TextStyle(
                                  color: Colors.amber,
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold)),
                          const Divider(color: Colors.white12, height: 8),
                          Text(
                              '💰 الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي',
                              style: const TextStyle(
                                  color: Colors.greenAccent,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (needsPricingOrReassign) ...[
                      Text(
                          rawStatus == 'rejectedByCourier'
                              ? '⚠️ المندوب السابق رفض الطلب — أعد تعيين مندوب جديد:'
                              : isCourierPriced
                                  ? '⚙️ حدد رسوم التوصيل وعيّن المندوب (سعر المنتجات سيُدخله المندوب ثم يُرسل للعميل):'
                                  : '⚙️ تسعير الطلب وتعيين المندوب:',
                          style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 12,
                              fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: _feeControllers[orderId],
                            keyboardType: TextInputType.number,
                            textInputAction: TextInputAction.done,
                            scrollPadding: const EdgeInsets.only(
                              bottom: 180,
                              top: 24,
                            ),
                            style: const TextStyle(color: Colors.white),
                            decoration: const InputDecoration(
                              labelText: 'رسوم التوصيل (ر.ي)',
                              labelStyle:
                                  TextStyle(color: Colors.grey, fontSize: 12),
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                          const SizedBox(height: 12),
                          DropdownButtonFormField<String>(
                            value: _selectedCouriersForOrder[orderId],
                            isExpanded: true,
                            dropdownColor: const Color(0xFF1E1E1E),
                            style: const TextStyle(
                                color: Colors.white, fontSize: 12),
                            decoration: const InputDecoration(
                              labelText: 'اختر المندوب (بالدور)',
                              labelStyle:
                                  TextStyle(color: Colors.grey, fontSize: 12),
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                            onTap: () {
                              unawaited(appState.fetchCouriersFromSupabase());
                            },
                            items: couriersInTurn
                                .where((c) =>
                                    c['status']?.toString() != 'disabled')
                                .map<DropdownMenuItem<String>>((courier) {
                              final cMap = Map<String, dynamic>.from(courier);
                              final name = cMap['name']?.toString() ??
                                  cMap['full_name']?.toString() ??
                                  'مندوب';
                              final busy = _isCourierBusy(appState, cMap);
                              final checkedIn =
                                  _isCourierCheckedInToday(appState, cMap);
                              return DropdownMenuItem<String>(
                                value: name,
                                child: Text(
                                  !checkedIn
                                      ? '$name (غير مداوم)'
                                      : '$name (${busy ? 'مشغول' : 'متاح'})',
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: !checkedIn
                                        ? Colors.redAccent
                                        : busy
                                            ? Colors.orangeAccent
                                            : Colors.greenAccent,
                                  ),
                                ),
                              );
                            }).toList(),
                            onChanged: (val) {
                              if (val != null) {
                                setState(() {
                                  _selectedCouriersForOrder[orderId] = val;
                                });
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.amber,
                          foregroundColor: Colors.black,
                          minimumSize: const Size(double.infinity, 38),
                        ),
                        onPressed: isPricingThisOrder
                            ? null
                            : () async {
                                final fee = double.tryParse(
                                    _feeControllers[orderId]?.text ?? '0');
                                final selectedCourier =
                                    _selectedCouriersForOrder[orderId];

                                if (fee == null || fee < 0) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                          content: Text(
                                              'الرجاء إدخال رسوم توصيل صحيحة ⚠️')));
                                  return;
                                }
                                if (selectedCourier == null ||
                                    selectedCourier.isEmpty) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                          content: Text(
                                              'الرجاء اختيار المندوب لتوصيل الطلب 🛵')));
                                  return;
                                }

                                final matchedCourier = couriersInTurn
                                    .map((c) => Map<String, dynamic>.from(c))
                                    .firstWhere(
                                      (c) =>
                                          (c['name'] ?? c['full_name'] ?? '')
                                              .toString()
                                              .trim() ==
                                          selectedCourier.trim(),
                                      orElse: () => <String, dynamic>{},
                                    );

                                if (matchedCourier.isNotEmpty &&
                                    !_isCourierCheckedInToday(
                                        appState, matchedCourier)) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                          'تعذر الإسناد: المندوب "$selectedCourier" لم يفعّل حضوره اليوم أو المتجر خارج أوقات العمل ⚠️'),
                                      backgroundColor: Colors.redAccent,
                                    ),
                                  );
                                  return;
                                }

                                setState(() => _pricingOrderIds.add(orderId));
                                try {
                                  await appState.setOrderDeliveryFee(
                                      orderId, fee, selectedCourier);
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(
                                            content: Text(isCourierPriced
                                                ? 'تم تحديد رسوم التوصيل وإسناد الطلب للمندوب لتسعير المنتجات ✅'
                                                : 'تم إرسال التسعير وتعيين المندوب بنجاح ✅')));
                                  }
                                } catch (e) {
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(
                                            content: Text(
                                                'تعذر إرسال التسعير: $e'),
                                            backgroundColor: Colors.red));
                                  }
                                } finally {
                                  if (mounted) {
                                    setState(
                                        () => _pricingOrderIds.remove(orderId));
                                  }
                                }
                              },
                        child: isPricingThisOrder
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                    color: Colors.black, strokeWidth: 2),
                              )
                            : Text(
                                rawStatus == 'rejectedByCourier'
                                    ? 'إعادة تعيين المندوب وإرسال الطلب 🚀'
                                    : isCourierPriced
                                        ? 'تحديد رسوم التوصيل وإسناد المندوب للتسعير 🚀'
                                        : 'إرسال التسعير وتعيين المندوب 🚀',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildProductsManagement(AppState appState) {
    return const AdminProductsScreen();
  }
}
