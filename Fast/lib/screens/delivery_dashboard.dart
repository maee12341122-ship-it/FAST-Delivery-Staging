import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../providers/app_state.dart';
import '../utils/constants.dart';
import 'chat_screen.dart';

class DeliveryDashboard extends StatefulWidget {
  final String courierId;
  final String courierName;

  const DeliveryDashboard({
    super.key,
    required this.courierId,
    required this.courierName,
  });

  @override
  State<DeliveryDashboard> createState() => _DeliveryDashboardState();
}

class _DeliveryDashboardState extends State<DeliveryDashboard> {
  static const LatLng _defaultTaizLocation = LatLng(13.5779, 44.0219);
  static const Set<String> _validStatuses = {'available', 'busy', 'offline'};

  String _status = 'available';
  bool _isUpdatingStatus = false;
  final Set<String> _busyOrderIds = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final currentCourier = context.read<AppState>().currentCourier;
      final initialStatus = currentCourier?['status']?.toString().trim();
      if (initialStatus != null && _validStatuses.contains(initialStatus)) {
        setState(() {
          _status = initialStatus;
        });
      }
      _syncCourierLocationToSupabase(_defaultTaizLocation);
    });
  }

  String get _courierIdentifier {
    final trimmedId = widget.courierId.trim();
    if (trimmedId.isNotEmpty) return trimmedId;
    return widget.courierName.trim();
  }

  Future<void> _syncCourierLocationToSupabase(LatLng position) async {
    try {
      final identifier = _courierIdentifier;
      if (identifier.isEmpty) return;

      await Supabase.instance.client.from('courier_locations').upsert(
        {
          'courier_id': identifier,
          'courier_name': widget.courierName.trim(),
          'latitude': position.latitude,
          'longitude': position.longitude,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        },
        onConflict: 'courier_id',
      );
    } catch (e) {
      debugPrint('⚠️ تعذر مزامنة موقع المندوب: $e');
    }
  }

  Future<void> _updateCourierStatus(
    BuildContext context,
    AppState appState,
    String newStatus,
  ) async {
    if (_isUpdatingStatus || newStatus == _status) return;
    final previousStatus = _status;

    setState(() {
      _status = newStatus;
      _isUpdatingStatus = true;
    });

    try {
      final trimmedId = widget.courierId.trim();
      final intId = int.tryParse(trimmedId);

      if (intId != null) {
        await Supabase.instance.client
            .from('couriers')
            .update({'status': newStatus})
            .eq('id', intId);
      } else if (trimmedId.isNotEmpty) {
        await Supabase.instance.client
            .from('couriers')
            .update({'status': newStatus})
            .eq('id', trimmedId);
      } else if (widget.courierName.trim().isNotEmpty) {
        await Supabase.instance.client
            .from('couriers')
            .update({'status': newStatus})
            .eq('name', widget.courierName.trim());
      }

      if (appState.currentCourier != null) {
        appState.currentCourier = {
          ...appState.currentCourier!,
          'status': newStatus,
        };
      }

      if (!mounted) return;
      final label = switch (newStatus) {
        'available' => 'متاح 🟢',
        'busy' => 'مشغول 🟡',
        _ => 'خارج الخدمة 🔴',
      };
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تم تحديث حالتك إلى: $label')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = previousStatus);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تحديث الحالة: $e')),
      );
    } finally {
      if (mounted) {
        setState(() => _isUpdatingStatus = false);
      }
    }
  }

  LatLng? _extractLatLng(String addressText) {
    final regExp = RegExp(r'(-?[0-9]+(?:\.[0-9]+)?)');
    final matches = regExp.allMatches(addressText).toList();

    if (matches.length >= 2) {
      final num1 = double.tryParse(matches[0].group(0) ?? '');
      final num2 = double.tryParse(matches[1].group(0) ?? '');

      if (num1 != null && num2 != null) {
        if (num1 >= 12.0 && num1 <= 19.0 && num2 >= 41.0 && num2 <= 55.0) {
          return LatLng(num1, num2);
        }
        if (num2 >= 12.0 && num2 <= 19.0 && num1 >= 41.0 && num1 <= 55.0) {
          return LatLng(num2, num1);
        }
        if (num1.abs() <= 90.0 && num2.abs() <= 180.0) {
          return LatLng(num1, num2);
        }
      }
    }
    return null;
  }

  Future<void> _openNavigation(String addressText) async {
    final latLng = _extractLatLng(addressText);
    final Uri url;

    if (latLng != null) {
      url = Uri.parse(
        'https://www.google.com/maps/search/?api=1&query=${latLng.latitude},${latLng.longitude}',
      );
    } else {
      if (addressText.trim().isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا يوجد عنوان أو إحداثيات متاحة للطلب')),
        );
        return;
      }
      url = Uri.parse(
        'https://www.google.com/maps/search/?api=1&query=${Uri.encodeComponent(addressText.trim())}',
      );
    }

    try {
      final launched =
          await launchUrl(url, mode: LaunchMode.externalApplication);
      if (!launched && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر فتح تطبيق خرائط جوجل')),
        );
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر فتح تطبيق خرائط جوجل')),
      );
    }
  }

  Future<void> _runOrderAction(
    String orderId,
    Future<void> Function() action,
  ) async {
    if (_busyOrderIds.contains(orderId)) return;
    setState(() => _busyOrderIds.add(orderId));
    try {
      await action();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.toString().replaceAll('Exception: ', ''))),
      );
    } finally {
      if (mounted) {
        setState(() => _busyOrderIds.remove(orderId));
      }
    }
  }

  bool _isOrderAssignedToCourier(Map<String, dynamic> order) {
    final assigned =
        order['assigned_courier']?.toString().trim().toLowerCase() ?? '';
    final driver = order['driver_name']?.toString().trim().toLowerCase() ?? '';
    final courierIdField =
        order['courier_id']?.toString().trim().toLowerCase() ?? '';
    final targetName = widget.courierName.trim().toLowerCase();
    final targetId = widget.courierId.trim().toLowerCase();

    return (targetName.isNotEmpty &&
            (assigned == targetName || driver == targetName)) ||
        (targetId.isNotEmpty &&
            (assigned == targetId || courierIdField == targetId));
  }

  bool _hasVariablePriceItems(AppState appState, Map<String, dynamic> order) {
    return appState.orderHasUnpricedItems(order);
  }

  void _showSubmitVariablePriceDialog(
    BuildContext context,
    AppState appState,
    Map<String, dynamic> order,
  ) {
    final orderId = order['id']?.toString() ?? '';
    final fixedSubtotal = appState.getOrderProductsTotal(order);
    final deliveryFee = appState.getOrderDeliveryFee(order);
    final itemsDesc =
        (order['items_description'] ?? order['items_desc'] ?? '').toString();

    final priceController = TextEditingController();

    showDialog(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final enteredVal =
                double.tryParse(priceController.text.trim()) ?? 0.0;
            final totalProducts = fixedSubtotal + enteredVal;
            final finalTotal = totalProducts + deliveryFee;

            return Directionality(
              textDirection: TextDirection.rtl,
              child: AlertDialog(
                backgroundColor: const Color(0xFF1E1E1E),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: AppConstants.gold.withOpacity(0.4)),
                ),
                title: Text(
                  'تسعير المنتجات للطلب #$orderId 💰',
                  style: const TextStyle(
                    color: AppConstants.gold,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                content: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'تفاصيل الطلب:\n$itemsDesc',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12.5),
                      ),
                      const SizedBox(height: 10),
                      if (fixedSubtotal > 0)
                        Text(
                          'المنتجات الثابتة السابقة: ${fixedSubtotal.toStringAsFixed(0)} ر.ي',
                          style: const TextStyle(
                            color: Colors.greenAccent,
                            fontSize: 12.5,
                          ),
                        ),
                      Text(
                        'رسوم التوصيل المعتمدة: ${deliveryFee.toStringAsFixed(0)} ر.ي',
                        style: const TextStyle(
                          color: AppConstants.gold,
                          fontSize: 12.5,
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: priceController,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        style: const TextStyle(color: Colors.white),
                        onChanged: (_) => setDialogState(() {}),
                        decoration: InputDecoration(
                          labelText: fixedSubtotal > 0
                              ? 'سعر الأصناف غير المسعّرة فقط (ر.ي)*'
                              : 'إجمالي سعر المنتجات (ر.ي)*',
                          labelStyle: const TextStyle(color: Colors.grey),
                          prefixIcon: const Icon(Icons.payments,
                              color: AppConstants.gold),
                          filled: true,
                          fillColor: const Color(0xFF121212),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        'الإجمالي النهائي للعميل: ${finalTotal.toStringAsFixed(0)} ر.ي',
                        style: const TextStyle(
                          color: Colors.greenAccent,
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'سيصل إشعار فوري للعميل بالإجمالي النهائي للموافقة قبل إتمام التوصيل.',
                        style: TextStyle(color: Colors.grey, fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: const Text('إلغاء',
                        style: TextStyle(color: Colors.grey)),
                  ),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppConstants.gold,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: () async {
                      final entered =
                          double.tryParse(priceController.text.trim()) ?? 0.0;
                      if (entered <= 0) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('يرجى إدخال سعر صحيح أكبر من صفر'),
                          ),
                        );
                        return;
                      }
                      Navigator.pop(dialogContext);
                      await _runOrderAction(orderId, () async {
                        await appState.courierSubmitProductsPrice(
                          orderId,
                          entered,
                          fixedProductsPrice: fixedSubtotal,
                        );
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'تم إرسال السعر للعميل وبانتظار موافقته ✅',
                            ),
                          ),
                        );
                      });
                    },
                    child: const Text(
                      'إرسال السعر للعميل',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        priceController.dispose();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    final courierOrders =
        appState.orders.where(_isOrderAssignedToCourier).toList();

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: const Color(0xFF121212),
        appBar: AppBar(
          backgroundColor: const Color(0xFF1E1E1E),
          elevation: 2,
          title: Text(
            'لوحة المندوب: ${widget.courierName}',
            style: const TextStyle(
              color: AppConstants.gold,
              fontWeight: FontWeight.bold,
              fontSize: 16,
            ),
          ),
        ),
        body: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            children: [
              Card(
                color: const Color(0xFF1E1E1E),
                elevation: 4,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: AppConstants.gold.withOpacity(0.2)),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.toggle_on,
                              color: AppConstants.gold, size: 22),
                          SizedBox(width: 8),
                          Text(
                            'تحديث حالة التوفر:',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      SegmentedButton<String>(
                        style: SegmentedButton.styleFrom(
                          backgroundColor: const Color(0xFF121212),
                          foregroundColor: Colors.white70,
                          selectedBackgroundColor: AppConstants.gold,
                          selectedForegroundColor: Colors.black,
                        ),
                        segments: const [
                          ButtonSegment(
                            value: 'available',
                            label: Text('متاح',
                                style: TextStyle(fontWeight: FontWeight.bold)),
                            icon: Icon(Icons.check_circle_outline, size: 16),
                          ),
                          ButtonSegment(
                            value: 'busy',
                            label: Text('مشغول',
                                style: TextStyle(fontWeight: FontWeight.bold)),
                            icon: Icon(Icons.hourglass_empty, size: 16),
                          ),
                          ButtonSegment(
                            value: 'offline',
                            label: Text('خارج الخدمة',
                                style: TextStyle(fontWeight: FontWeight.bold)),
                            icon: Icon(Icons.offline_bolt_outlined, size: 16),
                          ),
                        ],
                        selected: {_status},
                        onSelectionChanged: _isUpdatingStatus
                            ? null
                            : (Set<String> newSelection) {
                                _updateCourierStatus(
                                    context, appState, newSelection.first);
                              },
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              const Align(
                alignment: Alignment.centerRight,
                child: Text(
                  'الطلبات المسندة إليك 📦',
                  style: TextStyle(
                    color: AppConstants.gold,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: courierOrders.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(20),
                              decoration: BoxDecoration(
                                color: AppConstants.gold.withOpacity(0.1),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.local_shipping_outlined,
                                size: 50,
                                color: AppConstants.gold,
                              ),
                            ),
                            const SizedBox(height: 16),
                            const Text(
                              'لا توجد طلبات مسندة لك حالياً\nستظهر الطلبات هنا فور إرسالها من المشرف 🚀',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: Colors.grey,
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      )
                    : ListView.builder(
                        itemCount: courierOrders.length,
                        itemBuilder: (context, index) {
                          final order = courierOrders[index];
                          final orderId = order['id']?.toString() ?? '';
                          final customerName =
                              order['customer_name']?.toString() ?? 'عميل';
                          final phone = order['phone']?.toString() ?? '';
                          final address = order['address']?.toString() ?? '';
                          final itemsDesc = (order['items_description'] ??
                                  order['items_desc'] ??
                                  '')
                              .toString();

                          final deliveryFeeNum =
                              appState.getOrderDeliveryFee(order);
                          final itemsPriceNum =
                              appState.getOrderProductsTotal(order);
                          final grandTotalNum = itemsPriceNum + deliveryFeeNum;

                          final totalPrice =
                              grandTotalNum.toStringAsFixed(0);
                          final itemsPrice = itemsPriceNum.toStringAsFixed(0);
                          final deliveryFee = deliveryFeeNum.toStringAsFixed(0);

                          final status = order['status']?.toString().trim() ?? '';
                          final isOrderBusy = _busyOrderIds.contains(orderId);
                          final hasVariablePrice =
                              _hasVariablePriceItems(appState, order);

                          final bool canAcceptOrReject =
                              status == 'waitingCourierApproval' ||
                                  status == 'waiting_courier_approval' ||
                                  status == 'approvedByCustomer';
                          final bool isAcceptedStage =
                              status == 'acceptedByCourier' ||
                                  status == 'accepted' ||
                                  status == 'assigned';
                          final bool isWaitingFinalCustomerApproval =
                              status == 'finalPricingSentToCustomer' ||
                                  status == 'final_pricing_sent_to_customer';
                          final bool isOnTheWayStage =
                              status == 'onTheWay' || status == 'on_the_way';
                          final bool isArrivedStage = status == 'arrived' ||
                              status == 'arrivedToCustomer';

                          final paymentMethod =
                              order['payment_method']?.toString() ?? 'cash';
                          final paymentAccount =
                              order['payment_account']?.toString() ?? '';
                          final isCash = paymentMethod == 'cash' ||
                              paymentMethod == 'cash_on_delivery';
                          final paymentDisplay = isCash
                              ? '💵 تحصيل نقدي عند الاستلام (الإجمالي: $totalPrice ر.ي)'
                              : '💳 مدفوع مسبقاً عبر ($paymentMethod) - حساب: $paymentAccount (لا تحصل نقداً)';

                          final orderLatLng = _extractLatLng(address);
                          final mapTarget = orderLatLng ?? _defaultTaizLocation;

                          return Card(
                            color: const Color(0xFF1E1E1E),
                            margin: const EdgeInsets.symmetric(vertical: 8),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                              side: BorderSide(
                                  color: AppConstants.gold.withOpacity(0.3)),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(14),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        'طلب #$orderId',
                                        style: const TextStyle(
                                          color: AppConstants.gold,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 15,
                                        ),
                                      ),
                                      Text(
                                        'الإجمالي: $totalPrice ر.ي',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 15,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'الحالة: ${appState.getArabicStatus(status)}',
                                    style: const TextStyle(
                                      color: Colors.amberAccent,
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const Divider(color: Colors.white12),
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        '🛍️ سعر المنتجات: $itemsPrice ر.ي',
                                        style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 13),
                                      ),
                                      Text(
                                        '🏍️ رسوم التوصيل: $deliveryFee ر.ي',
                                        style: const TextStyle(
                                          color: AppConstants.gold,
                                          fontSize: 13,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Text('العميل: $customerName',
                                      style: const TextStyle(
                                          color: Colors.white70)),
                                  Text('الهاتف: $phone',
                                      style: const TextStyle(
                                          color: Colors.white70)),
                                  Text('العنوان: $address',
                                      style: const TextStyle(
                                          color: Colors.white70)),
                                  const SizedBox(height: 6),
                                  Text(
                                    'المنتجات: $itemsDesc',
                                    style: const TextStyle(
                                        color: Colors.white, fontSize: 13),
                                  ),
                                  if (hasVariablePrice &&
                                      (canAcceptOrReject ||
                                          isAcceptedStage ||
                                          isWaitingFinalCustomerApproval)) ...[
                                    const SizedBox(height: 8),
                                    Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.all(8),
                                      decoration: BoxDecoration(
                                        color: Colors.orange.withOpacity(0.15),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                            color: Colors.orangeAccent),
                                      ),
                                      child: Text(
                                        isWaitingFinalCustomerApproval
                                            ? '⏳ تم إرسال سعر المنتجات للعميل، بانتظار موافقته النهائية.'
                                            : '⚠️ هذا الطلب يحتوي على أصناف بسعر متغير؛ يرجى إدخال سعر المنتجات بعد القبول لإرساله للعميل.',
                                        style: const TextStyle(
                                          color: Colors.orangeAccent,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 10),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: SizedBox(
                                      height: 130,
                                      width: double.infinity,
                                      child: GoogleMap(
                                        initialCameraPosition: CameraPosition(
                                          target: mapTarget,
                                          zoom: 15,
                                        ),
                                        markers: {
                                          Marker(
                                            markerId: MarkerId(orderId.isEmpty
                                                ? 'order_$index'
                                                : orderId),
                                            position: mapTarget,
                                            infoWindow: InfoWindow(
                                              title:
                                                  'موقع العميل: $customerName',
                                            ),
                                          ),
                                        },
                                        liteModeEnabled: true,
                                        zoomControlsEnabled: false,
                                        myLocationButtonEnabled: false,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  SizedBox(
                                    width: double.infinity,
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.lightBlueAccent,
                                        side: const BorderSide(
                                            color: Colors.lightBlueAccent),
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(8),
                                        ),
                                      ),
                                      onPressed: () => _openNavigation(address),
                                      icon: const Icon(Icons.navigation,
                                          size: 16),
                                      label: const Text(
                                        'التوجيه الدقيق إلى موقع العميل عبر الخريطة 🧭',
                                        style: TextStyle(
                                            fontWeight: FontWeight.bold),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.all(8),
                                    decoration: BoxDecoration(
                                      color: isCash
                                          ? Colors.green.withOpacity(0.15)
                                          : Colors.blue.withOpacity(0.15),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: isCash
                                            ? Colors.green
                                            : Colors.blueAccent,
                                      ),
                                    ),
                                    child: Text(
                                      paymentDisplay,
                                      style: TextStyle(
                                        color: isCash
                                            ? Colors.greenAccent
                                            : Colors.lightBlueAccent,
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: AppConstants.gold,
                                        side: const BorderSide(
                                            color: AppConstants.gold),
                                      ),
                                      onPressed: () {
                                        Navigator.push(
                                          context,
                                          MaterialPageRoute(
                                            builder: (_) => ChatScreen(
                                              orderId: orderId,
                                              userRole: 'courier',
                                              targetChat: 'admin_courier',
                                            ),
                                          ),
                                        );
                                      },
                                      icon: const Icon(Icons.chat, size: 16),
                                      label: const Text('محادثة المشرف 💬'),
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Wrap(
                                    alignment: WrapAlignment.end,
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      if (canAcceptOrReject) ...[
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.red,
                                            foregroundColor: Colors.white,
                                          ),
                                          onPressed: isOrderBusy
                                              ? null
                                              : () => _runOrderAction(
                                                    orderId,
                                                    () => appState
                                                        .courierRespondToOrder(
                                                            orderId, false),
                                                  ),
                                          icon: const Icon(Icons.close,
                                              size: 16),
                                          label: const Text('رفض الطلب'),
                                        ),
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.green,
                                            foregroundColor: Colors.white,
                                          ),
                                          onPressed: isOrderBusy
                                              ? null
                                              : () => _runOrderAction(
                                                    orderId,
                                                    () async {
                                                      await appState
                                                          .courierRespondToOrder(
                                                              orderId, true);
                                                      if (orderLatLng != null) {
                                                        await _syncCourierLocationToSupabase(
                                                            orderLatLng);
                                                      }
                                                    },
                                                  ),
                                          icon:
                                              const Icon(Icons.check, size: 16),
                                          label: const Text('قبول الطلب'),
                                        ),
                                      ],
                                      if (isAcceptedStage && hasVariablePrice)
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.deepOrange,
                                            foregroundColor: Colors.white,
                                          ),
                                          onPressed: isOrderBusy
                                              ? null
                                              : () =>
                                                  _showSubmitVariablePriceDialog(
                                                    context,
                                                    appState,
                                                    order,
                                                  ),
                                          icon: const Icon(Icons.price_change,
                                              size: 16),
                                          label: const Text(
                                              'إدخال سعر المنتجات للعميل 💰'),
                                        ),
                                      if (isOnTheWayStage ||
                                          (isAcceptedStage &&
                                              !hasVariablePrice))
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.amber,
                                            foregroundColor: Colors.black,
                                          ),
                                          onPressed: isOrderBusy
                                              ? null
                                              : () => _runOrderAction(
                                                    orderId,
                                                    () => appState
                                                        .courierUpdateArrival(
                                                            orderId),
                                                  ),
                                          icon: const Icon(Icons.location_pin,
                                              size: 16),
                                          label: const Text('وصلت لموقع العميل'),
                                        ),
                                      if (isArrivedStage)
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.blueAccent,
                                            foregroundColor: Colors.white,
                                          ),
                                          onPressed: isOrderBusy
                                              ? null
                                              : () => _runOrderAction(
                                                    orderId,
                                                    () => appState
                                                        .markOrderDelivered(
                                                            orderId),
                                                  ),
                                          icon: const Icon(Icons.done_all,
                                              size: 16),
                                          label:
                                              const Text('تم التسليم بنجاح ✅'),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
