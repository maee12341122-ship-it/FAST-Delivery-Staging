import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import '../../providers/app_state.dart';
import 'map_location_screen.dart';

class CustomDeliveryScreen extends StatefulWidget {
  final String? token;

  const CustomDeliveryScreen({super.key, this.token});

  @override
  State<CustomDeliveryScreen> createState() => _CustomDeliveryScreenState();
}

class _CustomDeliveryScreenState extends State<CustomDeliveryScreen> {
  final _formKey = GlobalKey<FormState>();

  // حقول الربط الثلاثي (من أين، إلى أين، وصف الغرض والملاحظات)
  final TextEditingController _pickupController = TextEditingController();
  final TextEditingController _dropoffController = TextEditingController();
  final TextEditingController _itemDescriptionController =
      TextEditingController();
  final TextEditingController _notesController = TextEditingController();

  final FocusNode _pickupFocus = FocusNode();
  final FocusNode _dropoffFocus = FocusNode();
  final FocusNode _itemFocus = FocusNode();
  final FocusNode _notesFocus = FocusNode();

  LatLng? _pickupLatLng;
  LatLng? _dropoffLatLng;

  bool _isLoading = false;

  @override
  void dispose() {
    _pickupController.dispose();
    _dropoffController.dispose();
    _itemDescriptionController.dispose();
    _notesController.dispose();
    _pickupFocus.dispose();
    _dropoffFocus.dispose();
    _itemFocus.dispose();
    _notesFocus.dispose();
    super.dispose();
  }

  /// التحقق من صحة الإحداثيات وتصحيح الترتيب إن كان خط الطول (lng) مسبوقاً على خط العرض (lat)
  LatLng? _sanitizeLatLng(double? rawA, double? rawB) {
    if (rawA == null || rawB == null) return null;
    if (rawA == 0.0 || rawB == 0.0) return null;
    if (!rawA.isFinite || !rawB.isFinite) return null;

    double lat = rawA;
    double lng = rawB;

    final bool aLooksLikeLngInYemen = lat >= 41.0 && lat <= 56.0;
    final bool bLooksLikeLatInYemen = lng >= 11.0 && lng <= 20.0;
    if (aLooksLikeLngInYemen && bLooksLikeLatInYemen) {
      lat = rawB;
      lng = rawA;
    } else if (lat.abs() > 90 && lng.abs() <= 90) {
      lat = rawB;
      lng = rawA;
    }

    if (lat.abs() > 90 || lng.abs() > 180) return null;
    return LatLng(lat, lng);
  }

  LatLng? _extractLatLngFromText(String? text) {
    if (text == null || text.trim().isEmpty) return null;
    final pairMatch = RegExp(
      r'([+-]?\d+(?:\.\d+)?)\s*[,،]\s*([+-]?\d+(?:\.\d+)?)',
    ).firstMatch(text);
    if (pairMatch != null) {
      final a = double.tryParse(pairMatch.group(1) ?? '');
      final b = double.tryParse(pairMatch.group(2) ?? '');
      final sanitized = _sanitizeLatLng(a, b);
      if (sanitized != null) return sanitized;
    }
    return null;
  }

  String _formatCoords(LatLng point) {
    final clean = _sanitizeLatLng(point.latitude, point.longitude) ?? point;
    return '(${clean.latitude.toStringAsFixed(5)}, ${clean.longitude.toStringAsFixed(5)})';
  }

