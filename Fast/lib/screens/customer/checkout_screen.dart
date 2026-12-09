import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../providers/app_state.dart';
import '../order_tracking_screen.dart';
import 'map_location_screen.dart';

class CheckoutScreen extends StatefulWidget {
  const CheckoutScreen({super.key});

  @override
  State<CheckoutScreen> createState() => _CheckoutScreenState();
}

class _CheckoutScreenState extends State<CheckoutScreen> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _phoneController = TextEditingController();
  final TextEditingController _addressDescriptionController =
      TextEditingController();
  final TextEditingController _couponController = TextEditingController();

  String _selectedPaymentMethod = 'cash';
  bool _isSubmitting = false;

  static const String _karimiAccountNumber = '2655872';

  String _normalizeYemenDigits(String phone) {
    var d = phone.replaceAll(RegExp(r'[^0-9]'), '');
    if (d.startsWith('00967') && d.length > 9) d = d.substring(5);
    if (d.startsWith('967') && d.length > 9) d = d.substring(3);
    if (d.startsWith('0') && d.length > 9) d = d.substring(1);
    return d.trim();
  }

  bool _isValidYemenMobileDigits(String digits) {
    final normalized = _normalizeYemenDigits(digits);
    return RegExp(r'^(77|78|73|71|70)\d{7}$').hasMatch(normalized);
  }

  String _resolveCustomerAddress(AppState appState) {
    final profileAddr =
        (appState.userProfile?['address'] ?? '').toString().trim();
    if (profileAddr.isNotEmpty) return profileAddr;

    final controllerAddr = _addressDescriptionController.text.trim();
    if (controllerAddr.isNotEmpty) return controllerAddr;

    try {
      final dynamic savedList = (appState as dynamic).savedAddresses;
      if (savedList is List && savedList.isNotEmpty) {
        final preferred = savedList.firstWhere(
          (a) =>
              a is Map &&
              (a['is_default'] == true || a['isDefault'] == true),
          orElse: () => savedList.first,
        );
        if (preferred is Map) {
          final addrText = (preferred['address'] ??
                  preferred['details'] ??
                  preferred['title'] ??
                  '')
              .toString()
              .trim();
          if (addrText.isNotEmpty) return addrText;
        }
      }
    } catch (_) {}

    return '';
  }

  void _syncLockedProfileData(AppState appState) {
    final profile = appState.userProfile;
    if (profile != null) {
      _nameController.text = (profile['name'] ?? '').toString().trim();
      _phoneController.text = (profile['phone'] ?? '').toString().trim();
    }
    final resolvedAddr = _resolveCustomerAddress(appState);
    if (resolvedAddr.isNotEmpty &&
        _addressDescriptionController.text.trim().isEmpty) {
      _addressDescriptionController.text = resolvedAddr;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = Provider.of<AppState>(context, listen: false);
      _syncLockedProfileData(appState);
      setState(() {});
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _addressDescriptionController.dispose();
    _couponController.dispose();
    super.dispose();
  }

  String _formatPrice(double value) {
    if (value % 1 == 0) {
      return value.toInt().toString();
    }
    return value.toStringAsFixed(1);
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.redAccent : null,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);
    final isDark = appState.isDarkMode;
    final accent = isDark ? Colors.amber : const Color(0xFF0D47A1);
    final themeBg = isDark ? const Color(0xFF121212) : const Color(0xFFF7F8FA);
    final cardBg = isDark ? const Color(0xFF1E1E1E) : Colors.white;
    final textColor = isDark ? Colors.white : Colors.black87;

    final String lockedName =
        (appState.userProfile?['name'] ?? _nameController.text)
            .toString()
            .trim();
    final String lockedPhone =
        (appState.userProfile?['phone'] ?? _phoneController.text)
            .toString()
            .trim();
    if (_nameController.text != lockedName) {
      _nameController.text = lockedName;
    }
    if (_phoneController.text != lockedPhone) {
      _phoneController.text = lockedPhone;
    }

    final double subtotal = appState.totalAmount;
    final double discount = appState.couponDiscountAmount;
    final double finalTotal =
        (subtotal - discount) > 0 ? (subtotal - discount) : 0.0;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: themeBg,
        appBar: AppBar(
          backgroundColor: cardBg,
          elevation: 2,
          title: Text(
            'إتمام الطلب وتأكيد البيانات',
            style: TextStyle(
              color: accent,
              fontWeight: FontWeight.bold,
              fontSize: 16,
            ),
          ),
          iconTheme: IconThemeData(color: accent),
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // تنبيه مراجعة الطلب والعنوان
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: accent.withOpacity(0.45)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.info_outline, color: accent, size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'يرجى التأكد من دقة العنوان وتفاصيل الطلب؛ حيث يتعذر التعديل بعد اعتماد الإرسال.',
                        style: TextStyle(
                          color: textColor,
                          fontSize: 12,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // قسم بيانات العميل المجمدة
              Text(
                'بيانات العميل (موثقة من الحساب)',
                style: TextStyle(
                  color: accent,
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: _nameController,
                readOnly: true,
                enabled: false,
                style: TextStyle(
                  color: textColor,
                  fontWeight: FontWeight.bold,
                ),
                decoration: InputDecoration(
                  labelText: 'الاسم الكامل (مجمّد من الحساب)',
                  labelStyle: const TextStyle(color: Colors.grey),
                  prefixIcon: Icon(Icons.lock_outline, color: accent, size: 18),
                  disabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: accent.withOpacity(0.35)),
                  ),
                  filled: true,
                  fillColor:
                      isDark ? const Color(0xFF1E1E1E) : Colors.grey[200],
                ),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _phoneController,
                readOnly: true,
                enabled: false,
                style: TextStyle(
                  color: textColor,
                  fontWeight: FontWeight.bold,
                ),
                decoration: InputDecoration(
                  labelText: 'رقم الهاتف (مجمّد من الحساب)',
                  labelStyle: const TextStyle(color: Colors.grey),
                  prefixIcon: Icon(Icons.lock_outline, color: accent, size: 18),
                  disabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: accent.withOpacity(0.35)),
                  ),
                  filled: true,
                  fillColor:
                      isDark ? const Color(0xFF1E1E1E) : Colors.grey[200],
                ),
              ),
              const SizedBox(height: 18),

              // قسم العنوان والموقع
              Text(
                'موقع وعنوان التوصيل (تعز)',
                style: TextStyle(
                  color: accent,
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: accent,
                    side: BorderSide(color: accent),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: _isSubmitting
                      ? null
                      : () async {
                          final result = await Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const MapLocationScreen(),
                            ),
                          );
                          if (result != null && result is Map && mounted) {
                            final pickedAddress =
                                (result['address'] ?? '').toString().trim();
                            setState(() {
                              _addressDescriptionController.text =
                                  pickedAddress;
                            });
                            if (appState.userProfile != null &&
                                pickedAddress.isNotEmpty) {
                              appState.userProfile!['address'] = pickedAddress;
                            }
                          }
                        },
                  icon: Icon(Icons.map, color: accent),
                  label: const Text(
                    'تحديد الموقع عبر الخريطة والـ GPS',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _addressDescriptionController,
                enabled: !_isSubmitting,
                style: TextStyle(color: textColor),
                maxLines: 2,
                decoration: InputDecoration(
                  labelText: 'العنوان التفصيلي (الحي / الشارع / أقرب معلم)*',
                  labelStyle: const TextStyle(color: Colors.grey),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  filled: true,
                  fillColor: cardBg,
                ),
              ),
              const SizedBox(height: 18),

              // كود الخصم
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _couponController,
                      enabled: !_isSubmitting,
                      style: TextStyle(color: textColor),
                      decoration: InputDecoration(
                        labelText: 'كود الخصم (اختياري)',
                        labelStyle: const TextStyle(color: Colors.grey),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        filled: true,
                        fillColor: cardBg,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: isDark ? Colors.black : Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 16,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: _isSubmitting
                        ? null
                        : () async {
                            final msg = await appState.applyCouponCode(
                              _couponController.text,
                              appState.totalAmount,
                            );
                            if (mounted) {
                              setState(() {});
                              _showSnack(msg);
                            }
                          },
                    child: const Text(
                      'تطبيق',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
              if (appState.activeCouponCode != null) ...[
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'تم تطبيق الكوبون: ${appState.activeCouponCode} (خصم ${_formatPrice(discount)} ر.ي)',
                      style: const TextStyle(
                        color: Colors.green,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    TextButton(
                      onPressed: _isSubmitting
                          ? null
                          : () {
                              appState.removeCoupon();
                              setState(() {});
                            },
                      child: const Text(
                        'إزالة',
                        style: TextStyle(color: Colors.redAccent, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 18),

              // ملخص السلة والفاتورة
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: accent.withOpacity(0.35)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'ملخص المنتجات (${appState.totalCartItemsCount} صنف)',
                      style: TextStyle(
                        color: accent,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                    const Divider(height: 16),
                    ...appState.cartItems.map(
                      (item) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Expanded(
                              child: Text(
                                '${item.name} (x${item.quantity})',
                                style:
                                    TextStyle(color: textColor, fontSize: 13),
                              ),
                            ),
                            Text(
                              item.price <= 0
                                  ? 'يحدد لاحقاً'
                                  : '${_formatPrice(item.price * item.quantity)} ر.ي',
                              style: TextStyle(
                                color: item.price <= 0 ? accent : textColor,
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Divider(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('مجموع المنتجات:',
                            style: TextStyle(color: Colors.grey, fontSize: 13)),
                        Text('${_formatPrice(subtotal)} ر.ي',
                            style: TextStyle(
                                color: textColor,
                                fontWeight: FontWeight.bold,
                                fontSize: 13)),
                      ],
                    ),
                    if (discount > 0) ...[
                      const SizedBox(height: 6),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('الخصم:',
                              style:
                                  TextStyle(color: Colors.green, fontSize: 13)),
                          Text('- ${_formatPrice(discount)} ر.ي',
                              style: const TextStyle(
                                  color: Colors.green,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13)),
                        ],
                      ),
                    ],
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('صافي قيمة المنتجات:',
                            style: TextStyle(
                                color: textColor,
                                fontWeight: FontWeight.bold,
                                fontSize: 14)),
                        Text('${_formatPrice(finalTotal)} ر.ي',
                            style: TextStyle(
                                color: accent,
                                fontWeight: FontWeight.bold,
                                fontSize: 16)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '* رسوم التوصيل تُحدد من قِبل الإدارة وتُرسل إليك للموافقة قبل التنفيذ.',
                      style: TextStyle(color: Colors.grey, fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // حساب الكريمي وطريقة الدفع
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: accent.withOpacity(0.4)),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'حساب الكريمي (حاسب):',
                          style: TextStyle(
                            color: accent,
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          _karimiAccountNumber,
                          style: TextStyle(
                            color: textColor,
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    IconButton(
                      icon: Icon(Icons.copy, color: accent),
                      onPressed: () {
                        Clipboard.setData(
                          const ClipboardData(text: _karimiAccountNumber),
                        );
                        _showSnack(
                          'تم نسخ رقم حاسب الكريمي ($_karimiAccountNumber)',
                        );
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              DropdownButtonFormField<String>(
                value: _selectedPaymentMethod,
                dropdownColor: cardBg,
                style: TextStyle(color: textColor),
                decoration: InputDecoration(
                  labelText: 'طريقة الدفع',
                  labelStyle: TextStyle(color: accent),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  filled: true,
                  fillColor: cardBg,
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'cash',
                    child: Text('الدفع نقداً عند الاستلام'),
                  ),
                ],
                onChanged: _isSubmitting
                    ? null
                    : (val) {
                        if (val != null) {
                          setState(() => _selectedPaymentMethod = val);
                        }
                      },
              ),
              const SizedBox(height: 24),

              // زر الإرسال النهائي
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: isDark ? Colors.black : Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: _isSubmitting
                      ? null
                      : () async {
                          final verifiedName =
                              (appState.userProfile?['name'] ?? lockedName)
                                  .toString()
                                  .trim();
                          final rawPhone =
                              (appState.userProfile?['phone'] ?? lockedPhone)
                                  .toString()
                                  .trim();
                          final verifiedPhone = _normalizeYemenDigits(rawPhone);
                          final verifiedAddress =
                              _resolveCustomerAddress(appState);

                          if (verifiedName.length < 2 ||
                              !_isValidYemenMobileDigits(verifiedPhone)) {
                            _showSnack(
                              'تعذر إرسال الطلب: بيانات الحساب (الاسم أو رقم الهاتف) غير صالحة.',
                              isError: true,
                            );
                            return;
                          }
                          if (verifiedAddress.isEmpty ||
                              verifiedAddress.length < 3) {
                            _showSnack(
                              'الرجاء إدخال عنوان توصيل واضح ومفصل.',
                              isError: true,
                            );
                            return;
                          }
                          if (appState.cartItems.isEmpty) {
                            _showSnack(
                              'السلة فارغة، أضف منتجات أولاً.',
                              isError: true,
                            );
                            return;
                          }

                          setState(() => _isSubmitting = true);

                          final itemsDescription = appState.cartItems
                              .map((item) => '${item.name} (x${item.quantity})')
                              .join(', ');

                          try {
                            await appState.createOrder(
                              customerName: verifiedName,
                              phone: verifiedPhone,
                              address: verifiedAddress,
                              itemsDesc: appState.cartItems.isEmpty
                                  ? (itemsDescription.isNotEmpty
                                      ? itemsDescription
                                      : 'طلب عام من السلة')
                                  : null,
                              productsTotal: finalTotal,
                              paymentMethod: _selectedPaymentMethod,
                              paymentAccount: 'نقدي',
                            );

                            if (!mounted) return;
                            if (appState.cartItems.isNotEmpty) {
                              _showSnack(
                                'لم يتم اعتماد الطلب بعد، تأكد من اتصال الإنترنت وحاول مرة أخرى.',
                                isError: true,
                              );
                              return;
                            }

                            _showSnack(
                              'تم إرسال الطلب بنجاح! رمز المتابعة: ${appState.lastOrderTrackingCode ?? '—'}',
                            );

                            Navigator.pushReplacement(
                              context,
                              MaterialPageRoute(
                                builder: (context) =>
                                    const OrderTrackingScreen(),
                              ),
                            );
                          } catch (e) {
                            if (mounted) {
                              _showSnack(
                                'تعذر إرسال الطلب: ${e.toString().replaceAll('Exception: ', '')}',
                                isError: true,
                              );
                            }
                          } finally {
                            if (mounted) {
                              setState(() => _isSubmitting = false);
                            }
                          }
                        },
                  icon: _isSubmitting
                      ? SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: isDark ? Colors.black : Colors.white,
                          ),
                        )
                      : const Icon(Icons.check_circle_outline),
                  label: Text(
                    _isSubmitting
                        ? 'جاري إرسال الطلب...'
                        : 'تأكيد وإرسال الطلب الآن',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }
}
