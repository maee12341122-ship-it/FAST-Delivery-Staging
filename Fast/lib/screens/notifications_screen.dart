import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/app_state.dart';
import 'order_tracking_screen.dart';
import 'chat_screen.dart';

class NotificationsScreen extends StatefulWidget {
  const NotificationsScreen({super.key});

  @override
  State<NotificationsScreen> createState() => _NotificationsScreenState();
}

class _NotificationsScreenState extends State<NotificationsScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _badgeAnimController;
  late Animation<double> _scaleAnimation;
  int _previousCount = 0;

  @override
  void initState() {
    super.initState();
    _badgeAnimController = AnimationController(
      duration: const Duration(milliseconds: 300),
      vsync: this,
    );
    _scaleAnimation = CurvedAnimation(
      parent: _badgeAnimController,
      curve: Curves.elasticOut,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = context.read<AppState>();
      final count = appState.unreadNotificationsCount;
      _previousCount = count;
      if (count > 0) {
        _badgeAnimController.forward(from: 0.0);
      }
      appState.fetchNotificationsFromSupabase();
    });
  }

  @override
  void dispose() {
    _badgeAnimController.dispose();
    super.dispose();
  }

  Map<String, dynamic> _mergeNotificationData(Map<String, dynamic> notif) {
    final merged = Map<String, dynamic>.from(notif);
    for (final key in ['additionalData', 'additional_data', 'data', 'payload']) {
      final extra = notif[key];
      if (extra is Map) {
        extra.forEach((k, v) {
          final kStr = k.toString();
          if (!merged.containsKey(kStr) ||
              merged[kStr] == null ||
              merged[kStr].toString().trim().isEmpty) {
            merged[kStr] = v;
          }
        });
      }
    }
    return merged;
  }

  String? _extractOrderIdFromNotification(Map<String, dynamic> notif) {
    final m = _mergeNotificationData(notif);
    for (final key in ['order_id', 'orderId', 'related_id']) {
      final val = m[key]?.toString().trim() ?? '';
      if (val.isNotEmpty) return val;
    }

    final combinedText = '${m['title'] ?? ''} ${m['body'] ?? ''}';
    final match = RegExp(r'(?:طلب|#)\s*(\d+)').firstMatch(combinedText);
    if (match != null && match.groupCount >= 1) {
      return match.group(1);
    }
    return null;
  }

  String? _extractChatIdFromNotification(Map<String, dynamic> notif) {
    final m = _mergeNotificationData(notif);
    for (final key in ['chat_id', 'chatId', 'room_id', 'roomId']) {
      final val = m[key]?.toString().trim() ?? '';
      if (val.isNotEmpty) return val;
    }
    return null;
  }

  String _extractEventType(Map<String, dynamic> notif) {
    final m = _mergeNotificationData(notif);
    return (m['event_type'] ?? m['type'] ?? '').toString().trim().toLowerCase();
  }

  bool _isChatNotification(Map<String, dynamic> notif) {
    final m = _mergeNotificationData(notif);
    final eventType = _extractEventType(m);
    if (eventType.contains('chat') || eventType.contains('message')) {
      return true;
    }
    final chatId = _extractChatIdFromNotification(m);
    if (chatId != null && chatId.isNotEmpty) {
      return true;
    }
    final title = (m['title'] ?? '').toString();
    final body = (m['body'] ?? '').toString();
    return title.contains('رسالة') ||
        body.contains('رسالة') ||
        title.contains('💬') ||
        body.contains('💬');
  }

  bool _isRatingNotification(Map<String, dynamic> notif) {
    final m = _mergeNotificationData(notif);
    final eventType = _extractEventType(m);
    if (eventType.contains('rating') || eventType.contains('review')) {
      return true;
    }
    final title = (m['title'] ?? '').toString();
    return title.contains('تقييم جديد') || title.contains('⭐');
  }

  bool _isOrderTrackingNotification(Map<String, dynamic> notif) {
    final m = _mergeNotificationData(notif);
    final eventType = _extractEventType(m);
    const trackingEvents = {
      'new_order',
      'waitingforpricing',
      'waiting_for_pricing',
      'pricing_sent',
      'pricingsenttocustomer',
      'pricing_sent_to_customer',
      'final_pricing_sent',
      'finalpricingsenttocustomer',
      'final_pricing_sent_to_customer',
      'approved_by_customer',
      'approvedbycustomer',
      'final_price_approved_by_customer',
      'waitingcourierapproval',
      'waiting_courier_approval',
      'courier_assigned',
      'acceptedbycourier',
      'accepted',
      'assigned',
      'ontheway',
      'on_the_way',
      'arrivedtocustomer',
      'arrived',
      'delivered',
      'cancelled',
      'cancelledbycustomer',
      'cancelled_by_customer',
      'rejectedbycourier',
      'rejected',
      'order_status',
      'order_update',
    };
    return trackingEvents.contains(eventType);
  }

  Future<void> _handleNotificationTap(
    BuildContext context,
    AppState appState,
    Map<String, dynamic> notif,
  ) async {
    final merged = _mergeNotificationData(notif);
    final notifId = (merged['id'] ?? '').toString().trim();
    if (notifId.isNotEmpty) {
      appState.markNotificationAsRead(notifId);
    }
    if (!context.mounted) return;

    final orderId = _extractOrderIdFromNotification(merged);
    final chatId = _extractChatIdFromNotification(merged);

    // 1) إشعارات المحادثة -> تفتح شاشة المحادثة
    if (_isChatNotification(merged)) {
      final targetOrderId =
          (orderId != null && orderId.isNotEmpty) ? orderId : chatId;
      if (targetOrderId != null && targetOrderId.isNotEmpty) {
        final String role = appState.isAdminLoggedIn
            ? 'admin'
            : (appState.currentCourier != null ? 'courier' : 'customer');
        final String payloadTarget =
            (merged['target_chat'] ?? '').toString().trim();
        final String targetChat = payloadTarget.isNotEmpty
            ? payloadTarget
            : (role == 'courier' ? 'admin_courier' : 'unified_order_chat');

        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => ChatScreen(
              orderId: targetOrderId,
              userRole: role,
              targetChat: targetChat,
            ),
          ),
        );
      }
      return;
    }

    // 2) إشعارات التقييم -> لا تفتح شاشة التتبع بالخطأ
    if (_isRatingNotification(merged)) {
      return;
    }

    // 3) إشعارات حالة/تحديث الطلب -> تفتح شاشة تتبع الطلب
    if (orderId != null &&
        orderId.isNotEmpty &&
        (_isOrderTrackingNotification(merged) ||
            _extractEventType(merged).isEmpty)) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => OrderTrackingScreen(orderIdParam: orderId),
        ),
      );
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);
    final notifications = appState.notifications;
    final unreadCount = appState.unreadNotificationsCount;
    final isDark = appState.isDarkMode;

    if (unreadCount > _previousCount) {
      _badgeAnimController.forward(from: 0.0);
      _previousCount = unreadCount;
    } else if (unreadCount < _previousCount) {
      _previousCount = unreadCount;
    }

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor:
            isDark ? const Color(0xFF121212) : const Color(0xFFF0F2F5),
        appBar: AppBar(
          backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
          title: Row(
            children: [
              const Text(
                'الإشعارات والتنبيهات 🔔',
                style: TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                ),
              ),
              const Spacer(),
              if (unreadCount > 0)
                ScaleTransition(
                  scale: _scaleAnimation,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.amber[700],
                      borderRadius: BorderRadius.circular(12),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.amber.withOpacity(0.4),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.bolt, size: 14, color: Colors.black),
                        const SizedBox(width: 4),
                        Text(
                          'جديد ($unreadCount)',
                          style: const TextStyle(
                            color: Colors.black,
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
          actions: [
            if (unreadCount > 0)
              IconButton(
                tooltip: 'تحديد الكل كمقروء',
                icon: const Icon(Icons.done_all, color: Colors.amber),
                onPressed: () => appState.markAllNotificationsAsRead(),
              ),
          ],
          iconTheme: const IconThemeData(color: Colors.amber),
        ),
        body: RefreshIndicator(
          color: Colors.amber,
          onRefresh: () => appState.fetchNotificationsFromSupabase(),
          child: notifications.isEmpty
              ? ListView(
                  children: const [
                    SizedBox(height: 180),
                    Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.notifications_off_outlined,
                              size: 60, color: Colors.grey),
                          SizedBox(height: 12),
                          Text(
                            'لا توجد إشعارات جديدة حالياً 📭',
                            style: TextStyle(color: Colors.grey, fontSize: 15),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: notifications.length,
                  itemBuilder: (context, index) {
                    final notif =
                        Map<String, dynamic>.from(notifications[index]);
                    final String title =
                        notif['title']?.toString() ?? 'إشعار جديد';
                    final String body = notif['body']?.toString() ?? '';
                    final bool isRead = notif['is_read'] == true;
                    final DateTime? time = notif['time'] is DateTime
                        ? notif['time'] as DateTime
                        : DateTime.tryParse(
                            (notif['created_at'] ?? notif['time'] ?? '')
                                .toString());
                    final bool hasDestination = _isChatNotification(notif) ||
                        (_extractOrderIdFromNotification(notif) != null &&
                            !_isRatingNotification(notif));

                    return Container(
                      margin: const EdgeInsets.symmetric(vertical: 6),
                      decoration: BoxDecoration(
                        color: isDark
                            ? (isRead
                                ? const Color(0xFF1A1A1A)
                                : const Color(0xFF252218))
                            : (isRead ? Colors.white : const Color(0xFFFFFBEB)),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: isRead
                              ? Colors.amber.withOpacity(0.15)
                              : Colors.amber.withOpacity(0.55),
                          width: isRead ? 1.0 : 1.4,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.05),
                            blurRadius: 6,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: ListTile(
                        onTap: () =>
                            _handleNotificationTap(context, appState, notif),
                        contentPadding: const EdgeInsets.all(12),
                        leading: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.amber.withOpacity(isRead ? 0.1 : 0.22),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            isRead
                                ? Icons.notifications_none
                                : Icons.notifications_active,
                            color: Colors.amber,
                            size: 22,
                          ),
                        ),
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(
                                title,
                                style: TextStyle(
                                  color: isDark ? Colors.white : Colors.black87,
                                  fontWeight: isRead
                                      ? FontWeight.w600
                                      : FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                            if (!isRead)
                              Container(
                                width: 8,
                                height: 8,
                                decoration: const BoxDecoration(
                                  color: Colors.amber,
                                  shape: BoxShape.circle,
                                ),
                              ),
                          ],
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const SizedBox(height: 4),
                            Text(
                              body,
                              style: TextStyle(
                                color: isDark ? Colors.white70 : Colors.black54,
                                fontSize: 12,
                              ),
                            ),
                            if (time != null) ...[
                              const SizedBox(height: 6),
                              Text(
                                '${time.hour}:${time.minute.toString().padLeft(2, '0')} - ${time.year}/${time.month}/${time.day}',
                                style: const TextStyle(
                                    color: Colors.grey, fontSize: 10),
                              ),
                            ],
                          ],
                        ),
                        trailing: hasDestination
                            ? const Icon(Icons.arrow_forward_ios,
                                color: Colors.amber, size: 15)
                            : null,
                      ),
                    );
                  },
                ),
        ),
      ),
    );
  }
}