  String _cleanAddressLabel(String rawText) {
    return rawText
        .replaceAll(RegExp(r'\(\s*الإحداثيات:.*?\)\s*'), '')
        .replaceAll(
            RegExp(r'\(\s*[+-]?\d+(?:\.\d+)?\s*[,،]\s*[+-]?\d+(?:\.\d+)?\s*\)'),
            '')
        .replaceAll('⬅️', '')
        .replaceAll('➡️', '')
        .replaceAll('من:', '')
        .replaceAll('إلى:', '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  // اختيار الموقع إما من الخريطة أو من العناوين المحفوظة بشكل متسلسل
  Future<void> _pickLocationOptions({
    required TextEditingController targetController,
    required bool isPickup,
  }) async {
    FocusScope.of(context).unfocus();
    HapticFeedback.selectionClick();

    final String? chosenAction = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'اختر مصدر العنوان 📍',
                style: TextStyle(
                    color: Colors.amber,
                    fontSize: 16,
                    fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 16),
              ListTile(
                tileColor: const Color(0xFF121212),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
                leading: const Icon(Icons.map, color: Colors.amber),
                title: const Text('تحديد من الخريطة التفاعلية 🗺️',
                    style: TextStyle(
                        color: Colors.white, fontWeight: FontWeight.bold)),
                trailing: const Icon(Icons.arrow_forward_ios,
                    size: 16, color: Colors.grey),
                onTap: () => Navigator.pop(sheetContext, 'map'),
              ),
              const SizedBox(height: 10),
              ListTile(
                tileColor: const Color(0xFF121212),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
                leading: const Icon(Icons.bookmark, color: Colors.amber),
                title: const Text('من العناوين المحفوظة 🏠',
                    style: TextStyle(
                        color: Colors.white, fontWeight: FontWeight.bold)),
                trailing: const Icon(Icons.arrow_forward_ios,
                    size: 16, color: Colors.grey),
                onTap: () => Navigator.pop(sheetContext, 'saved'),
              ),
              const SizedBox(height: 10),
            ],
          ),
        ),
      ),
    );

    if (!mounted || chosenAction == null) return;

    if (chosenAction == 'map') {
      final currentPoint = isPickup ? _pickupLatLng : _dropoffLatLng;
      final currentText = _cleanAddressLabel(targetController.text);

      final result = await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) => MapLocationScreen(
            initialPoint: currentPoint,
            initialAddress: currentText.isNotEmpty ? currentText : null,
            showCourierLive: false,
          ),
        ),
      );
      if (!mounted || result == null || result is! Map) return;

      final dynamic rawLatLng = result['customerLatLng'] ?? result['latLng'];
      LatLng? pickedPoint;
      if (rawLatLng is LatLng) {
        pickedPoint = _sanitizeLatLng(rawLatLng.latitude, rawLatLng.longitude);
      }
      pickedPoint ??= _extractLatLngFromText(result['address']?.toString());

      final cleanedAddress =
          _cleanAddressLabel((result['address'] ?? '').toString());

      setState(() {
        targetController.text = cleanedAddress.isNotEmpty
            ? cleanedAddress
            : 'موقع محدد من الخريطة';
        if (isPickup) {
          _pickupLatLng = pickedPoint;
        } else {
          _dropoffLatLng = pickedPoint;
        }
      });
    } else if (chosenAction == 'saved') {
      await _showSavedAddressesDialog(
        targetController: targetController,
        isPickup: isPickup,
      );
    }
  }

  // نافذة اختيار العنوان من العناوين المحفوظة للمستخدم
  Future<void> _showSavedAddressesDialog({
    required TextEditingController targetController,
    required bool isPickup,
  }) async {
    final appState = Provider.of<AppState>(context, listen: false);

    if (appState.userAddresses.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text(
                'لا توجد عناوين محفوظة مسبقاً. يمكنك إضافتها من صفحة حسابي 🏠')),
      );
      return;
    }

    final String? selectedAddressText = await showDialog<String>(
      context: context,
      builder: (dialogContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          title: const Row(
            children: [
              Icon(Icons.bookmark, color: Colors.amber),
              SizedBox(width: 8),
              Text('عناوينك المحفوظة 📍',
                  style: TextStyle(color: Colors.amber, fontSize: 16)),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 250,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: appState.userAddresses.length,
              itemBuilder: (context, index) {
                final addr = appState.userAddresses[index];
                return Card(
                  color: const Color(0xFF121212),
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  child: ListTile(
                    title: Text(addr.title,
                        style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13)),
                    subtitle: Text('${addr.area} - ${addr.details}',
                        style:
                            const TextStyle(color: Colors.grey, fontSize: 11)),
                    trailing: const Icon(Icons.arrow_forward_ios,
                        color: Colors.amber, size: 14),
                    onTap: () => Navigator.pop(
                      dialogContext,
                      '${addr.title}: ${addr.area} - ${addr.details}',
                    ),
                  ),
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
    );

    if (!mounted || selectedAddressText == null) return;
    final parsedPoint = _extractLatLngFromText(selectedAddressText);
    final cleanedText = _cleanAddressLabel(selectedAddressText);

    setState(() {
      targetController.text = cleanedText;
      if (isPickup) {
        _pickupLatLng = parsedPoint;
      } else {
        _dropoffLatLng = parsedPoint;
      }
    });
  }

  Future<void> _submitOrder(AppState appState) async {
    if (_isLoading) return;
    FocusScope.of(context).unfocus();

    if (!_formKey.currentState!.validate()) return;

    final phoneRaw = appState.userProfile?['phone']?.toString().trim() ?? '';
    if (appState.userProfile == null || phoneRaw.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('الرجاء تسجيل الدخول برقم الهاتف أولاً ⚠️')),
      );
      return;
    }

    setState(() {
      _isLoading = true;
    });

    try {
      final customerName =
          (appState.userProfile?['name'] ?? 'عميل').toString().trim();
      final pickup = _cleanAddressLabel(_pickupController.text);
      final dropoff = _cleanAddressLabel(_dropoffController.text);
      final itemDesc = _itemDescriptionController.text.trim();
      final notes = _notesController.text.trim();

      final LatLng? cleanPickupPoint = _pickupLatLng != null
          ? _sanitizeLatLng(_pickupLatLng!.latitude, _pickupLatLng!.longitude)
          : null;
      final LatLng? cleanDropoffPoint = _dropoffLatLng != null
          ? _sanitizeLatLng(
              _dropoffLatLng!.latitude, _dropoffLatLng!.longitude)
          : null;

      final pickupCoordsStr =
          cleanPickupPoint != null ? ' ${_formatCoords(cleanPickupPoint)}' : '';
      final dropoffCoordsStr = cleanDropoffPoint != null
          ? ' ${_formatCoords(cleanDropoffPoint)}'
          : '';

      // اعتماد إحداثيات التسليم (أو الاستلام كبديل) بصيغة موحدة ونظيفة لربطها بخريطة التتبع والمندوب
      final LatLng? primaryCustomerPoint = cleanDropoffPoint ?? cleanPickupPoint;
      final primaryCoordsTag = primaryCustomerPoint != null
          ? ' (الإحداثيات: ${_formatCoords(primaryCustomerPoint)})'
          : '';

      // دمج تفاصيل النقل والمسار في وصف الطلب والعنوان لترسل للإدارة والمندوب بدقة
      final fullAddress = 'من: $pickup ➡️ إلى: $dropoff$primaryCoordsTag';
      final itemsDesc = '📦 [خدمة وصل لي الخاصة]\n'
          '📍 مكان الاستلام: $pickup$pickupCoordsStr\n'
          '🎯 مكان التوصيل: $dropoff$dropoffCoordsStr\n'
          '🏷️ الغرض: $itemDesc${notes.isNotEmpty ? '\n💬 ملاحظات: $notes' : ''}';

      // 1) إنشاء الطلب وتسجيله
      await appState.createOrder(
        customerName: customerName.isNotEmpty ? customerName : 'عميل',
        phone: phoneRaw,
        address: fullAddress,
        itemsDesc: itemsDesc,
        productsTotal: 0.0,
        paymentMethod: 'cash',
        paymentAccount: 'cash_on_delivery',
      );

      if (!mounted) return;

      // 2) تفريغ الحقول والإحداثيات بشكل تسلسلي بعد نجاح الإرسال
      _pickupController.clear();
      _dropoffController.clear();
      _itemDescriptionController.clear();
      _notesController.clear();
      _pickupLatLng = null;
      _dropoffLatLng = null;

      // 3) إظهار التنبيه والعودة للشاشة السابقة
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content:
                Text('تم إرسال طلب "وصل لي" بنجاح، بانتظار تسعير الإدارة 🚀')),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(
                'فشل إرسال الطلب: ${e.toString().replaceAll('Exception: ', '')} ❌')),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  Widget _buildPinnedCoordsBadge(LatLng point, String label) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, right: 4),
      child: Row(
        children: [
          const Icon(Icons.gps_fixed, color: Colors.greenAccent, size: 14),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '$label مثبتة على الخريطة: ${_formatCoords(point)}',
              style: const TextStyle(
                color: Colors.greenAccent,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: PopScope(
        canPop: !_isLoading,
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            backgroundColor: const Color(0xFF121212),
            appBar: AppBar(
              backgroundColor: const Color(0xFF1E1E1E),
              title: const Text('خدمة "وصل لي" الخاصة 🛵',
                  style: TextStyle(
                      color: Colors.amber, fontWeight: FontWeight.bold)),
              iconTheme: const IconThemeData(color: Colors.amber),
            ),
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16.0),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.amber.withOpacity(0.1),
                        borderRadius: BorderRadius.circular(12),
                        border:
                            Border.all(color: Colors.amber.withOpacity(0.3)),
                      ),
                      child: const Text(
                        'خدمة توصيل الأغراض من نقطة إلى نقطة (من أين وإلى أين). حدد موقع الاستلام، موقع التوصيل، ووصف الغرض، وسيقوم المشرف بتحديد رسوم التوصيل وإرسالها لك.',
                        style: TextStyle(
                            color: Colors.white70, fontSize: 13, height: 1.4),
                      ),
                    ),
                    const SizedBox(height: 20),

                    // 1️⃣ حقل الاستلام (من أين)
                    TextFormField(
                      controller: _pickupController,
                      focusNode: _pickupFocus,
                      enabled: !_isLoading,
                      textInputAction: TextInputAction.next,
                      onFieldSubmitted: (_) =>
                          FocusScope.of(context).requestFocus(_dropoffFocus),
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: 'من أين نستلم الغرض؟ (مكان الاستلام)*',
                        labelStyle: const TextStyle(color: Colors.grey),
                        border: const OutlineInputBorder(),
                        filled: true,
                        fillColor: const Color(0xFF1E1E1E),
                        prefixIcon:
                            const Icon(Icons.trip_origin, color: Colors.amber),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.location_searching,
                              color: Colors.amber),
                          tooltip: 'اختر من الخريطة أو العناوين',
                          onPressed: _isLoading
                              ? null
                              : () => _pickLocationOptions(
                                    targetController: _pickupController,
                                    isPickup: true,
                                  ),
                        ),
                      ),
                      validator: (value) => value == null || value.trim().isEmpty
                          ? 'الرجاء تحديد مكان الاستلام'
                          : null,
                    ),
                    if (_pickupLatLng != null)
                      _buildPinnedCoordsBadge(
                          _pickupLatLng!, 'إحداثيات الاستلام'),
                    const SizedBox(height: 14),

                    // 2️⃣ حقل التوصيل (إلى أين)
                    TextFormField(
                      controller: _dropoffController,
                      focusNode: _dropoffFocus,
                      enabled: !_isLoading,
                      textInputAction: TextInputAction.next,
                      onFieldSubmitted: (_) =>
                          FocusScope.of(context).requestFocus(_itemFocus),
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: 'إلى أين نوصّل الغرض؟ (مكان التسليم)*',
                        labelStyle: const TextStyle(color: Colors.grey),
                        border: const OutlineInputBorder(),
                        filled: true,
                        fillColor: const Color(0xFF1E1E1E),
                        prefixIcon: const Icon(Icons.location_on,
                            color: Colors.redAccent),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.location_searching,
                              color: Colors.amber),
                          tooltip: 'اختر من الخريطة أو العناوين',
                          onPressed: _isLoading
                              ? null
                              : () => _pickLocationOptions(
                                    targetController: _dropoffController,
                                    isPickup: false,
                                  ),
                        ),
                      ),
                      validator: (value) => value == null || value.trim().isEmpty
                          ? 'الرجاء تحديد مكان التوصيل'
                          : null,
                    ),
                    if (_dropoffLatLng != null)
                      _buildPinnedCoordsBadge(
                          _dropoffLatLng!, 'إحداثيات التسليم'),
                    const SizedBox(height: 14),

                    // 3️⃣ وصف الغرض أو الشحنة
                    TextFormField(
                      controller: _itemDescriptionController,
                      focusNode: _itemFocus,
                      enabled: !_isLoading,
                      maxLines: 2,
                      textInputAction: TextInputAction.next,
                      onFieldSubmitted: (_) =>
                          FocusScope.of(context).requestFocus(_notesFocus),
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'ما هو أصل أو نوع الغرض المراد نقله؟*',
                        labelStyle: TextStyle(color: Colors.grey),
                        hintText:
                            'مثال: أوراق رسمية، صندوق هدايا، أدوية، طرد...',
                        hintStyle: TextStyle(color: Colors.grey, fontSize: 12),
                        border: OutlineInputBorder(),
                        filled: true,
                        fillColor: Color(0xFF1E1E1E),
                        prefixIcon: Icon(Icons.inventory_2_outlined,
                            color: Colors.amber),
                      ),
                      validator: (value) => value == null || value.trim().isEmpty
                          ? 'الرجاء كتابة وصف الغرض أو الشحنة'
                          : null,
                    ),
                    const SizedBox(height: 14),

                    // 4️⃣ ملاحظات إضافية
                    TextFormField(
                      controller: _notesController,
                      focusNode: _notesFocus,
                      enabled: !_isLoading,
                      maxLines: 2,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'ملاحظات إضافية للمندوب (اختياري)',
                        labelStyle: TextStyle(color: Colors.grey),
                        border: OutlineInputBorder(),
                        filled: true,
                        fillColor: Color(0xFF1E1E1E),
                        prefixIcon:
                            Icon(Icons.note_alt_outlined, color: Colors.amber),
                      ),
                    ),
                    const SizedBox(height: 24),

                    // زر الإرسال
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.amber,
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed:
                          _isLoading ? null : () => _submitOrder(appState),
                      child: _isLoading
                          ? const SizedBox(
                              height: 20,
                              width: 20,
                              child: CircularProgressIndicator(
                                  color: Colors.black, strokeWidth: 2),
                            )
                          : const Text(
                              'إرسال طلب "وصل لي" 🚀',
                              style: TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 16),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
