import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_state.dart';
import '../utils/customer_order_code.dart';
import '../utils/constants.dart';
import '../widgets/empty_state.dart';
import 'order_tracking_screen.dart';

class OrdersScreen extends StatefulWidget {
  const OrdersScreen({super.key});

  @override
  State<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends State<OrdersScreen> {
  final Set<String> _notifiedOrders = {};
  final Set<String> _submittingOrderIds = {};

  double _resolveProductsTotal(Map<String, dynamic> order, double deliveryFee) {
    final explicit = double.tryParse(
      (order['products_total'] ??
              order['items_price'] ??
              order['products_price'] ??
              '')
          .toString(),
    );
    if (explicit != null && explicit > 0) return explicit;

    final totalPrice = double.tryParse(
            (order['total_price'] ?? order['total_amount'] ?? '0').toString()) ??
        0.0;
    if (deliveryFee > 0 && totalPrice >= deliveryFee) {
      return totalPrice - deliveryFee;
    }
    return totalPrice;
  }

  String _formatItemsForDisplay(String rawDesc) {
    final clean = rawDesc.trim();
    if (clean.isEmpty || clean == 'لا توجد تفاصيل') {
      return 'لا توجد تفاصيل';
    }
    return clean
        .split(' / ')
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .join('\n• ');
  }

  Future<void> _handleAction(
    BuildContext context,
    AppState appState,
    String orderId, {
    required bool approve,
    bool isFinalVariablePricing = false,
  }) async {
    if (_submittingOrderIds.contains(orderId)) return;
    setState(() => _submittingOrderIds.add(orderId));
    try {
      if (approve) {
        if (isFinalVariablePricing) {
          await appState.customerApprovePricing(orderId);
        } else {
          await appState.customerConfirmOrder(orderId);
        }
      } else {
        await appState.customerCancelOrder(orderId);
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              approve
                  ? (isFinalVariablePricing
                      ? 'تمت الموافقة على السعر النهائي، المندوب في طريقه إليك! ✅'
                      : 'تم تأكيد السعر بنجاح وجاري إرساله للمندوب ✅')
                  : 'تم إلغاء الطلب ❌',
            ),
            backgroundColor: approve ? Colors.green[700] : Colors.red[700],
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString().replaceAll('Exception: ', '')),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _submittingOrderIds.remove(orderId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);
    final orders = List<Map<String, dynamic>>.from(
      appState.customerOrders.isNotEmpty ? appState.customerOrders : appState.orders,
    );

    orders.sort((a, b) {
      final idA = int.tryParse(a['id']?.toString() ?? '0') ?? 0;
      final idB = int.tryParse(b['id']?.toString() ?? '0') ?? 0;
      return idB.compareTo(idA);
    });

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            title: const Text(
              'طلباتي النشطة والمكتملة 📦',
              style: TextStyle(color: AppConstants.gold, fontSize: 16),
            ),
            backgroundColor: const Color(0xFF1E1E1E),
            iconTheme: const IconThemeData(color: AppConstants.gold),
          ),
          body: orders.isEmpty
              ? const EmptyState(
                  message:
                      'لا توجد طلبات سابقة حتى الآن\nطلباتك ستظهر هنا بمجرد إرسالها 🚀',
                  icon: Icons.receipt_long_outlined,
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: orders.length,
                  itemBuilder: (context, index) {
                    final order = orders[index];
                    final orderId = order['id']?.toString() ?? '';
                    final status =
                        order['status']?.toString().trim() ?? 'waitingForPricing';
                    final address = order['address']?.toString() ?? '';
                    final rawItemsDesc = order['items_description']?.toString() ??
                        order['items_desc']?.toString() ??
                        order['itemsDesc']?.toString() ??
                        'لا توجد تفاصيل';
                    final formattedItems = _formatItemsForDisplay(rawItemsDesc);
                    final deliveryFee =
                        double.tryParse(order['delivery_fee']?.toString() ?? '0') ??
                            0.0;
                    final productsTotal =
                        _resolveProductsTotal(order, deliveryFee);
                    final dbTotal = double.tryParse(
                            (order['total_price'] ?? order['total_amount'] ?? '0')
                                .toString()) ??
                        0.0;
                    final sumTotal = productsTotal + deliveryFee;
                    final totalPrice = (sumTotal > 0 && dbTotal < sumTotal)
                        ? sumTotal
                        : (dbTotal > 0 ? dbTotal : sumTotal);
                    final isSubmitting = _submittingOrderIds.contains(orderId);

                    final bool isAdminInitialPricing =
                        status == 'pricingSentToCustomer' ||
                            status == 'pricing_sent_to_customer';
                    final bool isFinalVariablePricing =
                        status == 'finalPricingSentToCustomer' ||
                            status == 'final_pricing_sent_to_customer';

                    final notificationKey = '$orderId-$status';
                    if (!_notifiedOrders.contains(notificationKey) &&
                        (isAdminInitialPricing ||
                            isFinalVariablePricing ||
                            status == 'onTheWay' ||
                            status == 'delivered')) {
                      _notifiedOrders.add(notificationKey);
                    }

                    return Card(
                      color: const Color(0xFF1E1E1E),
                      margin: const EdgeInsets.symmetric(vertical: 8),
                      elevation: 4,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(
                            color: AppConstants.gold.withOpacity(0.3),
                            width: 1.5),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerRight,
                                    child: Text(
                                      'رمز الطلب: ${customerOrderTrackingCode(order)}',
                                      style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: AppConstants.gold,
                                          fontSize: 16),
                                    ),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 5),
                                  decoration: BoxDecoration(
                                    color: AppConstants.gold.withOpacity(0.15),
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                        color:
                                            AppConstants.gold.withOpacity(0.4)),
                                  ),
                                  child: Text(
                                    isFinalVariablePricing
                                        ? 'تم تحديد سعر المنتجات - بانتظار موافقتك النهائية'
                                        : appState.getArabicStatus(status),
                                    style: const TextStyle(
                                        fontSize: 11,
                                        color: AppConstants.gold,
                                        fontWeight: FontWeight.bold),
                                  ),
                                ),
                              ],
                            ),
                            const Divider(height: 20, color: Colors.white12),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppConstants.gold,
                                foregroundColor: Colors.black,
                                minimumSize: const Size(double.infinity, 46),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12)),
                                elevation: 2,
                              ),
                              onPressed: () {
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (context) =>
                                        OrderTrackingScreen(orderIdParam: orderId),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.map_rounded,
                                  color: Colors.black),
                              label: const Text(
                                '🗺️ اضغط هنا لتتبع خط سير الطلب 🚀',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 13),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                const Icon(Icons.location_on,
                                    size: 16, color: Colors.redAccent),
                                const SizedBox(width: 6),
                                Expanded(
                                    child: Text('العنوان: $address',
                                        style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 13))),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: Colors.black26,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '🛒 المنتجات:\n• $formattedItems',
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    height: 1.5),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                    'سعر المنتجات: ${productsTotal.toStringAsFixed(0)} ر.ي',
                                    style: const TextStyle(
                                        color: Colors.white70, fontSize: 12)),
                                Text(
                                    'رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي',
                                    style: const TextStyle(
                                        color: AppConstants.gold,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 12)),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Text('الإجمالي الكلي:',
                                    style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        color: Colors.white,
                                        fontSize: 14)),
                                Text('${totalPrice.toStringAsFixed(0)} ر.ي',
                                    style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        color: AppConstants.gold,
                                        fontSize: 16)),
                              ],
                            ),
                            const SizedBox(height: 14),
                            if (isAdminInitialPricing ||
                                isFinalVariablePricing) ...[
                              Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: AppConstants.gold.withOpacity(0.1),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                      color: AppConstants.gold.withOpacity(0.5)),
                                ),
                                child: Column(
                                  children: [
                                    Text(
                                      isFinalVariablePricing
                                          ? 'قام المندوب بتسعير المنتجات المتغيرة (${productsTotal.toStringAsFixed(0)} ر.ي). هل توافق على الإجمالي الكلي (${totalPrice.toStringAsFixed(0)} ر.ي) لمتابعة التوصيل؟ 🚀'
                                          : 'يرجى مراجعة رسوم التوصيل والموافقة للمتابعة 🚀',
                                      style: const TextStyle(
                                          color: AppConstants.gold,
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold),
                                      textAlign: TextAlign.center,
                                    ),
                                    const SizedBox(height: 10),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: ElevatedButton(
                                            style: ElevatedButton.styleFrom(
                                              backgroundColor: Colors.green,
                                              foregroundColor: Colors.white,
                                              shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(10)),
                                            ),
                                            onPressed: isSubmitting
                                                ? null
                                                : () => _handleAction(
                                                      context,
                                                      appState,
                                                      orderId,
                                                      approve: true,
                                                      isFinalVariablePricing:
                                                          isFinalVariablePricing,
                                                    ),
                                            child: Text(
                                                isFinalVariablePricing
                                                    ? 'موافقة ومتابعة ✅'
                                                    : 'موافقة ✅',
                                                style: const TextStyle(
                                                    fontWeight:
                                                        FontWeight.bold)),
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: ElevatedButton(
                                            style: ElevatedButton.styleFrom(
                                              backgroundColor: Colors.red,
                                              foregroundColor: Colors.white,
                                              shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(10)),
                                            ),
                                            onPressed: isSubmitting
                                                ? null
                                                : () => _handleAction(
                                                      context,
                                                      appState,
                                                      orderId,
                                                      approve: false,
                                                    ),
                                            child: const Text('إلغاء الطلب ❌',
                                                style: TextStyle(
                                                    fontWeight:
                                                        FontWeight.bold)),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),
                            ],
                            SizedBox(
                              width: double.infinity,
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: AppConstants.gold,
                                  side:
                                      const BorderSide(color: AppConstants.gold),
                                  shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12)),
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 12),
                                ),
                                onPressed: () => _showClientOrderDetailsDialog(
                                    context, appState, order),
                                icon: const Icon(Icons.info_outline, size: 18),
                                label: const Text('عرض تفاصيل الفاتورة 📋',
                                    style:
                                        TextStyle(fontWeight: FontWeight.bold)),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ),
    );
  }

  void _showClientOrderDetailsDialog(
    BuildContext context,
    AppState appState,
    Map<String, dynamic> order,
  ) {
    final deliveryFee =
        double.tryParse(order['delivery_fee']?.toString() ?? '0') ?? 0.0;
    final productsTotal = _resolveProductsTotal(order, deliveryFee);
    final dbTotal = double.tryParse(
            (order['total_price'] ?? order['total_amount'] ?? '0').toString()) ??
        0.0;
    final sumTotal = productsTotal + deliveryFee;
    final totalPrice = (sumTotal > 0 && dbTotal < sumTotal)
        ? sumTotal
        : (dbTotal > 0 ? dbTotal : sumTotal);
    final rawItemsDesc = order['items_description']?.toString() ??
        order['items_desc']?.toString() ??
        order['itemsDesc']?.toString() ??
        'لا توجد';
    final formattedItems = _formatItemsForDisplay(rawItemsDesc);

    showDialog(
      context: context,
      builder: (context) => GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Text('تفاصيل طلبك #${order['id']} 📋',
              style: const TextStyle(color: AppConstants.gold)),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('📍 العنوان: ${order['address']}',
                    style: const TextStyle(color: Colors.white70)),
                const SizedBox(height: 10),
                const Divider(color: Colors.white24),
                Text(
                  '🛒 المنتجات:\n• $formattedItems',
                  style: const TextStyle(
                      color: Colors.amberAccent, height: 1.5),
                ),
                const SizedBox(height: 10),
                const Divider(color: Colors.white24),
                Text('💰 سعر المنتجات: ${productsTotal.toStringAsFixed(0)} ر.ي',
                    style: const TextStyle(color: Colors.white70)),
                Text('🛵 رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي',
                    style: const TextStyle(color: Colors.white70)),
                Text('🏷️ الإجمالي الكلي: ${totalPrice.toStringAsFixed(0)} ر.ي',
                    style: const TextStyle(
                        color: AppConstants.gold, fontWeight: FontWeight.bold)),
                const SizedBox(height: 10),
                Text(
                    'حالة الطلب: ${appState.getArabicStatus(order['status']?.toString())}',
                    style: const TextStyle(
                        color: Colors.cyanAccent, fontWeight: FontWeight.bold)),
              ],
            ),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: AppConstants.gold,
                  foregroundColor: Colors.black),
              onPressed: () => Navigator.pop(context),
              child: const Text('إغلاق',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }
}
