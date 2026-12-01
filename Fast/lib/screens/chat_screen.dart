import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../providers/app_state.dart';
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

  final TextEditingController _msgController = TextEditingController();
  final FocusNode _msgFocus = FocusNode();
  final ScrollController _scrollController = ScrollController();
  final ImagePicker _imagePicker = ImagePicker();

  List<Map<String, dynamic>> _messages = [];
  final Map<String, Uint8List> _decodedImageCache = {};
  bool _isLoadingInitial = true;
  bool _isSending = false;
  bool _isUploadingImage = false;
  String? _loadError;

  Timer? _pollingTimer;
  RealtimeChannel? _chatChannel;
  int _lastMessageCount = 0;

  @override
  void initState() {
    super.initState();
    NotificationService.activeChatOrderId = widget.orderId;
    NotificationService.currentUserRole = widget.userRole;
    _initChatSync();
  }

  @override
  void dispose() {
    if (NotificationService.activeChatOrderId == widget.orderId) {
      NotificationService.activeChatOrderId = null;
    }
    _pollingTimer?.cancel();
    if (_chatChannel != null) {
      unawaited(Supabase.instance.client.removeChannel(_chatChannel!));
    }
    _msgController.dispose();
    _msgFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  dynamic get _parsedOrderId => int.tryParse(widget.orderId) ?? widget.orderId;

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

  Future<void> _initChatSync() async {
    await _fetchMessagesHttp(showLoader: true);
    _subscribeRealtimeSafely();
    _pollingTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (mounted) {
        unawaited(_fetchMessagesHttp(showLoader: false));
      }
    });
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

      final list = rows.map((row) => Map<String, dynamic>.from(row)).toList();

      if (!mounted) return;
      setState(() {
        _messages = list;
        _isLoadingInitial = false;
        _loadError = null;
      });
      _scrollToBottomIfNeeded(list.length);
    } catch (e) {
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
          .channel('order_chat_${widget.orderId}')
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
                setState(() {
                  _messages.removeWhere(
                    (m) => (m['id']?.toString() ?? '').startsWith('temp_'),
                  );
                  _messages.add(newMsg);
                });
                _scrollToBottomIfNeeded(_messages.length);
              }
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('تعذر تفعيل Realtime للشات، الاعتماد على التحديث الدوري: $e');
    }
  }

  void _scrollToBottomIfNeeded(int currentCount) {
    if (currentCount == _lastMessageCount) return;
    _lastMessageCount = currentCount;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  String _buildChatTitle() {
    return 'محادثة الطلب الموحدة • طلب #${widget.orderId}';
  }

  Color _getSenderBadgeColor(String senderType) {
    switch (senderType) {
      case 'admin':
        return Colors.amberAccent;
      case 'courier':
        return Colors.lightBlueAccent;
      default:
        return Colors.greenAccent;
    }
  }

  Uint8List? _decodeBase64Cached(String rawB64) {
    final cleaned = rawB64.contains(',') ? rawB64.split(',').last.trim() : rawB64.trim();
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
                      child: const Icon(Icons.photo_library, color: Colors.amber),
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
    required String dataUri,
    required String caption,
  }) async {
    final client = Supabase.instance.client;
    try {
      // الحفظ المباشر داخل جدول messages في قاعدة البيانات (في message_text و image_url معاً)
      await client.from('messages').insert({
        'order_id': _parsedOrderId,
        'sender_type': widget.userRole,
        'target_chat': targetChat,
        'message_text': encodedPayload,
        'image_url': dataUri,
      });
      return;
    } catch (e) {
      debugPrint('إدراج مع عمود image_url تعذر، التراجع للدالة القياسية: $e');
    }

    final appState = context.read<AppState>();
    await appState.sendChatMessage(
      widget.orderId,
      widget.userRole,
      targetChat,
      encodedPayload,
    );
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

      // ضغط وتحويل الصورة إلى Base64 وحفظها مباشرة داخل قاعدة البيانات بدون الحاجة لـ Storage Bucket
      final b64 = base64Encode(bytes);
      _decodedImageCache[b64] = bytes;
      final dataUri = 'data:image/jpeg;base64,$b64';
      final encodedPayload = caption.isNotEmpty
          ? '$_imgDataPrefix$b64\n$caption'
          : '$_imgDataPrefix$b64';

      final targetChat =
          widget.targetChat.isNotEmpty ? widget.targetChat : 'unified_order_chat';
      final tempId = 'temp_${DateTime.now().microsecondsSinceEpoch}';
      final optimisticMsg = <String, dynamic>{
        'id': tempId,
        'order_id': _parsedOrderId,
        'sender_type': widget.userRole,
        'target_chat': targetChat,
        'message_text': encodedPayload,
        'image_url': dataUri,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      };

      if (mounted) {
        setState(() {
          _messages.add(optimisticMsg);
        });
        _scrollToBottomIfNeeded(_messages.length);
      }

      await _saveImageMessageToDatabase(
        targetChat: targetChat,
        encodedPayload: encodedPayload,
        dataUri: dataUri,
        caption: caption,
      );

      if (!mounted) return;
      unawaited(_fetchMessagesHttp(showLoader: false));
    } catch (e) {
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

  Future<void> _sendMessage() async {
    if (_isSending) return;
    final text = _msgController.text.trim();
    if (text.isEmpty) return;

    setState(() => _isSending = true);
    final appState = context.read<AppState>();
    HapticFeedback.lightImpact();

    final tempId = 'temp_${DateTime.now().microsecondsSinceEpoch}';
    final optimisticMsg = <String, dynamic>{
      'id': tempId,
      'order_id': _parsedOrderId,
      'sender_type': widget.userRole,
      'target_chat': 'unified_order_chat',
      'message_text': text,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };

    setState(() {
      _messages.add(optimisticMsg);
      _msgController.clear();
    });
    _scrollToBottomIfNeeded(_messages.length);

    try {
      await appState.sendChatMessage(
        widget.orderId,
        widget.userRole,
        widget.targetChat.isNotEmpty ? widget.targetChat : 'unified_order_chat',
        text,
      );

      if (!mounted) return;
      _msgFocus.requestFocus();
      unawaited(_fetchMessagesHttp(showLoader: false));
    } catch (e) {
      if (mounted) {
        setState(() {
          _messages.removeWhere((m) => m['id'] == tempId);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تعذر إرسال الرسالة، تحقق من الاتصال وحاول مجدداً'),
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

    if (rawText.startsWith(_imgDataPrefix)) {
      final content = rawText.substring(_imgDataPrefix.length);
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
      return const Text(
        'صورة مرفقة 📷',
        style: TextStyle(color: Colors.white, fontSize: 13),
      );
    }

    if (rawText.startsWith(_imgPrefix)) {
      final content = rawText.substring(_imgPrefix.length);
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
              if (rawText.trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  rawText,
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
            if (rawText.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                rawText,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ],
        );
      }
    }

    return Text(
      rawText,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 13,
      ),
    );
  }

  Widget _buildLinkedOrderBanner(BuildContext context, AppState appState) {
    final matched = appState.orders.where(
      (o) => o['id']?.toString() == widget.orderId,
    );
    if (matched.isEmpty) return const SizedBox.shrink();

    final order = Map<String, dynamic>.from(matched.first);
    final statusRaw = order['status']?.toString() ?? '';
    final statusLabel =
        statusRaw.isNotEmpty ? appState.getArabicStatus(statusRaw) : '';
    final itemsText =
        (order['items_description'] ?? order['items_desc'] ?? '').toString();
    final addressText = (order['address'] ?? '').toString();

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
                  'طلب #${widget.orderId}${statusLabel.isNotEmpty ? ' • $statusLabel' : ''}',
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
                    orderIdParam: widget.orderId,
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

    if (_messages.isEmpty) {
      return const Center(
        child: Text(
          'لا توجد رسائل بعد، ابدأ المحادثة الآن 💬',
          style: TextStyle(color: Colors.grey, fontSize: 13),
        ),
      );
    }

    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.all(12),
      itemCount: _messages.length,
      itemBuilder: (context, index) {
        final msg = _messages[index];
        final String senderType = msg['sender_type']?.toString() ?? '';
        final String timeLabel = _formatTimestamp(msg['created_at']);
        final bool isMe = senderType == widget.userRole;

        final String senderLabel = senderType == 'admin'
            ? 'الإدارة'
            : (senderType == 'courier' ? 'المندوب' : 'العميل');

        return Align(
          alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.all(10),
            constraints: const BoxConstraints(maxWidth: 280),
            decoration: BoxDecoration(
              color: isMe ? Colors.amber[800] : const Color(0xFF1E1E1E),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: Colors.amber.withOpacity(0.2),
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
                  ],
                ),
                const SizedBox(height: 4),
                _buildMessageContent(msg),
              ],
            ),
          ),
        );
      },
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
                const Text(
                  'تجمع المشرف والعميل والمندوب',
                  style: TextStyle(color: Colors.amber, fontSize: 10),
                ),
              ],
            ),
            iconTheme: const IconThemeData(color: Colors.amber),
            actions: [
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
              Expanded(child: _buildMessagesBody()),
              if (_isUploadingImage)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  color: const Color(0xFF1E1E1E),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.amber,
                        ),
                      ),
                      SizedBox(width: 8),
                      Text(
                        'جاري تجهيز وإرسال الصورة...',
                        style: TextStyle(color: Colors.amber, fontSize: 12),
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
                      onPressed: _isSending ? null : _sendMessage,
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
