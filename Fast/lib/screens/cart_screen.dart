import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_state.dart';
import '../utils/constants.dart';

class CartScreen extends StatefulWidget {
  const CartScreen({Key? key}) : super(key: key);

  @override
  State<CartScreen> createState() => _CartScreenState();
}

class _CartScreenState extends State<CartScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _phoneController = TextEditingController();
  final _addressController = TextEditingController();

  String _selectedPaymentMethod = 'cash';
  final TextEditingController _accountNumberController = TextEditingController();
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = Provider.of<AppState>(context, listen: false);
      _syncUserData(appState);
    });
  }

  void _syncUserData(AppState appState) {
    if (appState.userProfile != null) {
      _nameController.text =
          (appState.userProfile?['name'] ?? '').toString().trim();
      _phoneController.text =
          (appState.userProfile?['phone'] ?? '').toString().trim();
      _addressController.text =
          (appState.userProfile?['address'] ?? '').toString().trim();
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _addressController.dispose();
    _accountNumberController.dispose();
    super.dispose();
  }

  String _formatCartItemsForOrder(AppState appState) {
    if (appState.cartItems.isEmpty) return 'طلب عام من السلة';
    final lines = <String>[];
    for (var i = 0; i < appState.cartItems.length; i++) {
      final item = appState.cartItems[i];
      final cleanName = item.name.trim();
      final cleanDesc = item.description.trim();
      final priceLabel = item.price <= 0 ? ' — السعر: يحدد لاحقاً' : '';
      final descPart = cleanDesc.isNotEmpty ? ' [الوصف: $cleanDesc]' : '';
      lines.add(
          '${i + 1}- $cleanName (الكمية: ${item.quantity})$descPart$priceLabel');
    }
    return lines.join(' / ');
  }

  Future<void> _submitOrder(
    BuildContext context,
    AppState appState,
    BuildContext dialogContext,
    void Function(void Function()) setDialogState,
  ) async {
    if (_isSubmitting) return;
    _syncUserData(appState);
    if (!(_formKey.currentState?.validate() ?? false)) return;

    FocusScope.of(dialogContext).unfocus();

    final itemsDescription = _formatCartItemsForOrder(appState);
    final lockedName =
        (appState.userProfile?['name'] ?? _nameController.text).toString().trim();
    final lockedPhone =
        (appState.userProfile?['phone'] ?? _phoneController.text).toString().trim();
    final lockedAddress =
        (appState.userProfile?['address'] ?? _addressController.text)
            .toString()
            .trim();

    if (mounted) {
      setState(() => _isSubmitting = true);
    }
    setDialogState(() {});

    try {
      await appState.createOrder(
        customerName: lockedName,
        phone: lockedPhone,
        address: lockedAddress,
        itemsDesc: itemsDescription,
        productsTotal: appState.totalAmount,
        paymentMethod: _selectedPaymentMethod,
        paymentAccount: _accountNumberController.text.trim().isNotEmpty
            ? _accountNumberController.text.trim()
            : 'نقدي',
      );
      if (!context.mounted) return;
      if (Navigator.canPop(dialogContext)) {
        Navigator.pop(dialogContext);
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'تم استلام طلبك بنجاح ✅ رمز المتابعة: ${appState.lastOrderTrackingCode ?? '—'}',
          ),
        ),
      );
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر إرسال الطلب: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSubmitting = false);
      }
      if (dialogContext.mounted) {
        try {
          setDialogState(() {});
        } catch (_) {}
      }
    }
  }

  void _showCheckoutDialog(BuildContext context, AppState appState) {
    if (_isSubmitting) return;
    _isSubmitting = false;
    _syncUserData(appState);

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) => PopScope(
          canPop: !_isSubmitting,
          child: GestureDetector(
            onTap: () => FocusScope.of(context).unfocus(),
            child: AlertDialog(
              backgroundColor: const Color(0xFF1E1E1E),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16)),
              title: const Text(
                'بيانات التوصيل وطريقة الدفع 💳',
                style: TextStyle(
                    color: AppConstants.gold, fontWeight: FontWeight.bold),
              ),
              content: SingleChildScrollView(
                child: Form(
                  key: _formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_isSubmitting)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.only(bottom: 14),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppConstants.gold.withOpacity(0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: AppConstants.gold.withOpacity(0.5)),
                          ),
                          child: const Row(
                            children: [
                              SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  color: AppConstants.gold,
                                  strokeWidth: 2.2,
                                ),
                              ),
                              SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  'جاري إرسال طلبك وتأكيده الآن، يرجى الانتظار لحظات...',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.05),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: Colors.white12),
                        ),
                        child: const Row(
                          children: [
                            Icon(Icons.lock_outline,
                                size: 16, color: AppConstants.gold),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'هذه بياناتك المسجّلة في الحساب للعرض فقط، لتعديلها يرجى الانتقال إلى الملف الشخصي.',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      TextFormField(
                        controller: _nameController,
                        readOnly: true,
                        enableInteractiveSelection: false,
                        style: const TextStyle(color: Colors.white70),
                        decoration: const InputDecoration(
                          labelText: 'الاسم الكامل',
                          labelStyle: TextStyle(color: Colors.grey),
                          suffixIcon: Icon(Icons.lock_outline,
                              size: 18, color: Colors.grey),
                          border: OutlineInputBorder(),
                          filled: true,
                          fillColor: Color(0xFF121212),
                        ),
                        validator: (v) => v == null || v.trim().isEmpty
                            ? 'يرجى إكمال الاسم من الملف الشخصي أولاً'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: _phoneController,
                        readOnly: true,
                        enableInteractiveSelection: false,
                        keyboardType: TextInputType.phone,
                        style: const TextStyle(color: Colors.white70),
                        decoration: const InputDecoration(
                          labelText: 'رقم الهاتف',
                          labelStyle: TextStyle(color: Colors.grey),
                          suffixIcon: Icon(Icons.lock_outline,
                              size: 18, color: Colors.grey),
                          border: OutlineInputBorder(),
                          filled: true,
                          fillColor: Color(0xFF121212),
                        ),
                        validator: (v) => v == null || v.trim().length < 9
                            ? 'يرجى التحقق من رقم الهاتف في الملف الشخصي'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: _addressController,
                        readOnly: true,
                        enableInteractiveSelection: false,
                        maxLines: 2,
                        minLines: 1,
                        style: const TextStyle(color: Colors.white70),
                        decoration: const InputDecoration(
                          labelText: 'العنوان التفصيلي (تعز)',
                          labelStyle: TextStyle(color: Colors.grey),
                          suffixIcon: Icon(Icons.lock_outline,
                              size: 18, color: Colors.grey),
                          border: OutlineInputBorder(),
                          filled: true,
                          fillColor: Color(0xFF121212),
                        ),
                        validator: (v) => v == null || v.trim().isEmpty
                            ? 'يرجى تحديد العنوان من الملف الشخصي أولاً'
                            : null,
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'اختر طريقة الدفع:',
                        style: TextStyle(
                            color: AppConstants.gold,
                            fontWeight: FontWeight.bold,
                            fontSize: 14),
                      ),
                      const SizedBox(height: 8),
                      DropdownButtonFormField<String>(
                        value: _selectedPaymentMethod,
                        dropdownColor: const Color(0xFF1E1E1E),
                        style: const TextStyle(color: Colors.white),
                        decoration: const InputDecoration(
                          border: OutlineInputBorder(),
                          filled: true,
                          fillColor: Color(0xFF121212),
                        ),
                        items: const [
                          DropdownMenuItem(
                              value: 'cash',
                              child: Text('💵 الدفع نقداً عند الاستلام فقط')),
                        ],
                        onChanged: _isSubmitting
                            ? null
                            : (val) {
                                setDialogState(() {
                                  _selectedPaymentMethod = val ?? 'cash';
                                });
                              },
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: _isSubmitting ? null : () => Navigator.pop(ctx),
                  child:
                      const Text('إغلاق', style: TextStyle(color: Colors.grey)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppConstants.gold,
                    foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: _isSubmitting
                      ? null
                      : () =>
                          _submitOrder(context, appState, ctx, setDialogState),
                  child: _isSubmitting
                      ? const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                  color: Colors.black, strokeWidth: 2),
                            ),
                            SizedBox(width: 8),
                            Text('جاري الإرسال...',
                                style: TextStyle(fontWeight: FontWeight.bold)),
                          ],
                        )
                      : const Text('تأكيد وإرسال',
                          style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1E1E1E),
            title: const Text(
              'سلة المشتريات 🛒',
              style: TextStyle(
                  color: AppConstants.gold, fontWeight: FontWeight.bold),
            ),
          ),
          body: appState.cartItems.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: const [
                      Icon(Icons.shopping_cart_outlined,
                          size: 70, color: Colors.grey),
                      SizedBox(height: 12),
                      Text('السلة فارغة حالياً',
                          style: TextStyle(color: Colors.grey, fontSize: 16)),
                    ],
                  ),
                )
              : Column(
                  children: [
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.all(10),
                        itemCount: appState.cartItems.length,
                        itemBuilder: (ctx, i) {
                          final item = appState.cartItems[i];
                          final hasDesc = item.description.trim().isNotEmpty;
                          final priceText = item.price <= 0
                              ? 'السعر: يحدد لاحقاً'
                              : '${item.lineTotal.toStringAsFixed(0)} ر.ي';
                          return Card(
                            color: const Color(0xFF1E1E1E),
                            margin: const EdgeInsets.symmetric(vertical: 6),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14)),
                            child: ListTile(
                              title: Text(item.name,
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold)),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (hasDesc)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 4),
                                      child: Text(
                                        'الوصف: ${item.description.trim()}',
                                        style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 12),
                                      ),
                                    ),
                                  Padding(
                                    padding: const EdgeInsets.only(top: 4),
                                    child: Text(
                                      priceText,
                                      style: const TextStyle(
                                          color: AppConstants.gold,
                                          fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                ],
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    icon: _isSubmitting
                                        ? const Icon(
                                            Icons.remove_circle_outline,
                                            color: Colors.grey)
                                        : const Icon(
                                            Icons.remove_circle_outline,
                                            color: Colors.redAccent),
                                    onPressed: _isSubmitting
                                        ? null
                                        : () => appState.updateQuantity(
                                            item.id, -1),
                                  ),
                                  Text('${item.quantity}',
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 15)),
                                  IconButton(
                                    icon: _isSubmitting
                                        ? const Icon(Icons.add_circle_outline,
                                            color: Colors.grey)
                                        : const Icon(Icons.add_circle_outline,
                                            color: Colors.greenAccent),
                                    onPressed: _isSubmitting
                                        ? null
                                        : () =>
                                            appState.updateQuantity(item.id, 1),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: const BoxDecoration(
                        color: Color(0xFF1E1E1E),
                        borderRadius:
                            BorderRadius.vertical(top: Radius.circular(20)),
                      ),
                      child: Column(
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text('إجمالي القطع:',
                                  style: TextStyle(color: Colors.white70)),
                              Text('${appState.totalCartItemsCount} قطعة',
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold)),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text('الإجمالي المالي:',
                                  style: TextStyle(color: Colors.white70)),
                              Text(
                                  '${appState.totalAmount.toStringAsFixed(0)} ر.ي',
                                  style: const TextStyle(
                                      color: AppConstants.gold,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16)),
                            ],
                          ),
                          const SizedBox(height: 14),
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: appState.isStoreOpen
                                    ? AppConstants.gold
                                    : Colors.grey[800],
                                foregroundColor: Colors.black,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12)),
                              ),
                              onPressed:
                                  (appState.isStoreOpen && !_isSubmitting)
                                      ? () =>
                                          _showCheckoutDialog(context, appState)
                                      : null,
                              child: Text(
                                appState.isStoreOpen
                                    ? 'إتمام الطلب 🚀'
                                    : 'المتجر مغلق حالياً',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 15),
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  ],
                ),
        ),
      ),
    );
  }
}
