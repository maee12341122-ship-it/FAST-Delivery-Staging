import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import '../../providers/app_state.dart';
import '../../models/address_model.dart';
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

  final FocusNode _addressFocus = FocusNode();

  String _selectedPaymentMethod = 'cash';

  LatLng _selectedLocation = const LatLng(13.5779, 44.0219);
  final MapController _mapController = MapController();
  bool _isLoadingLocation = false;
  bool _isSubmittingOrder = false;

  @override
  void initState() {
    super.initState();
    final appState = Provider.of<AppState>(context, listen: false);
    if (appState.userProfile != null) {
      _nameController.text = appState.userProfile!['name']?.toString() ?? '';
      _phoneController.text = appState.userProfile!['phone']?.toString() ?? '';
      _addressDescriptionController.text =
          appState.userProfile!['address']?.toString() ?? '';
    }
    Future<void>.microtask(() async {
      await appState.fetchUserAddressesFromSupabase();
      await _determinePosition();
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _addressDescriptionController.dispose();
    _addressFocus.dispose();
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

  void _showAddressBookBottomSheet(
    BuildContext context,
    AppState appState,
    Color cardBg,
    Color textColor,
  ) {
    showModalBottomSheet(
      context: context,
      backgroundColor: cardBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: Padding(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'عناويني المحفوظة 📍',
                      style: TextStyle(
                        color: Colors.amber,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(foregroundColor: Colors.amber),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('إضافة عنوان جديد'),
                      onPressed: () {
                        Navigator.pop(sheetContext);
                        _showAddNewAddressDialog(context, appState);
                      },
                    ),
                  ],
                ),
                const Divider(color: Colors.white24),
                SizedBox(
                  height: 250,
                  child: Consumer<AppState>(
                    builder: (context, state, _) {
                      final addresses = state.userAddresses;
                      if (addresses.isEmpty) {
                        return const Center(
                          child: Text(
                            'لا توجد عناوين محفوظة. أضف عنوانك الأول!',
                            style: TextStyle(color: Colors.grey),
                          ),
                        );
                      }

                      return ListView.builder(
                        itemCount: addresses.length,
                        itemBuilder: (context, index) {
                          final AddressModel addr = addresses[index];
                          final subtitleText = addr.details.isNotEmpty
                              ? '${addr.area} - ${addr.details}'
                              : addr.area;
                          return Card(
                            color: const Color(0xFF2A2A2A),
                            margin: const EdgeInsets.symmetric(vertical: 6),
                            child: ListTile(
                              leading: const Icon(
                                Icons.location_on,
                                color: Colors.amber,
                              ),
                              title: Text(
                                addr.title,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              subtitle: Text(
                                subtitleText,
                                style: const TextStyle(
                                  color: Colors.grey,
                                  fontSize: 12,
                                ),
                              ),
                              trailing: const Icon(
                                Icons.check_circle_outline,
                                color: Colors.amber,
                              ),
                              onTap: () {
                                setState(() {
                                  _addressDescriptionController.text =
                                      '${addr.title}: $subtitleText';
                                });
                                Navigator.pop(sheetContext);
                              },
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showAddNewAddressDialog(BuildContext context, AppState appState) {
    final titleController = TextEditingController();
    final areaController = TextEditingController();
    final textController = TextEditingController();

    showDialog(
      context: context,
      builder: (dialogContext) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            title: const Text(
              'إضافة عنوان توصيل جديد 🏠',
              style: TextStyle(color: Colors.amber, fontSize: 16),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: titleController,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: 'تسمية العنوان',
                      labelStyle: TextStyle(color: Colors.grey),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: areaController,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: 'المنطقة أو الحي*',
                      labelStyle: TextStyle(color: Colors.grey),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: textController,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: 'تفاصيل العنوان (الشارع، المعلم القريب)*',
                      labelStyle: TextStyle(color: Colors.grey),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('إلغاء', style: TextStyle(color: Colors.grey)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: Colors.amber),
                onPressed: () async {
                  final rawTitle = titleController.text.trim();
                  final area = areaController.text.trim();
                  final details = textController.text.trim();
                  if (area.isNotEmpty || details.isNotEmpty) {
                    final resolvedTitle =
                        rawTitle.isNotEmpty ? rawTitle : 'عنوان التوصيل';
                    final resolvedArea = area.isNotEmpty ? area : details;
                    final resolvedDetails = details.isNotEmpty ? details : area;
                    final newAddress = AddressModel(
                      id: DateTime.now().millisecondsSinceEpoch.toString(),
                      title: resolvedTitle,
                      area: resolvedArea,
                      details: resolvedDetails,
                      instructions: '',
                    );
                    await appState.addUserAddress(newAddress);
                    if (context.mounted) {
                      Navigator.pop(dialogContext);
                      setState(() {
                        _addressDescriptionController.text =
                            '$resolvedTitle: $resolvedArea - $resolvedDetails';
                      });
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('تمت إضافة وحفظ العنوان بنجاح ✅'),
                        ),
                      );
                    }
                  }
                },
                child: const Text(
                  'حفظ واختيار',
                  style: TextStyle(color: Colors.black),
                ),
              ),
            ],
          ),
        );
      },
    ).whenComplete(() {
      titleController.dispose();
      areaController.dispose();
      textController.dispose();
    });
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

    if (verifiedName.isEmpty ||
        verifiedPhone.isEmpty ||
        _addressDescriptionController.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'الرجاء التأكد من توفر بيانات الحساب وتفاصيل العنوان',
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

    final fullAddress =
        '${_addressDescriptionController.text.trim()} (الإحداثيات: $formattedCoords)';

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
              Text(
                'بياناتك المعتمدة للطلب (ثابتة وغير قابلة للتغيير)',
                style: TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.bold,
                  fontSize: 13.5,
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
                : 'يرجى إدخال تفاصيل العنوان أعلاه',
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
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'بيانات المستلم (معتمدة من الحساب)',
                          style: TextStyle(
                            color: Colors.amber,
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                          ),
                        ),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                              foregroundColor: Colors.amber),
                          icon: const Icon(Icons.bookmarks, size: 16),
                          label: const Text(
                            'عناويني المحفوظة',
                            style: TextStyle(fontSize: 12),
                          ),
                          onPressed: () => _showAddressBookBottomSheet(
                            context,
                            appState,
                            cardBg,
                            textColor,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _nameController,
                      readOnly: true,
                      enableInteractiveSelection: false,
                      style: TextStyle(color: textColor),
                      decoration: InputDecoration(
                        labelText:
                            'الاسم الكامل (غير قابل للتعديل أثناء الطلب)',
                        labelStyle: const TextStyle(color: Colors.grey),
                        prefixIcon: const Icon(
                          Icons.lock_outline,
                          color: Colors.amber,
                          size: 18,
                        ),
                        filled: true,
                        fillColor: isDark
                            ? const Color(0xFF161616)
                            : Colors.grey[200],
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _phoneController,
                      readOnly: true,
                      enableInteractiveSelection: false,
                      keyboardType: TextInputType.phone,
                      style: TextStyle(color: textColor),
                      decoration: InputDecoration(
                        labelText:
                            'رقم الهاتف (غير قابل للتعديل أثناء الطلب)',
                        labelStyle: const TextStyle(color: Colors.grey),
                        prefixIcon: const Icon(
                          Icons.lock_outline,
                          color: Colors.amber,
                          size: 18,
                        ),
                        filled: true,
                        fillColor: isDark
                            ? const Color(0xFF161616)
                            : Colors.grey[200],
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _addressDescriptionController,
                      focusNode: _addressFocus,
                      textInputAction: TextInputAction.done,
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) => _submitOrder(appState),
                      style: TextStyle(color: textColor),
                      decoration: InputDecoration(
                        labelText: 'تفاصيل العنوان (شارع، معلم قريب...)',
                        labelStyle: const TextStyle(color: Colors.grey),
                        filled: true,
                        fillColor: isDark
                            ? const Color(0xFF121212)
                            : Colors.grey[100],
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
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
