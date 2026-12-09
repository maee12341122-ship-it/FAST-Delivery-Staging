import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../providers/app_state.dart';
import '../services/fcm_push_service.dart';
import '../services/notification_service.dart';
import 'order_tracking_screen.dart';

class ChatScreen extends StatefulWidget {
  final String orderId;
  final String userRole; // 'customer', 'admin', 'courier'
  final String targetChat; // موحد لكل أطراف الطلب

  const ChatScreen({
    super.key,
    required this.orderId,
    required this.userRole,
    this.targetChat = 'unified_order_chat',
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  static const String _imgPrefix = '[[IMG_URL]]';
  static const String _imgDataPrefix = '[[IMG_B64]]';
  static const String _replyPrefix = '[[REPLY]]';
  static const String _locPrefix = '[[LOC]]';
  static const String _storageBucket = 'chat-media';

  static const List<String> _availableReactions = ['👍', '❤️', '✅', '😂'];

  final TextEditingController _msgController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _msgFocus = FocusNode();
  final ScrollController _scrollController = ScrollController();
  final ImagePicker _imagePicker = ImagePicker();

  List<Map<String, dynamic>> _messages = [];
  final Map<String, Uint8List> _decodedImageCache = {};
  final Set<String> _failedMessageIds = {};
  final Map<String, Map<String, Set<String>>> _messageReactions = {};

  bool _isLoadingInitial = true;
  bool _isSending = false;
  bool _isUploadingImage = false;
  bool _isSharingLocation = false;
  bool _realtimeSubscribed = false;
  bool _showJumpToBottom = false;
  bool _isSearchMode = false;
  String _searchQuery = '';
  int _unreadBelowCount = 0;
  String? _loadError;

  String? _replyingToSender;
  String? _replyingToSnippet;

  String? _remoteTypingRole;
  Timer? _remoteTypingClearTimer;
  Timer? _localTypingDebounce;
  bool _lastBroadcastTyping = false;

  Timer? _pollingTimer;
  RealtimeChannel? _chatChannel;
  int _lastMessageCount = 0;
  bool _supportsTargetChatColumn = true;

  @override
  void initState() {
    super.initState();
    NotificationService.activeChatOrderId = _cleanOrderId;
    NotificationService.currentUserRole = _normalizeRole(widget.userRole);
    _scrollController.addListener(_onScrollChanged);
    _msgController.addListener(_onComposerTextChanged);
    _initChatSync();
  }

  @override
  void dispose() {
    if (NotificationService.activeChatOrderId == _cleanOrderId) {
      NotificationService.activeChatOrderId = null;
    }
    _pollingTimer?.cancel();
    _remoteTypingClearTimer?.cancel();
    _localTypingDebounce?.cancel();
    if (_chatChannel != null) {
      unawaited(Supabase.instance.client.removeChannel(_chatChannel!));
    }
    _scrollController.removeListener(_onScrollChanged);
    _msgController.removeListener(_onComposerTextChanged);
    _decodedImageCache.clear();
    _msgController.dispose();
    _searchController.dispose();
    _msgFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  String get _cleanOrderId => widget.orderId.replaceAll('#', '').trim();

  dynamic get _parsedOrderId => int.tryParse(_cleanOrderId) ?? _cleanOrderId;

  bool get _isPrivilegedUser {
    final role = _normalizeRole(widget.userRole);
    return role == 'admin' || role == 'courier';
  }

  String get _displayOrderCode {
    final cleanId = _cleanOrderId;
    if (cleanId.isEmpty) return '';
    if (_isPrivilegedUser) return '#$cleanId';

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
    return '#${buf.toString()}';
  }

  String _formatOrderCodeForRole(String targetRole) {
    final cleanId = _cleanOrderId;
    if (cleanId.isEmpty) return '';
    final normalized = _normalizeRole(targetRole);
    if (normalized == 'admin' || normalized == 'courier') {
      return '#$cleanId';
    }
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
    return '#${buf.toString()}';
  }

  String get _effectiveTargetChat => widget.targetChat.trim().isNotEmpty
      ? widget.targetChat.trim()
      : 'unified_order_chat';

  String _normalizeRole(String raw) {
    final r = raw.trim().toLowerCase();
    if (r == 'admin' || r == 'supervisor' || r == 'support' || r == 'manager') {
      return 'admin';
    }
    if (r == 'courier' || r == 'driver' || r == 'delivery') {
      return 'courier';
    }
    return 'customer';
  }

  String _normalizePhoneDigits(String phone) {
    var digitsOnly = phone.replaceAll(RegExp(r'[^0-9]'), '');
    if (digitsOnly.startsWith('00967') && digitsOnly.length > 9) {
      digitsOnly = digitsOnly.substring(5);
    }
    if (digitsOnly.startsWith('967') && digitsOnly.length > 9) {
      digitsOnly = digitsOnly.substring(3);
    }
    if (digitsOnly.startsWith('0') && digitsOnly.length > 9) {
      digitsOnly = digitsOnly.substring(1);
    }
    return digitsOnly.trim();
  }

  String _resolveSenderId(AppState appState) {
    final role = _normalizeRole(widget.userRole);
    if (role == 'courier') {
      return (NotificationService.activeCourierId ??
              NotificationService.activeRecipientId ??
              NotificationService.activeUserPhone ??
              'courier')
          .trim();
    }
    if (role == 'admin') {
      return (NotificationService.activeRecipientId ??
              NotificationService.activeUserPhone ??
              'admin')
          .trim();
    }
    final dynamic dynAppState = appState;
    String? statePhone;
    try {
      final rawPhone = dynAppState.userPhone;
      if (rawPhone != null) statePhone = rawPhone.toString();
    } catch (_) {
      try {
        final rawPhone = dynAppState.phone;
        if (rawPhone != null) statePhone = rawPhone.toString();
      } catch (_) {}
    }

    return (NotificationService.activeUserPhone ??
            NotificationService.activeRecipientId ??
            statePhone ??
            'customer')
        .trim();
  }

  String _buildNotificationPreview(String rawPayload) {
    final body = _stripReplyHeader(rawPayload).trim();
    if (body.startsWith(_imgDataPrefix) || body.startsWith(_imgPrefix)) {
      return '📷 أرسل صورة جديدة في محادثة الطلب';
    }
    if (body.startsWith(_locPrefix)) {
      return '📍 شارك موقعه الحالي في محادثة الطلب';
    }
    return body.length > 90 ? '${body.substring(0, 90)}...' : body;
  }

  Future<void> _dispatchChatNotificationsToParticipants({
    required String rawMessagePayload,
    String? messageId,
  }) async {
    final senderRole = _normalizeRole(widget.userRole);
    final senderLabel = _getSenderDisplayName(senderRole);
    final preview = _buildNotificationPreview(rawMessagePayload);
    final customerTitle =
        'رسالة جديدة من $senderLabel • طلب ${_formatOrderCodeForRole('customer')}';
    final privilegedTitle =
        'رسالة جديدة من $senderLabel • طلب ${_formatOrderCodeForRole('admin')}';
    final client = Supabase.instance.client;

    try {
      final orderRow = await client
          .from('orders')
          .select('id, phone, customer_name, courier_id, assigned_courier, driver_name')
          .eq('id', _parsedOrderId)
          .maybeSingle()
          .timeout(const Duration(seconds: 12));

      final customerPhoneRaw = (orderRow?['phone'] ?? '').toString().trim();
      final customerNormPhone = _normalizePhoneDigits(customerPhoneRaw);
      final courierIdRaw = (orderRow?['courier_id'] ?? '').toString().trim();
      final assignedCourierRaw =
          (orderRow?['assigned_courier'] ?? orderRow?['driver_name'] ?? '')
              .toString()
              .trim();

      final uniqueSuffix =
          messageId ?? DateTime.now().millisecondsSinceEpoch.toString();

      // 1. إشعار العميل (إذا لم يكن هو المرسل)
      if (senderRole != 'customer' && customerNormPhone.isNotEmpty) {
        final dedupeKey = 'chat_${_cleanOrderId}_customer_$uniqueSuffix';
        try {
          await client.from('notifications').insert({
            'recipient_role': 'customer',
            'recipient_id': customerNormPhone,
            'title': customerTitle,
            'body': preview,
            'order_id': _cleanOrderId,
            'chat_id': _cleanOrderId,
            'event_type': 'chat_message',
            'dedupe_key': dedupeKey,
            'additional_data': {
              'type': 'chat_message',
              'event_type': 'chat_message',
              'order_id': _cleanOrderId,
              'chat_id': _cleanOrderId,
              'target_chat': _effectiveTargetChat,
              'sender_role': senderRole,
              'recipient_role': 'customer',
              'recipient_id': customerNormPhone,
            },
          });
        } catch (_) {}

        try {
          final phoneCandidates = <String>{
            customerPhoneRaw,
            customerNormPhone,
            '+967$customerNormPhone',
            '967$customerNormPhone',
            '0$customerNormPhone',
          }.where((e) => e.isNotEmpty).toList();
          final orFilter = phoneCandidates.map((p) => 'phone.eq.$p').join(',');
          final customers = await client
              .from('customers')
              .select('fcm_token')
              .or(orFilter)
              .timeout(const Duration(seconds: 10));
          final tokens = customers
              .map((r) => (r['fcm_token'] ?? '').toString().trim())
              .where((t) => t.isNotEmpty)
              .toList();
          if (tokens.isNotEmpty) {
            await FcmPushService.sendPushToTokens(
              tokens: tokens,
              title: customerTitle,
              body: preview,
              eventType: 'chat_message',
              data: {
                'type': 'chat_message',
                'event_type': 'chat_message',
                'order_id': _cleanOrderId,
                'chat_id': _cleanOrderId,
                'target_chat': _effectiveTargetChat,
                'sender_role': senderRole,
                'recipient_role': 'customer',
                'recipient_id': customerNormPhone,
              },
            );
          }
        } catch (_) {}
      }

      // 2. إشعار المندوب المعين (إذا لم يكن هو المرسل)
      if (senderRole != 'courier' &&
          (courierIdRaw.isNotEmpty ||
              (assignedCourierRaw.isNotEmpty &&
                  assignedCourierRaw != 'لم يتم التعيين'))) {
        final targetCourierRecipient =
            courierIdRaw.isNotEmpty ? courierIdRaw : assignedCourierRaw;
        final dedupeKey = 'chat_${_cleanOrderId}_courier_$uniqueSuffix';
        try {
          await client.from('notifications').insert({
            'recipient_role': 'courier',
            'recipient_id': targetCourierRecipient,
            'title': privilegedTitle,
            'body': preview,
            'order_id': _cleanOrderId,
            'chat_id': _cleanOrderId,
            'event_type': 'chat_message',
            'dedupe_key': dedupeKey,
            'additional_data': {
              'type': 'chat_message',
              'event_type': 'chat_message',
              'order_id': _cleanOrderId,
              'chat_id': _cleanOrderId,
              'target_chat': _effectiveTargetChat,
              'sender_role': senderRole,
              'recipient_role': 'courier',
              'recipient_id': targetCourierRecipient,
            },
          });
        } catch (_) {}

        try {
          final filters = <String>[];
          if (courierIdRaw.isNotEmpty) {
            filters.add('id.eq.$courierIdRaw');
            filters.add('delivery_man_id.eq.$courierIdRaw');
          }
          if (assignedCourierRaw.isNotEmpty &&
              assignedCourierRaw != 'لم يتم التعيين') {
            filters.add('name.eq.$assignedCourierRaw');
            filters.add('username.eq.$assignedCourierRaw');
          }
          if (filters.isNotEmpty) {
            final couriers = await client
                .from('couriers')
                .select('fcm_token')
                .or(filters.join(','))
                .timeout(const Duration(seconds: 10));
            final tokens = couriers
                .map((r) => (r['fcm_token'] ?? '').toString().trim())
                .where((t) => t.isNotEmpty)
                .toList();
            if (tokens.isNotEmpty) {
              await FcmPushService.sendPushToTokens(
                tokens: tokens,
                title: privilegedTitle,
                body: preview,
                eventType: 'chat_message',
                data: {
                  'type': 'chat_message',
                  'event_type': 'chat_message',
                  'order_id': _cleanOrderId,
                  'chat_id': _cleanOrderId,
                  'target_chat': _effectiveTargetChat,
                  'sender_role': senderRole,
                  'recipient_role': 'courier',
                  'recipient_id': targetCourierRecipient,
                },
              );
            }
          }
        } catch (_) {}
      }

      // 3. إشعار المشرفين (إذا لم يكن المشرف هو المرسل)
      if (senderRole != 'admin') {
        final dedupeKey = 'chat_${_cleanOrderId}_admin_$uniqueSuffix';
        try {
          await client.from('notifications').insert({
            'recipient_role': 'admin',
            'recipient_id': 'all',
            'title': privilegedTitle,
            'body': preview,
            'order_id': _cleanOrderId,
            'chat_id': _cleanOrderId,
            'event_type': 'chat_message',
            'dedupe_key': dedupeKey,
            'additional_data': {
              'type': 'chat_message',
              'event_type': 'chat_message',
              'order_id': _cleanOrderId,
              'chat_id': _cleanOrderId,
              'target_chat': _effectiveTargetChat,
              'sender_role': senderRole,
              'recipient_role': 'admin',
              'recipient_id': 'all',
            },
          });
        } catch (_) {}

        try {
          final admins = await client
              .from('admins')
              .select('fcm_token')
              .timeout(const Duration(seconds: 10));
          final tokens = admins
              .map((r) => (r['fcm_token'] ?? '').toString().trim())
              .where((t) => t.isNotEmpty)
              .toList();
          if (tokens.isNotEmpty) {
            await FcmPushService.sendPushToTokens(
              tokens: tokens,
              title: privilegedTitle,
              body: preview,
              eventType: 'chat_message',
              data: {
                'type': 'chat_message',
                'event_type': 'chat_message',
                'order_id': _cleanOrderId,
                'chat_id': _cleanOrderId,
                'target_chat': _effectiveTargetChat,
                'sender_role': senderRole,
                'recipient_role': 'admin',
                'recipient_id': 'all',
              },
            );
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('Chat notification dispatch error: $e');
    }
  }

  Future<void> _markIncomingMessagesAsRead() async {
    final myRole = _normalizeRole(widget.userRole);
    final unreadIds = _messages
        .where((m) {
          final idStr = (m['id'] ?? '').toString().trim();
          if (idStr.isEmpty || idStr.startsWith('temp_')) return false;
          final sender = _normalizeRole((m['sender_type'] ?? '').toString());
          return sender != myRole && m['read_at'] == null;
        })
        .map((m) => int.tryParse(m['id'].toString()) ?? m['id'])
        .toList();

    if (unreadIds.isEmpty) return;

    try {
      await Supabase.instance.client
          .from('messages')
          .update({'read_at': DateTime.now().toUtc().toIso8601String()})
          .inFilter('id', unreadIds)
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) return true;
    final maxScroll = _scrollController.position.maxScrollExtent;
    final currentScroll = _scrollController.position.pixels;
    return (maxScroll - currentScroll) <= 120;
  }

  void _onScrollChanged() {
    if (!_scrollController.hasClients) return;
    final nearBottom = _isNearBottom;
    if (nearBottom && (_showJumpToBottom || _unreadBelowCount > 0)) {
      setState(() {
        _showJumpToBottom = false;
        _unreadBelowCount = 0;
      });
    } else if (!nearBottom && !_showJumpToBottom) {
      setState(() {
        _showJumpToBottom = true;
      });
    }
  }

  void _onComposerTextChanged() {
    final hasText = _msgController.text.trim().isNotEmpty;
    if (!hasText) {
      _broadcastTypingState(false);
      return;
    }
    if (!_lastBroadcastTyping) {
      _broadcastTypingState(true);
    }
    _localTypingDebounce?.cancel();
    _localTypingDebounce = Timer(const Duration(seconds: 2), () {
      _broadcastTypingState(false);
    });
  }

  void _broadcastTypingState(bool isTyping) {
    if (_lastBroadcastTyping == isTyping) return;
    _lastBroadcastTyping = isTyping;
    final channel = _chatChannel;
    if (channel == null || !_realtimeSubscribed) return;
    try {
      unawaited(
        channel.sendBroadcastMessage(
          event: 'typing',
          payload: {
            'role': _normalizeRole(widget.userRole),
            'is_typing': isTyping,
          },
        ),
      );
    } catch (_) {}
  }

  String _formatTimestamp(dynamic rawCreatedAt) {
    if (rawCreatedAt == null) return '';
    final parsed = DateTime.tryParse(rawCreatedAt.toString())?.toLocal();
    if (parsed == null) return '';
    final hour24 = parsed.hour;
    final period = hour24 >= 12 ? 'م' : 'ص';
    final hour12 = hour24 % 12 == 0 ? 12 : hour24 % 12;
    final minute = parsed.minute.toString().padLeft(2, '0');
    return '$hour12:$minute $period';
  }

  String _formatDayDivider(dynamic rawCreatedAt) {
    if (rawCreatedAt == null) return '';
    final parsed = DateTime.tryParse(rawCreatedAt.toString())?.toLocal();
    if (parsed == null) return '';

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final msgDay = DateTime(parsed.year, parsed.month, parsed.day);
    final diffDays = today.difference(msgDay).inDays;

    if (diffDays == 0) return 'اليوم';
    if (diffDays == 1) return 'أمس';
    return '${parsed.year}/${parsed.month.toString().padLeft(2, '0')}/${parsed.day.toString().padLeft(2, '0')}';
  }

  bool _isSameDay(dynamic a, dynamic b) {
    final da = a != null ? DateTime.tryParse(a.toString())?.toLocal() : null;
    final db = b != null ? DateTime.tryParse(b.toString())?.toLocal() : null;
    if (da == null || db == null) return true;
    return da.year == db.year && da.month == db.month && da.day == db.day;
  }

  List<String> _getQuickRepliesForRole() {
    switch (_normalizeRole(widget.userRole)) {
      case 'courier':
        return [
          'أنا عند الباب 🛵',
          'وصلت للموقع المحدد 📍',
          'سأتأخر دقائق بسيطة بسبب الزحام',
          'تم استلام الطلب ومتجه إليك',
        ];
      case 'admin':
        return [
          'تم اعتماد طلبك وجاري المتابعة ✅',
          'يرجى توضيح تفاصيل العنوان أكثر',
          'تم تعيين مندوب لطلبك',
          'تم تحديث حالة الطلب',
        ];
      default:
        return [
          'يرجى الاتصال عند الوصول للموقع 📞',
          'الموقع واضح على الخريطة 📍',
          'هل السعر شامل رسوم التوصيل؟',
          'شكراً لكم على سرعة التجاوب 🙏',
        ];
    }
  }

  Future<void> _initChatSync() async {
    await _fetchMessagesHttp(showLoader: true);
    _subscribeRealtimeSafely();

    // مزامنة دورية مستمرة كل 8 ثوانٍ لضمان وصول الرسائل حتى مع ضعف WebSocket على شبكات ADSL/4G
    _pollingTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      if (mounted) {
        unawaited(_fetchMessagesHttp(showLoader: false));
      }
    });
  }

  String _messagesSignature(List<Map<String, dynamic>> list) {
    return list
        .map((m) =>
            '${m['id'] ?? ''}:${m['created_at'] ?? ''}:${m['read_at'] ?? ''}:${(m['message_text'] ?? '').toString().hashCode}')
        .join('|');
  }

  Future<void> _fetchMessagesHttp({required bool showLoader}) async {
    if (showLoader && mounted && _messages.isEmpty) {
      setState(() {
        _isLoadingInitial = true;
        _loadError = null;
      });
    }

    try {
      final rows = await Supabase.instance.client
          .from('messages')
          .select()
          .eq('order_id', _parsedOrderId)
          .order('created_at', ascending: true)
          .timeout(const Duration(seconds: 12));

      final serverList =
          rows.map((row) => Map<String, dynamic>.from(row)).toList();

      if (!mounted) return;

      final failedLocal = _messages
          .where((m) => _failedMessageIds.contains(m['id']?.toString() ?? ''))
          .toList();

      final merged = <Map<String, dynamic>>[
        ...serverList,
        ...failedLocal,
      ];

      final prevSig = _messagesSignature(_messages);
      final nextSig = _messagesSignature(merged);

      if (prevSig == nextSig && !_isLoadingInitial && _loadError == null) {
        return;
      }

      final addedCount =
          merged.length > _lastMessageCount ? merged.length - _lastMessageCount : 0;
      final shouldAutoScroll = _isNearBottom || showLoader;

      setState(() {
        _messages = merged;
        _isLoadingInitial = false;
        _loadError = null;
        if (!shouldAutoScroll && addedCount > 0) {
          _unreadBelowCount += addedCount;
          _showJumpToBottom = true;
        }
      });

      unawaited(_markIncomingMessagesAsRead());

      if (shouldAutoScroll) {
        _scrollToBottomIfNeeded(merged.length);
      } else {
        _lastMessageCount = merged.length;
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isLoadingInitial = false;
        if (_messages.isEmpty) {
          _loadError = 'تعذر تحميل الرسائل حالياً، جاري إعادة المحاولة...';
        }
      });
    }
  }

  void _subscribeRealtimeSafely() {
    try {
      final client = Supabase.instance.client;
      _chatChannel = client
          .channel('order_chat_$_cleanOrderId')
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'messages',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'order_id',
              value: _parsedOrderId.toString(),
            ),
            callback: (payload) {
              if (!mounted) return;
              final newMsg = Map<String, dynamic>.from(payload.newRecord);
              final newId = newMsg['id']?.toString();
              final exists = newId != null &&
                  _messages.any((m) => m['id']?.toString() == newId);
              if (!exists) {
                final senderRole =
                    _normalizeRole(newMsg['sender_type']?.toString() ?? '');
                final newText = newMsg['message_text']?.toString() ?? '';
                final wasNearBottom = _isNearBottom;
                setState(() {
                  if (senderRole == _remoteTypingRole) {
                    _remoteTypingRole = null;
                  }
                  _messages.removeWhere((m) {
                    final id = m['id']?.toString() ?? '';
                    if (!id.startsWith('temp_')) return false;
                    return (_normalizeRole(
                                m['sender_type']?.toString() ?? '') ==
                            senderRole) &&
                        ((m['message_text']?.toString() ?? '') == newText);
                  });
                  _messages.add(newMsg);
                  if (!wasNearBottom) {
                    _unreadBelowCount += 1;
                    _showJumpToBottom = true;
                  }
                });
                unawaited(_markIncomingMessagesAsRead());
                if (wasNearBottom) {
                  _scrollToBottomIfNeeded(_messages.length);
                } else {
                  _lastMessageCount = _messages.length;
                }
              }
            },
          )
          .onBroadcast(
            event: 'typing',
            callback: (payload) {
              if (!mounted) return;
              final role = _normalizeRole(payload['role']?.toString() ?? '');
              final isTyping = payload['is_typing'] == true;
              if (role.isEmpty || role == _normalizeRole(widget.userRole)) {
                return;
              }

              _remoteTypingClearTimer?.cancel();
              setState(() {
                _remoteTypingRole = isTyping ? role : null;
              });
              if (isTyping) {
                _remoteTypingClearTimer = Timer(
                  const Duration(seconds: 4),
                  () {
                    if (mounted) {
                      setState(() => _remoteTypingRole = null);
                    }
                  },
                );
              }
            },
          )
          .onBroadcast(
            event: 'reaction',
            callback: (payload) {
              if (!mounted) return;
              final msgId = payload['message_id']?.toString() ?? '';
              final emoji = payload['emoji']?.toString() ?? '';
              final reactorRole =
                  _normalizeRole(payload['reactor_role']?.toString() ?? '');
              if (msgId.isEmpty || emoji.isEmpty || reactorRole.isEmpty) return;
              _applyReactionState(msgId, emoji, reactorRole);
            },
          )
          .subscribe((status, [error]) {
        if (!mounted) return;
        setState(() {
          _realtimeSubscribed = status == RealtimeSubscribeStatus.subscribed;
        });
      });
    } catch (e) {
      debugPrint('تعذر تفعيل Realtime للشات، الاعتماد على التحديث الدوري: $e');
    }
  }

  void _applyReactionState(String msgId, String emoji, String reactorRole) {
    setState(() {
      final perMsg = _messageReactions.putIfAbsent(
        msgId,
        () => <String, Set<String>>{},
      );
      final actors = perMsg.putIfAbsent(emoji, () => <String>{});
      if (actors.contains(reactorRole)) {
        actors.remove(reactorRole);
        if (actors.isEmpty) perMsg.remove(emoji);
      } else {
        actors.add(reactorRole);
      }
      if (perMsg.isEmpty) _messageReactions.remove(msgId);
    });
  }

  void _toggleReaction(String msgId, String emoji) {
    if (msgId.isEmpty) return;
    final myRole = _normalizeRole(widget.userRole);
    _applyReactionState(msgId, emoji, myRole);
    final channel = _chatChannel;
    if (channel != null && _realtimeSubscribed) {
      try {
        unawaited(
          channel.sendBroadcastMessage(
            event: 'reaction',
            payload: {
              'message_id': msgId,
              'emoji': emoji,
              'reactor_role': myRole,
            },
          ),
        );
      } catch (_) {}
    }
  }

  void _scrollToBottomIfNeeded(int currentCount) {
    if (currentCount == _lastMessageCount && !_showJumpToBottom) return;
    _lastMessageCount = currentCount;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
      if (_showJumpToBottom || _unreadBelowCount > 0) {
        setState(() {
          _showJumpToBottom = false;
          _unreadBelowCount = 0;
        });
      }
    });
  }

  String _buildChatTitle() {
    final code = _displayOrderCode;
    return code.isNotEmpty
        ? 'محادثة الطلب الموحدة • طلب $code'
        : 'محادثة الطلب الموحدة';
  }

  Color _getSenderBadgeColor(String senderType) {
    switch (_normalizeRole(senderType)) {
      case 'admin':
        return Colors.amberAccent;
      case 'courier':
        return Colors.lightBlueAccent;
      default:
        return Colors.greenAccent;
    }
  }

  String _getSenderDisplayName(String senderType) {
    switch (_normalizeRole(senderType)) {
      case 'admin':
        return 'الإدارة / المشرف';
      case 'courier':
        return 'المندوب';
      default:
        return 'العميل';
    }
  }

  String _stripReplyHeader(String rawText) {
    if (!rawText.startsWith(_replyPrefix)) return rawText;
    final after = rawText.substring(_replyPrefix.length);
    final endTagIdx = after.indexOf(']]');
    if (endTagIdx != -1) {
      return after.substring(endTagIdx + 2);
    }
    return rawText;
  }

  String _extractPlainTextForReply(Map<String, dynamic> msg) {
    final rawText = msg['message_text']?.toString() ?? '';
    final body = _stripReplyHeader(rawText);
    if (body.startsWith(_imgDataPrefix)) {
      final content = body.substring(_imgDataPrefix.length);
      final idx = content.indexOf('\n');
      final cap = idx == -1 ? '' : content.substring(idx + 1).trim();
      return cap.isNotEmpty ? '📷 $cap' : '📷 صورة مرفقة';
    }
    if (body.startsWith(_imgPrefix)) {
      final content = body.substring(_imgPrefix.length);
      final idx = content.indexOf('\n');
      final cap = idx == -1 ? '' : content.substring(idx + 1).trim();
      return cap.isNotEmpty ? '📷 $cap' : '📷 صورة مرفقة';
    }
    if (body.startsWith(_locPrefix)) {
      final parts = body.substring(_locPrefix.length).split('|');
      return parts.length >= 3 && parts[2].trim().isNotEmpty
          ? '📍 ${parts[2].trim()}'
          : '📍 موقع مشارك';
    }
    return body.trim();
  }

  void _startReplyToMessage(Map<String, dynamic> msg) {
    final senderLabel =
        _getSenderDisplayName(msg['sender_type']?.toString() ?? '');
    final snippet = _extractPlainTextForReply(msg);
    if (snippet.isEmpty) return;

    setState(() {
      _replyingToSender = senderLabel;
      _replyingToSnippet =
          snippet.length > 70 ? '${snippet.substring(0, 70)}...' : snippet;
    });
    _msgFocus.requestFocus();
  }

  void _cancelReply() {
    setState(() {
      _replyingToSender = null;
      _replyingToSnippet = null;
    });
  }

  Future<void> _onLongPressMessage(Map<String, dynamic> msg) async {
    final msgId = msg['id']?.toString() ?? '';
    final isFailed = _failedMessageIds.contains(msgId);
    final plainText = _extractPlainTextForReply(msg);
    final myRole = _normalizeRole(widget.userRole);

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (msgId.isNotEmpty && !isFailed)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: _availableReactions.map((emoji) {
                      final active =
                          _messageReactions[msgId]?[emoji]?.contains(myRole) ??
                              false;
                      return InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: () {
                          Navigator.pop(ctx);
                          _toggleReaction(msgId, emoji);
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: active
                                ? Colors.amber.withOpacity(0.28)
                                : const Color(0xFF121212),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: active ? Colors.amber : Colors.white12,
                            ),
                          ),
                          child: Text(emoji, style: const TextStyle(fontSize: 20)),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              const Divider(color: Colors.white12, height: 1),
              if (plainText.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.reply, color: Colors.amber),
                  title: const Text('رد مقتبس',
                      style: TextStyle(color: Colors.white)),
                  onTap: () {
                    Navigator.pop(ctx);
                    _startReplyToMessage(msg);
                  },
                ),
              if (plainText.isNotEmpty && !plainText.startsWith('📷 '))
                ListTile(
                  leading: const Icon(Icons.copy, color: Colors.amber),
                  title: const Text('نسخ النص',
                      style: TextStyle(color: Colors.white)),
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: plainText));
                    if (ctx.mounted) Navigator.pop(ctx);
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('تم نسخ الرسالة'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    }
                  },
                ),
              if (isFailed) ...[
                ListTile(
                  leading: const Icon(Icons.refresh, color: Colors.greenAccent),
                  title: const Text('إعادة إرسال الرسالة',
                      style: TextStyle(color: Colors.greenAccent)),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_retryFailedMessage(msg));
                  },
                ),
                ListTile(
                  leading:
                      const Icon(Icons.delete_outline, color: Colors.redAccent),
                  title: const Text('حذف الرسالة غير المرسلة',
                      style: TextStyle(color: Colors.redAccent)),
                  onTap: () {
                    Navigator.pop(ctx);
                    setState(() {
                      _failedMessageIds.remove(msgId);
                      _messages.removeWhere((m) => m['id']?.toString() == msgId);
                    });
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _retryFailedMessage(Map<String, dynamic> failedMsg) async {
    final msgId = failedMsg['id']?.toString() ?? '';
    final text = failedMsg['message_text']?.toString() ?? '';
    final imgUrl = failedMsg['image_url']?.toString();
    if (text.isEmpty) return;

    setState(() {
      _failedMessageIds.remove(msgId);
      _isSending = true;
    });

    try {
      if (imgUrl != null && imgUrl.isNotEmpty) {
        await _saveImageMessageToDatabase(
          targetChat: _effectiveTargetChat,
          encodedPayload: text,
          mediaRef: imgUrl,
        );
      } else {
        await _insertTextMessageToDatabase(
          targetChat: _effectiveTargetChat,
          finalPayload: text,
        );
      }
      unawaited(
        _dispatchChatNotificationsToParticipants(
          rawMessagePayload: text,
        ),
      );
      if (mounted) {
        unawaited(_fetchMessagesHttp(showLoader: false));
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _failedMessageIds.add(msgId);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('فشلت إعادة الإرسال مرة أخرى'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  Uint8List? _decodeBase64Cached(String rawB64) {
    final cleaned =
        rawB64.contains(',') ? rawB64.split(',').last.trim() : rawB64.trim();
    if (cleaned.isEmpty) return null;
    if (_decodedImageCache.containsKey(cleaned)) {
      return _decodedImageCache[cleaned];
    }
    try {
      final bytes = base64Decode(cleaned);
      _decodedImageCache[cleaned] = bytes;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<String?> _tryUploadImageToStorage(Uint8List bytes) async {
    try {
      final client = Supabase.instance.client;
      final fileName =
          'order_${_cleanOrderId}_${_normalizeRole(widget.userRole)}_${DateTime.now().microsecondsSinceEpoch}.jpg';
      final path = 'orders/$_cleanOrderId/$fileName';
      await client.storage.from(_storageBucket).uploadBinary(
            path,
            bytes,
            fileOptions: const FileOptions(
              contentType: 'image/jpeg',
              upsert: true,
            ),
          );
      return client.storage.from(_storageBucket).getPublicUrl(path);
    } catch (e) {
      debugPrint('رفع الصورة للـ Storage غير مفعّل أو تعذر، التراجع للـ Base64: $e');
      return null;
    }
  }

  Future<void> _showImageSourceSheet() async {
    if (_isSending || _isUploadingImage) return;
    FocusScope.of(context).unfocus();

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade700,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  const Text(
                    'إرسال صورة في المحادثة',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 12),
                  ListTile(
                    leading: const CircleAvatar(
                      backgroundColor: Colors.amber,
                      child: Icon(Icons.camera_alt, color: Colors.black),
                    ),
                    title: const Text(
                      'التقاط صورة بالكاميرا',
                      style: TextStyle(color: Colors.white, fontSize: 14),
                    ),
                    subtitle: const Text(
                      'تصوير مباشر وإرسال فوري',
                      style: TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      unawaited(_pickAndSendImage(ImageSource.camera));
                    },
                  ),
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: Colors.amber.withOpacity(0.2),
                      child:
                          const Icon(Icons.photo_library, color: Colors.amber),
                    ),
                    title: const Text(
                      'اختيار صورة من المعرض',
                      style: TextStyle(color: Colors.white, fontSize: 14),
                    ),
                    subtitle: const Text(
                      'تحديد صورة محفوظة على الجهاز',
                      style: TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      unawaited(_pickAndSendImage(ImageSource.gallery));
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _saveImageMessageToDatabase({
    required String targetChat,
    required String encodedPayload,
    required String mediaRef,
  }) async {
    final client = Supabase.instance.client;
    final appState = context.read<AppState>();
    final senderRole = _normalizeRole(widget.userRole);
    final senderId = _resolveSenderId(appState);

    if (_supportsTargetChatColumn) {
      try {
        await client.from('messages').insert({
          'order_id': _parsedOrderId,
          'sender_type': senderRole,
          'sender_id': senderId,
          'target_chat': targetChat,
          'message_text': encodedPayload,
          'image_url': mediaRef,
        }).timeout(const Duration(seconds: 15));
        return;
      } catch (e) {
        final errStr = e.toString().toLowerCase();
        if (errStr.contains('target_chat') || errStr.contains('column')) {
          _supportsTargetChatColumn = false;
        }
      }
    }

    try {
      await client.from('messages').insert({
        'order_id': _parsedOrderId,
        'sender_type': senderRole,
        'sender_id': senderId,
        'message_text': encodedPayload,
        'image_url': mediaRef,
      }).timeout(const Duration(seconds: 15));
      return;
    } catch (_) {}

    await appState.sendChatMessage(
      _cleanOrderId,
      senderRole,
      targetChat,
      encodedPayload,
    );
  }

  Future<void> _insertTextMessageToDatabase({
    required String targetChat,
    required String finalPayload,
  }) async {
    final appState = context.read<AppState>();
    final client = Supabase.instance.client;
    final senderRole = _normalizeRole(widget.userRole);
    final senderId = _resolveSenderId(appState);

    if (_supportsTargetChatColumn) {
      try {
        await client.from('messages').insert({
          'order_id': _parsedOrderId,
          'sender_type': senderRole,
          'sender_id': senderId,
          'target_chat': targetChat,
          'message_text': finalPayload,
        }).timeout(const Duration(seconds: 15));
        return;
      } catch (e) {
        final errStr = e.toString().toLowerCase();
        if (errStr.contains('target_chat') || errStr.contains('column')) {
          _supportsTargetChatColumn = false;
        }
      }
    }

    try {
      await client.from('messages').insert({
        'order_id': _parsedOrderId,
        'sender_type': senderRole,
        'sender_id': senderId,
        'message_text': finalPayload,
      }).timeout(const Duration(seconds: 15));
    } catch (_) {
      await appState.sendChatMessage(
        _cleanOrderId,
        senderRole,
        targetChat,
        finalPayload,
      );
    }
  }

  Future<void> _pickAndSendImage(ImageSource source) async {
    if (_isSending || _isUploadingImage) return;

    try {
      final XFile? picked = await _imagePicker.pickImage(
        source: source,
        imageQuality: 55,
        maxWidth: 900,
        maxHeight: 900,
      );
      if (picked == null) return;

      setState(() {
        _isUploadingImage = true;
        _isSending = true;
      });

      final Uint8List bytes = await picked.readAsBytes();
      final caption = _msgController.text.trim();
      _msgController.clear();
      _broadcastTypingState(false);

      final uploadedUrl = await _tryUploadImageToStorage(bytes);
      final String encodedPayload;
      final String mediaRef;

      if (uploadedUrl != null && uploadedUrl.isNotEmpty) {
        mediaRef = uploadedUrl;
        encodedPayload = caption.isNotEmpty
            ? '$_imgPrefix$uploadedUrl\n$caption'
            : '$_imgPrefix$uploadedUrl';
      } else {
        final b64 = base64Encode(bytes);
        _decodedImageCache[b64] = bytes;
        mediaRef = 'data:image/jpeg;base64,$b64';
        encodedPayload = caption.isNotEmpty
            ? '$_imgDataPrefix$b64\n$caption'
            : '$_imgDataPrefix$b64';
      }

      final finalPayload = _composeMessageWithReply(encodedPayload);
      final targetChat = _effectiveTargetChat;
      final tempId = 'temp_${DateTime.now().microsecondsSinceEpoch}';
      final optimisticMsg = <String, dynamic>{
        'id': tempId,
        'order_id': _parsedOrderId,
        'sender_type': _normalizeRole(widget.userRole),
        'target_chat': targetChat,
        'message_text': finalPayload,
        'image_url': mediaRef,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      };

      if (mounted) {
        setState(() {
          _messages.add(optimisticMsg);
          _replyingToSender = null;
          _replyingToSnippet = null;
        });
        _scrollToBottomIfNeeded(_messages.length);
      }

      await _saveImageMessageToDatabase(
        targetChat: targetChat,
        encodedPayload: finalPayload,
        mediaRef: mediaRef,
      );

      unawaited(
        _dispatchChatNotificationsToParticipants(
          rawMessagePayload: finalPayload,
          messageId: tempId,
        ),
      );

      if (!mounted) return;
      unawaited(_fetchMessagesHttp(showLoader: false));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تعذر إرسال الصورة، تأكد من صلاحية الكاميرا والإنترنت'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isUploadingImage = false;
          _isSending = false;
        });
      }
    }
  }

  Future<void> _shareCurrentLocationInChat() async {
    if (_isSending || _isSharingLocation) return;
    setState(() => _isSharingLocation = true);

    try {
      final enabled = await Geolocator.isLocationServiceEnabled();
      if (!enabled) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('يرجى تفعيل خدمة الموقع (GPS) أولاً'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('يرجى السماح بصلاحية الموقع لمشاركته'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return;
      }

      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 12),
      );

      final label = _getSenderDisplayName(widget.userRole);
      final payload =
          '$_locPrefix${pos.latitude.toStringAsFixed(6)}|${pos.longitude.toStringAsFixed(6)}|موقع $label الحالي';
      await _sendMessage(overrideText: payload);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تعذر جلب الموقع الحالي للمشاركة'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSharingLocation = false);
    }
  }

  String _composeMessageWithReply(String plainText) {
    if (_replyingToSnippet == null || _replyingToSnippet!.isEmpty) {
      return plainText;
    }
    final safeSender = (_replyingToSender ?? '').replaceAll(']]', '');
    final safeSnippet = _replyingToSnippet!.replaceAll(']]', '');
    return '$_replyPrefix$safeSender::$safeSnippet]]$plainText';
  }

  Future<void> _sendMessage({String? overrideText}) async {
    if (_isSending) return;
    final rawInput = overrideText ?? _msgController.text;
    final text = rawInput.trim();
    if (text.isEmpty) return;

    _broadcastTypingState(false);
    final finalPayload = _composeMessageWithReply(text);
    final targetChat = _effectiveTargetChat;

    setState(() => _isSending = true);
    HapticFeedback.lightImpact();

    final tempId = 'temp_${DateTime.now().microsecondsSinceEpoch}';
    final optimisticMsg = <String, dynamic>{
      'id': tempId,
      'order_id': _parsedOrderId,
      'sender_type': _normalizeRole(widget.userRole),
      'target_chat': targetChat,
      'message_text': finalPayload,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };

    setState(() {
      _messages.add(optimisticMsg);
      if (overrideText == null) {
        _msgController.clear();
      }
      _replyingToSender = null;
      _replyingToSnippet = null;
    });
    _scrollToBottomIfNeeded(_messages.length);

    try {
      await _insertTextMessageToDatabase(
        targetChat: targetChat,
        finalPayload: finalPayload,
      );

      unawaited(
        _dispatchChatNotificationsToParticipants(
          rawMessagePayload: finalPayload,
          messageId: tempId,
        ),
      );

      if (!mounted) return;
      _msgFocus.requestFocus();
      unawaited(_fetchMessagesHttp(showLoader: false));
    } catch (_) {
      if (mounted) {
        setState(() {
          _failedMessageIds.add(tempId);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content:
                Text('تعذر إرسال الرسالة، اضغط مطولاً على الرسالة لإعادة الإرسال'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSending = false);
      }
    }
  }

  void _openFullImageViewer({String? imageUrl, Uint8List? imageBytes}) {
    if (imageUrl == null && imageBytes == null) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(12),
        child: Stack(
          children: [
            InteractiveViewer(
              minScale: 0.8,
              maxScale: 4.0,
              child: Center(
                child: imageBytes != null
                    ? Image.memory(imageBytes, fit: BoxFit.contain)
                    : Image.network(imageUrl!, fit: BoxFit.contain),
              ),
            ),
            Positioned(
              top: 8,
              left: 8,
              child: IconButton(
                icon: const Icon(Icons.close, color: Colors.white, size: 28),
                onPressed: () => Navigator.pop(ctx),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageContent(Map<String, dynamic> msg) {
    final rawText = msg['message_text']?.toString() ?? '';
    final dbImageUrl = msg['image_url']?.toString().trim() ?? '';

    String? replySender;
    String? replySnippet;
    String bodyText = rawText;

    if (rawText.startsWith(_replyPrefix)) {
      final after = rawText.substring(_replyPrefix.length);
      final endTagIdx = after.indexOf(']]');
      if (endTagIdx != -1) {
        final header = after.substring(0, endTagIdx);
        final sepIdx = header.indexOf('::');
        if (sepIdx != -1) {
          replySender = header.substring(0, sepIdx).trim();
          replySnippet = header.substring(sepIdx + 2).trim();
        }
        bodyText = after.substring(endTagIdx + 2);
      }
    }

    final replyWidget = (replySnippet != null && replySnippet.isNotEmpty)
        ? Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.28),
              borderRadius: BorderRadius.circular(6),
              border: const Border(
                right: BorderSide(color: Colors.white, width: 3),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (replySender != null && replySender.isNotEmpty)
                  Text(
                    replySender,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                Text(
                  replySnippet,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ],
            ),
          )
        : null;

    if (bodyText.startsWith(_locPrefix)) {
      final parts = bodyText.substring(_locPrefix.length).split('|');
      final lat = parts.isNotEmpty ? parts[0].trim() : '';
      final lng = parts.length > 1 ? parts[1].trim() : '';
      final title = parts.length > 2 && parts[2].trim().isNotEmpty
          ? parts[2].trim()
          : 'موقع مشارك';

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (replyWidget != null) replyWidget,
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.25),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.location_on,
                        color: Colors.white, size: 16),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
                if (lat.isNotEmpty && lng.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    '$lat, $lng',
                    style: const TextStyle(color: Colors.white70, fontSize: 10.5),
                  ),
                ],
                const SizedBox(height: 6),
                InkWell(
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: '$lat, $lng'));
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('تم نسخ إحداثيات الموقع'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    }
                  },
                  child: const Text(
                    'نسخ الإحداثيات 📋',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    if (bodyText.startsWith(_imgDataPrefix)) {
      final content = bodyText.substring(_imgDataPrefix.length);
      final newlineIdx = content.indexOf('\n');
      final b64 = (newlineIdx == -1
              ? content
              : content.substring(0, newlineIdx))
          .trim();
      final caption =
          newlineIdx == -1 ? '' : content.substring(newlineIdx + 1).trim();

      final bytes = _decodeBase64Cached(b64);
      if (bytes != null) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (replyWidget != null) replyWidget,
            GestureDetector(
              onTap: () => _openFullImageViewer(imageBytes: bytes),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.memory(
                  bytes,
                  width: 220,
                  height: 220,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                ),
              ),
            ),
            if (caption.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                caption,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (replyWidget != null) replyWidget,
          const Text(
            'صورة مرفقة 📷',
            style: TextStyle(color: Colors.white, fontSize: 13),
          ),
        ],
      );
    }

    if (bodyText.startsWith(_imgPrefix)) {
      final content = bodyText.substring(_imgPrefix.length);
      final newlineIdx = content.indexOf('\n');
      final url = (newlineIdx == -1
              ? content
              : content.substring(0, newlineIdx))
          .trim();
      final caption =
          newlineIdx == -1 ? '' : content.substring(newlineIdx + 1).trim();

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (replyWidget != null) replyWidget,
          GestureDetector(
            onTap: () => _openFullImageViewer(imageUrl: url),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.network(
                url,
                width: 220,
                height: 220,
                fit: BoxFit.cover,
                loadingBuilder: (context, child, progress) {
                  if (progress == null) return child;
                  return const SizedBox(
                    width: 220,
                    height: 150,
                    child: Center(
                      child: CircularProgressIndicator(color: Colors.amber),
                    ),
                  );
                },
                errorBuilder: (_, __, ___) => const Padding(
                  padding: EdgeInsets.all(8),
                  child: Text(
                    'تعذر تحميل الصورة 📷',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ),
              ),
            ),
          ),
          if (caption.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              caption,
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ],
        ],
      );
    }

    if (dbImageUrl.isNotEmpty) {
      if (dbImageUrl.startsWith('data:image')) {
        final bytes = _decodeBase64Cached(dbImageUrl);
        if (bytes != null) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (replyWidget != null) replyWidget,
              GestureDetector(
                onTap: () => _openFullImageViewer(imageBytes: bytes),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.memory(
                    bytes,
                    width: 220,
                    height: 220,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                  ),
                ),
              ),
              if (bodyText.trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  bodyText,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ],
            ],
          );
        }
      } else {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (replyWidget != null) replyWidget,
            GestureDetector(
              onTap: () => _openFullImageViewer(imageUrl: dbImageUrl),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.network(
                  dbImageUrl,
                  width: 220,
                  height: 220,
                  fit: BoxFit.cover,
                ),
              ),
            ),
            if (bodyText.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                bodyText,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ],
        );
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (replyWidget != null) replyWidget,
        Text(
          bodyText,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
          ),
        ),
      ],
    );
  }

  Widget _buildReactionsRow(String msgId) {
    final perMsg = _messageReactions[msgId];
    if (perMsg == null || perMsg.isEmpty) return const SizedBox.shrink();
    final myRole = _normalizeRole(widget.userRole);

    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: perMsg.entries.map((entry) {
          final emoji = entry.key;
          final count = entry.value.length;
          final iReacted = entry.value.contains(myRole);
          return InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _toggleReaction(msgId, emoji),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: iReacted
                    ? Colors.amber.withOpacity(0.25)
                    : Colors.black.withOpacity(0.3),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: iReacted ? Colors.amber : Colors.white24,
                ),
              ),
              child: Text(
                count > 1 ? '$emoji $count' : emoji,
                style: const TextStyle(fontSize: 11, color: Colors.white),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildLinkedOrderBanner(BuildContext context, AppState appState) {
    final matched = appState.orders.where(
      (o) => (o['id']?.toString().replaceAll('#', '').trim() ?? '') == _cleanOrderId,
    );
    if (matched.isEmpty) return const SizedBox.shrink();

    final order = Map<String, dynamic>.from(matched.first);
    final statusRaw = order['status']?.toString() ?? '';
    final statusLabel =
        statusRaw.isNotEmpty ? appState.getArabicStatus(statusRaw) : '';
    final itemsText =
        (order['items_description'] ?? order['items_desc'] ?? '').toString();
    final addressText = (order['address'] ?? '').toString();
    final code = _displayOrderCode;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber.withOpacity(0.35)),
      ),
      child: Row(
        children: [
          const Icon(Icons.receipt_long, color: Colors.amber, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'طلب $code${statusLabel.isNotEmpty ? ' • $statusLabel' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.amber,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
                if (itemsText.isNotEmpty || addressText.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (itemsText.isNotEmpty) itemsText,
                      if (addressText.isNotEmpty) addressText,
                    ].join(' — '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ],
              ],
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => OrderTrackingScreen(
                    orderMap: order,
                    orderIdParam: _cleanOrderId,
                  ),
                ),
              );
            },
            child: const Text(
              'تتبع الطلب',
              style: TextStyle(
                color: Colors.amber,
                fontSize: 11,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar() {
    if (!_isSearchMode) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.amber.withOpacity(0.4)),
      ),
      child: Row(
        children: [
          const Icon(Icons.search, color: Colors.amber, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _searchController,
              autofocus: true,
              style: const TextStyle(color: Colors.white, fontSize: 12.5),
              decoration: const InputDecoration(
                hintText: 'ابحث في رسائل هذا الطلب...',
                hintStyle: TextStyle(color: Colors.grey, fontSize: 12),
                border: InputBorder.none,
              ),
              onChanged: (val) {
                setState(() => _searchQuery = val.trim());
              },
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.grey, size: 18),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            onPressed: () {
              _searchController.clear();
              setState(() {
                _searchQuery = '';
                _isSearchMode = false;
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _buildTypingIndicatorBanner() {
    if (_remoteTypingRole == null || _remoteTypingRole!.isEmpty) {
      return const SizedBox.shrink();
    }
    final who = _getSenderDisplayName(_remoteTypingRole!);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      alignment: Alignment.centerRight,
      child: Text(
        '$who يكتب الآن...',
        style: const TextStyle(
          color: Colors.amberAccent,
          fontSize: 11,
          fontStyle: FontStyle.italic,
        ),
      ),
    );
  }

  Widget _buildQuickRepliesBar() {
    final replies = _getQuickRepliesForRole();
    if (replies.isEmpty) return const SizedBox.shrink();

    return SizedBox(
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        itemCount: replies.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, index) {
          final text = replies[index];
          return ActionChip(
            backgroundColor: const Color(0xFF1E1E1E),
            side: BorderSide(color: Colors.amber.withOpacity(0.35)),
            labelPadding: const EdgeInsets.symmetric(horizontal: 6),
            label: Text(
              text,
              style: const TextStyle(color: Colors.white70, fontSize: 11),
            ),
            onPressed: _isSending ? null : () => _sendMessage(overrideText: text),
          );
        },
      ),
    );
  }

  Widget _buildReplyPreviewBanner() {
    if (_replyingToSnippet == null || _replyingToSnippet!.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFF252525),
        border: Border(
          right: BorderSide(color: Colors.amber, width: 3),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.reply, color: Colors.amber, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'رد على ${_replyingToSender ?? ''}',
                  style: const TextStyle(
                    color: Colors.amber,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  _replyingToSnippet!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.grey, size: 18),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            onPressed: _cancelReply,
          ),
        ],
      ),
    );
  }

  Widget _buildMessagesBody() {
    if (_isLoadingInitial && _messages.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.amber),
      );
    }

    if (_loadError != null && _messages.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _loadError!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.amber, fontSize: 13),
              ),
              const SizedBox(height: 12),
              ElevatedButton.icon(
                onPressed: () => _fetchMessagesHttp(showLoader: true),
                icon: const Icon(Icons.refresh, color: Colors.black),
                label: const Text(
                  'إعادة المحاولة',
                  style: TextStyle(color: Colors.black),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.amber,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final visibleMessages = _searchQuery.isEmpty
        ? _messages
        : _messages.where((m) {
            final q = _searchQuery.toLowerCase();
            final text = _extractPlainTextForReply(m).toLowerCase();
            final sender =
                _getSenderDisplayName(m['sender_type']?.toString() ?? '')
                    .toLowerCase();
            return text.contains(q) || sender.contains(q);
          }).toList();

    if (visibleMessages.isEmpty) {
      return Center(
        child: Text(
          _searchQuery.isNotEmpty
              ? 'لا توجد رسائل مطابقة لبحثك'
              : 'لا توجد رسائل بعد، ابدأ المحادثة الآن 💬',
          style: const TextStyle(color: Colors.grey, fontSize: 13),
        ),
      );
    }

    return Stack(
      children: [
        ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.all(12),
          itemCount: visibleMessages.length,
          itemBuilder: (context, index) {
            final msg = visibleMessages[index];
            final prevMsg = index > 0 ? visibleMessages[index - 1] : null;
            final showDayHeader = _searchQuery.isEmpty &&
                (index == 0 ||
                    !_isSameDay(prevMsg?['created_at'], msg['created_at']));
            final dayLabel =
                showDayHeader ? _formatDayDivider(msg['created_at']) : '';

            final msgId = msg['id']?.toString() ?? '';
            final isTemp = msgId.startsWith('temp_');
            final isFailed = _failedMessageIds.contains(msgId);
            final String senderType = msg['sender_type']?.toString() ?? '';
            final String timeLabel = _formatTimestamp(msg['created_at']);
            final bool isMe =
                _normalizeRole(senderType) == _normalizeRole(widget.userRole);
            final String senderLabel = _getSenderDisplayName(senderType);
            final bool isRead = msg['read_at'] != null;

            return Column(
              children: [
                if (dayLabel.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.symmetric(vertical: 8),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E1E1E),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      dayLabel,
                      style:
                          const TextStyle(color: Colors.white54, fontSize: 10.5),
                    ),
                  ),
                Align(
                  alignment:
                      isMe ? Alignment.centerRight : Alignment.centerLeft,
                  child: GestureDetector(
                    onLongPress: () => _onLongPressMessage(msg),
                    child: Container(
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.all(10),
                      constraints: const BoxConstraints(maxWidth: 280),
                      decoration: BoxDecoration(
                        color: isFailed
                            ? Colors.red.shade900.withOpacity(0.75)
                            : (isMe
                                ? Colors.amber[800]
                                : const Color(0xFF1E1E1E)),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isFailed
                              ? Colors.redAccent
                              : Colors.amber.withOpacity(0.2),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                senderLabel,
                                style: TextStyle(
                                  color: isMe
                                      ? Colors.white
                                      : _getSenderBadgeColor(senderType),
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              if (timeLabel.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Text(
                                  timeLabel,
                                  style: TextStyle(
                                    color: isMe ? Colors.white70 : Colors.grey,
                                    fontSize: 9.5,
                                  ),
                                ),
                              ],
                              if (isMe) ...[
                                const SizedBox(width: 6),
                                if (isFailed)
                                  const Icon(
                                    Icons.error_outline,
                                    size: 13,
                                    color: Colors.redAccent,
                                  )
                                else if (isTemp)
                                  const Icon(
                                    Icons.schedule,
                                    size: 12,
                                    color: Colors.white70,
                                  )
                                else
                                  Icon(
                                    Icons.done_all,
                                    size: 13,
                                    color: isRead
                                        ? Colors.lightBlueAccent
                                        : Colors.white,
                                  ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 4),
                          _buildMessageContent(msg),
                          _buildReactionsRow(msgId),
                          if (isFailed) ...[
                            const SizedBox(height: 4),
                            InkWell(
                              onTap: () => unawaited(_retryFailedMessage(msg)),
                              child: const Text(
                                'فشل الإرسال • اضغط لإعادة المحاولة',
                                style: TextStyle(
                                  color: Colors.amberAccent,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
        if (_showJumpToBottom && _searchQuery.isEmpty)
          Positioned(
            bottom: 10,
            left: 14,
            child: FloatingActionButton.small(
              backgroundColor: Colors.amber,
              foregroundColor: Colors.black,
              onPressed: () {
                _scrollToBottomIfNeeded(_messages.length);
              },
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.keyboard_arrow_down, size: 18),
                  if (_unreadBelowCount > 0)
                    Text(
                      '$_unreadBelowCount',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1E1E1E),
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _buildChatTitle(),
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
                Text(
                  _realtimeSubscribed
                      ? 'تجمع المشرف والعميل والمندوب • متصل مباشرة'
                      : 'تجمع المشرف والعميل والمندوب',
                  style: const TextStyle(color: Colors.amber, fontSize: 10),
                ),
              ],
            ),
            iconTheme: const IconThemeData(color: Colors.amber),
            actions: [
              IconButton(
                icon: Icon(
                  _isSearchMode ? Icons.search_off : Icons.search,
                  color: Colors.amber,
                  size: 20,
                ),
                tooltip: 'بحث في المحادثة',
                onPressed: () {
                  setState(() {
                    _isSearchMode = !_isSearchMode;
                    if (!_isSearchMode) {
                      _searchController.clear();
                      _searchQuery = '';
                    }
                  });
                },
              ),
              IconButton(
                icon: const Icon(Icons.refresh, color: Colors.amber, size: 20),
                tooltip: 'تحديث الرسائل',
                onPressed: () => _fetchMessagesHttp(showLoader: false),
              ),
            ],
          ),
          body: Column(
            children: [
              _buildLinkedOrderBanner(context, appState),
              _buildSearchBar(),
              Expanded(child: _buildMessagesBody()),
              _buildTypingIndicatorBanner(),
              _buildQuickRepliesBar(),
              _buildReplyPreviewBanner(),
              if (_isUploadingImage || _isSharingLocation)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  color: const Color(0xFF1E1E1E),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.amber,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _isSharingLocation
                            ? 'جاري تحديد موقعك لمشاركته...'
                            : 'جاري تجهيز وإرسال الصورة...',
                        style: const TextStyle(color: Colors.amber, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              Container(
                padding: const EdgeInsets.all(8),
                color: const Color(0xFF1E1E1E),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.my_location_outlined,
                          color: Colors.amber),
                      tooltip: 'مشاركة موقعي الحالي',
                      onPressed: (_isSending || _isSharingLocation)
                          ? null
                          : _shareCurrentLocationInChat,
                    ),
                    IconButton(
                      icon: const Icon(Icons.camera_alt_outlined,
                          color: Colors.amber),
                      tooltip: 'تصوير أو إرسال صورة',
                      onPressed: (_isSending || _isUploadingImage)
                          ? null
                          : _showImageSourceSheet,
                    ),
                    Expanded(
                      child: TextField(
                        controller: _msgController,
                        focusNode: _msgFocus,
                        enabled: !_isSending,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _sendMessage(),
                        style: const TextStyle(color: Colors.white),
                        decoration: const InputDecoration(
                          hintText: 'اكتب رسالتك أو التقط صورة...',
                          hintStyle: TextStyle(color: Colors.grey),
                          border: InputBorder.none,
                          contentPadding: EdgeInsets.symmetric(horizontal: 10),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: _isSending
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.amber,
                              ),
                            )
                          : const Icon(Icons.send, color: Colors.amber),
                      onPressed: _isSending ? null : () => _sendMessage(),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
