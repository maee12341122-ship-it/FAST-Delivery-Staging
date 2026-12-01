import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import '../../providers/app_state.dart';
import '../home_screen.dart';

class CheckoutScreen extends StatefulWidget {
  const CheckoutScreen({Key? key}) : super(key: key);

  @override
  State<CheckoutScreen> createState() => _CheckoutScreenState();
}

class _CheckoutScreenState extends State<CheckoutScreen> {
  final _nameController = TextEditingController();
  final _phoneController = TextEditingController();
  final _addressDescriptionController = TextEditingController();

  String _selectedPaymentMethod = 'cash';

  LatLng _selectedLocation = const LatLng(13.5779, 44.0219);
  final MapController _mapController = MapController();
  bool _isLoadingLocation = false;
  bool _isSubmittingOrder = false;

  @override
  void initState() {
    super.initState();
    final appState = Provider.of<AppState>(context, listen: false);
    _syncProfileData(appState);

    Future<void>.microtask(() async {
      await appState.fetchUserAddressesFromSupabase();
      if (mounted) {
        setState(() {
          _syncProfileData(appState);
        });
      }
      await _determinePosition();
    });
  }

  void _syncProfileData(AppState appState) {
    if (appState.userProfile != null) {
      _nameController.text = appState.userProfile!['name']?.toString() ?? '';
      _phoneController.text = appState.userProfile!['phone']?.toString() ?? '';
      _addressDescriptionController.text =
          appState.userProfile!['address']?.toString() ?? '';
    }

    // في حال لم يكن هناك عنوان في الملف الشخصي، يتم جلب العنوان المحفوظ تلقائياً للعرض فقط
    if (_addressDescriptionController.text.trim().isEmpty &&
        appState.userAddresses.isNotEmpty) {
      final firstAddr = appState.userAddresses.first;
      final subtitleText = firstAddr.details.isNotEmpty
          ? '${firstAddr.area} - ${firstAddr.details}'
          : firstAddr.area;
      _addressDescriptionController.text = '${firstAddr.title}: $subtitleText';
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _addressDescriptionController.dispose();
    _mapController.dispose();
    super.dispose();
  }

  Future<void> _determinePosition() async {
    if (!mounted) return;
    setState(() => _isLoadingLocation = true);
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled()
          .timeout(const Duration(seconds: 4));
      if (!serviceEnabled) {
        if (mounted) {
          setState(() => _isLoadingLocation = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'خدمة تحديد الموقع معطلة، يمكنك تحريك الدبوس يدوياً على الخريطة.',
              ),
            ),
          );
        }
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission()
          .timeout(const Duration(seconds: 4));
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission()
            .timeout(const Duration(seconds: 5));
        if (permission == LocationPermission.denied) {
          if (mounted) setState(() => _isLoadingLocation = false);
          return;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        if (mounted) {
          setState(() => _isLoadingLocation = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'صلاحية الموقع مرفوضة نهائياً من الإعدادات، يمكنك اختيار موقعك يدوياً من الخريطة.',
              ),
            ),
          );
        }
        return;
      }

      Position position = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      ).timeout(const Duration(seconds: 6));

      if (mounted) {
        final nextLocation = LatLng(position.latitude, position.longitude);
        setState(() {
          _selectedLocation = nextLocation;
          _isLoadingLocation = false;
        });
        _mapController.move(nextLocation, 16.0);
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingLocation = false);
    }
  }

  bool _isUnpricedCartItem(dynamic item) {
    final price = double.tryParse(item.price?.toString() ?? '0') ?? 0.0;
    final name = item.name?.toString() ?? '';
    return price <= 0 ||
        name.contains('يحدد لاحقاً') ||
        name.contains('سعر متغير');
  }

  Future<void> _submitOrder(AppState appState) async {
    if (_isSubmittingOrder) return;

    final verifiedPhone =
        (appState.userProfile?['phone'] ?? _phoneController.text)
            .toString()
            .trim();
    final verifiedName = (appState.userProfile?['name'] ?? _nameController.text)
        .toString()
        .trim();
    final verifiedAddress =
        (appState.userProfile?['address'] ?? _addressDescriptionController.text)
            .toString()
            .trim();

    if (verifiedName.isEmpty ||
        verifiedPhone.isEmpty ||
        verifiedAddress.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'بيانات الحساب أو العنوان غير مكتملة، يرجى التأكد من بيانات حسابك أولاً.',
          ),
        ),
      );
      return;
    }

    if (appState.cartItems.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('السلة فارغة، أضف منتجات قبل إرسال الطلب.'),
        ),
      );
      return;
    }

    if (mounted) {
      setState(() => _isSubmittingOrder = true);
    }

    final lat = _selectedLocation.latitude;
    final lng = _selectedLocation.longitude;
    final formattedCoords =
        '(${lat.toStringAsFixed(4)}, ${lng.toStringAsFixed(4)})';

    final fullAddress = '$verifiedAddress (الإحداثيات: $formattedCoords)';

    final bool hasUnpricedItems =
        appState.cartItems.any((item) => _isUnpricedCartItem(item));

    final itemsDesc = appState.cartItems.map((item) {
      final isUnpriced = _isUnpricedCartItem(item);
      final priceLabel = isUnpriced
          ? 'السعر يحدد لاحقاً'
          : '${item.price * item.quantity} ر.ي';
      return '${item.name} (x${item.quantity}) - $priceLabel';
    }).join(', ');

    final combinedNotes = hasUnpricedItems
        ? (itemsDesc.isEmpty
            ? 'يتضمن أصنافاً بسعر متغير/يحدد لاحقاً'
            : '$itemsDesc | يتضمن أصنافاً بسعر متغير/يحدد لاحقاً')
        : itemsDesc;

    try {
      appState.addOrUpdateAddress(fullAddress);
      await appState
          .createOrder(
            customerName: verifiedName,
            phone: verifiedPhone,
            address: fullAddress,
            itemsDesc: combinedNotes,
            productsTotal: appState.totalAmount,
            paymentMethod: _selectedPaymentMethod,
            paymentAccount: 'نقدي',
          )
          .timeout(const Duration(seconds: 12));

      if (!mounted) return;
      final trackingCode = appState.lastOrderTrackingCode ?? '—';
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (context) => const HomeScreen()),
        (route) => false,
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تم استلام الطلب. رمز المتابعة: $trackingCode')),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر إرسال الطلب: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSubmittingOrder = false);
      }
    }
  }

  Widget _buildLockedField({
    required TextEditingController controller,
    required String label,
    required Color textColor,
    required bool isDark,
    int maxLines = 1,
  }) {
    return IgnorePointer(
      child: TextField(
        controller: controller,
        readOnly: true,
        enabled: false,
        enableInteractiveSelection: false,
        maxLines: maxLines,
        style: TextStyle(
          color: textColor,
          fontWeight: FontWeight.w500,
        ),
        decoration: InputDecoration(
          labelText: label,
          labelStyle: const TextStyle(color: Colors.grey),
          prefixIcon: const Icon(
            Icons.lock_outline,
            color: Colors.amber,
            size: 18,
          ),
          filled: true,
          fillColor: isDark ? const Color(0xFF161616) : Colors.grey[200],
          disabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(
              color: isDark ? Colors.white24 : Colors.grey.shade400,
            ),
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
          ),
        ),
      ),
    );
  }

  Widget _buildCustomerDataSummaryCard(
    AppState appState,
    Color cardBg,
    Color textColor,
    bool isDark,
  ) {
    final displayName = (appState.userProfile?['name'] ?? _nameController.text)
        .toString()
        .trim();
    final displayPhone =
        (appState.userProfile?['phone'] ?? _phoneController.text)
            .toString()
            .trim();
    final displayAddress = _addressDescriptionController.text.trim();
    final coordsText =
        '${_selectedLocation.latitude.toStringAsFixed(4)}, ${_selectedLocation.longitude.toStringAsFixed(4)}';

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber.withOpacity(0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.verified_user, color: Colors.amber, size: 18),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  'بياناتك المعتمدة للطلب (ثابتة وغير قابلة للتغيير)',
                  style: TextStyle(
                    color: Colors.amber,
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _buildSummaryRow(
            label: 'الاسم:',
            value: displayName.isNotEmpty ? displayName : 'غير محدد',
            textColor: textColor,
            isDark: isDark,
          ),
          const SizedBox(height: 6),
          _buildSummaryRow(
            label: 'رقم الجوال:',
            value: displayPhone.isNotEmpty ? displayPhone : 'غير محدد',
            textColor: textColor,
            isDark: isDark,
          ),
          const SizedBox(height: 6),
          _buildSummaryRow(
            label: 'العنوان:',
            value: displayAddress.isNotEmpty
                ? displayAddress
                : 'غير محدد في الحساب',
            textColor: textColor,
            isDark: isDark,
          ),
          const SizedBox(height: 6),
          _buildSummaryRow(
            label: 'الموقع على الخريطة:',
            value: '($coordsText)',
            textColor: textColor,
            isDark: isDark,
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryRow({
    required String label,
    required String value,
    required Color textColor,
    required bool isDark,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF151515) : Colors.grey[100],
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Colors.amber,
              fontWeight: FontWeight.w600,
              fontSize: 12.5,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                color: textColor,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProcessExplanationCard(
    Color cardBg,
    Color textColor,
    bool isDark,
    bool hasUnpricedItems,
  ) {
    final steps = <String>[
      '١. يُرسل طلبك إلى الإدارة لتحديد رسوم التوصيل وإسناد المندوب.',
      '٢. تصلك رسالة لتأكيد رسوم التوصيل قبل بدء التنفيذ.',
      if (hasUnpricedItems)
        '٣. للأصناف ذات السعر المتغير: يحدد المندوب سعر المنتجات وتصلك موافقة نهائية على الإجمالي قبل الانطلاق.',
      if (!hasUnpricedItems)
        '٣. يبدأ المندوب بتجهيز وتوصيل طلبك إلى موقعك المحدد.',
      '٤. يتم الدفع نقداً عند الاستلام بعد وصول المندوب إليك.',
    ];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber.withOpacity(0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.route, color: Colors.amber, size: 18),
              SizedBox(width: 6),
              Text(
                'ماذا سيحدث بعد تأكيد الطلب؟',
                style: TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...steps.map(
            (step) => Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                step,
                style: TextStyle(
                  color: textColor,
                  fontSize: 12.5,
                  height: 1.4,
                ),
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
    final isDark = appState.isDarkMode;
    final cardBg = isDark ? const Color(0xFF1E1E1E) : Colors.white;
    final textColor = isDark ? Colors.white : Colors.black87;
    final hasUnpricedItems =
        appState.cartItems.any((item) => _isUnpricedCartItem(item));

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: isDark ? const Color(0xFF121212) : Colors.grey[100],
          appBar: AppBar(
            backgroundColor: cardBg,
            title: const Text(
              'تأكيد الطلب وتحديد الموقع 🚀',
              style: TextStyle(color: Colors.amber, fontSize: 16),
            ),
            iconTheme: const IconThemeData(color: Colors.amber),
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.amber.withOpacity(0.3)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.lock, color: Colors.amber, size: 18),
                        SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'بيانات المستلم والعنوان (للعرض فقط)',
                            style: TextStyle(
                              color: Colors.amber,
                              fontWeight: FontWeight.bold,
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'هذه البيانات مقيدة ومعتمدة من حسابك ولا يمكن تعديلها أو إضافة بيانات جديدة.',
                      style: TextStyle(
                        color: Colors.grey,
                        fontSize: 11.5,
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildLockedField(
                      controller: _nameController,
                      label: 'الاسم الكامل (مقيد)',
                      textColor: textColor,
                      isDark: isDark,
                    ),
                    const SizedBox(height: 12),
                    _buildLockedField(
                      controller: _phoneController,
                      label: 'رقم الهاتف (مقيد)',
                      textColor: textColor,
                      isDark: isDark,
                    ),
                    const SizedBox(height: 12),
                    _buildLockedField(
                      controller: _addressDescriptionController,
                      label: 'العنوان المعتمد (مقيد)',
                      textColor: textColor,
                      isDark: isDark,
                      maxLines: 2,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.amber.withOpacity(0.3)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'طريقة الدفع 💳',
                      style: TextStyle(
                        color: Colors.amber,
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 10),
                    DropdownButtonFormField<String>(
                      value: _selectedPaymentMethod,
                      dropdownColor: cardBg,
                      style: TextStyle(color: textColor),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: isDark
                            ? const Color(0xFF121212)
                            : Colors.grey[100],
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: 'cash',
                          child: Text('💵 الدفع نقداً عند الاستلام'),
                        ),
                      ],
                      onChanged: (val) {
                        setState(() {
                          _selectedPaymentMethod = val ?? 'cash';
                        });
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'حدد موقعك بدقة على الخريطة 📍',
                style: TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                height: 250,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.amber, width: 1.5),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Stack(
                    children: [
                      FlutterMap(
                        mapController: _mapController,
                        options: MapOptions(
                          initialCenter: _selectedLocation,
                          initialZoom: 15.0,
                          onTap: (tapPosition, point) {
                            setState(() {
                              _selectedLocation = point;
                            });
                          },
                        ),
                        children: [
                          TileLayer(
                            urlTemplate:
                                'https://{s}.basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png',
                            fallbackUrl:
                                'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                            subdomains: const ['a', 'b', 'c', 'd'],
                            userAgentPackageName: 'com.fast.taiz',
                            tileProvider: NetworkTileProvider(),
                            errorTileCallback: (tile, error, stackTrace) {},
                          ),
                          MarkerLayer(
                            markers: [
                              Marker(
                                point: _selectedLocation,
                                width: 80,
                                height: 80,
                                child: const Icon(
                                  Icons.location_pin,
                                  color: Colors.red,
                                  size: 45,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                      if (_isLoadingLocation)
                        Container(
                          color: Colors.black54,
                          child: const Center(
                            child: CircularProgressIndicator(
                              color: Colors.amber,
                            ),
                          ),
                        ),
                      Positioned(
                        bottom: 10,
                        left: 10,
                        child: FloatingActionButton.small(
                          backgroundColor: Colors.amber,
                          onPressed: _determinePosition,
                          child: const Icon(
                            Icons.my_location,
                            color: Colors.black,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'إجمالي المنتجات الثابتة:',
                          style: TextStyle(color: textColor, fontSize: 15),
                        ),
                        Text(
                          '${appState.totalAmount} ر.ي',
                          style: const TextStyle(
                            color: Colors.amber,
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                    if (hasUnpricedItems) ...[
                      const SizedBox(height: 6),
                      const Text(
                        'يوجد في السلة أصناف بسعر متغير/يحدد لاحقاً وسيتم احتسابها وتسعيرها لاحقاً.',
                        style: TextStyle(
                          color: Colors.amber,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _buildCustomerDataSummaryCard(
                appState,
                cardBg,
                textColor,
                isDark,
              ),
              const SizedBox(height: 14),
              _buildProcessExplanationCard(
                cardBg,
                textColor,
                isDark,
                hasUnpricedItems,
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isDark
                      ? Colors.amber.withOpacity(0.10)
                      : Colors.amber.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.amber.withOpacity(0.6)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.info_outline,
                      color: Colors.amber,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ملاحظة مهمة: الطلب لا يُرتجع بعد تأكيده، كما أنه بسبب الأوضاع الحالية قد تختلف بعض الأسعار بمبلغ بسيط.',
                        style: TextStyle(
                          color: textColor,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.amber,
                  minimumSize: const Size(double.infinity, 50),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onPressed:
                    _isSubmittingOrder ? null : () => _submitOrder(appState),
                child: _isSubmittingOrder
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          color: Colors.black,
                          strokeWidth: 2,
                        ),
                      )
                    : const Text(
                        'تأكيد وإرسال الطلب للمشرف 🚀',
                        style: TextStyle(
                          color: Colors.black,
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
