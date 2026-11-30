import 'address_model.dart';
import 'cart_item_model.dart';

class OrderModel {
  final String id;
  final String customerId;
  final String customerName;
  final String customerPhone;
  final AddressModel address;
  final List<CartItemModel> items;
  final int subtotal;
  final int deliveryFee;
  final int discount;
  final int total;
  final String paymentMethod;
  final String paymentStatus;
  final String paymentAccount;
  final String status;
  final String? deliveryManId;
  final String assignedCourier;
  final String itemsDescription;
  final String notes;
  final bool isFeeSent;
  final DateTime createdAt;
  final DateTime updatedAt;

  const OrderModel({
    required this.id,
    required this.customerId,
    required this.customerName,
    required this.customerPhone,
    required this.address,
    required this.items,
    required this.subtotal,
    required this.deliveryFee,
    required this.discount,
    required this.total,
    required this.paymentMethod,
    required this.paymentStatus,
    this.paymentAccount = '',
    required this.status,
    this.deliveryManId,
    this.assignedCourier = 'لم يتم التعيين',
    this.itemsDescription = '',
    this.notes = '',
    this.isFeeSent = false,
    required this.createdAt,
    required this.updatedAt,
  });

  OrderModel copyWith({
    String? id,
    String? customerId,
    String? customerName,
    String? customerPhone,
    AddressModel? address,
    List<CartItemModel>? items,
    int? subtotal,
    int? deliveryFee,
    int? discount,
    int? total,
    String? paymentMethod,
    String? paymentStatus,
    String? paymentAccount,
    String? status,
    String? deliveryManId,
    String? assignedCourier,
    String? itemsDescription,
    String? notes,
    bool? isFeeSent,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return OrderModel(
      id: id ?? this.id,
      customerId: customerId ?? this.customerId,
      customerName: customerName ?? this.customerName,
      customerPhone: customerPhone ?? this.customerPhone,
      address: address ?? this.address,
      items: items ?? this.items,
      subtotal: subtotal ?? this.subtotal,
      deliveryFee: deliveryFee ?? this.deliveryFee,
      discount: discount ?? this.discount,
      total: total ?? this.total,
      paymentMethod: paymentMethod ?? this.paymentMethod,
      paymentStatus: paymentStatus ?? this.paymentStatus,
      paymentAccount: paymentAccount ?? this.paymentAccount,
      status: status ?? this.status,
      deliveryManId: deliveryManId ?? this.deliveryManId,
      assignedCourier: assignedCourier ?? this.assignedCourier,
      itemsDescription: itemsDescription ?? this.itemsDescription,
      notes: notes ?? this.notes,
      isFeeSent: isFeeSent ?? this.isFeeSent,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'customer_name': customerName,
      'phone': customerPhone,
      'address': '${address.area} - ${address.details} (${address.title})',
      'items_description': itemsDescription,
      'products_total': subtotal,
      'delivery_fee': deliveryFee,
      'total_price': total,
      'payment_method': paymentMethod,
      'payment_account': paymentAccount,
      'assigned_courier': assignedCourier,
      'status': status,
      'notes': notes,
      'is_fee_sent': isFeeSent,
    };

    if (id.trim().isNotEmpty) {
      final parsedId = int.tryParse(id.trim());
      map['id'] = parsedId ?? id.trim();
    }

    if (customerId.trim().isNotEmpty) {
      map['customer_id'] = customerId.trim();
    }

    if (deliveryManId != null && deliveryManId!.trim().isNotEmpty) {
      map['delivery_man_id'] = deliveryManId!.trim();
    }

    return map;
  }

  factory OrderModel.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'] ?? json['order_items'];
    List<CartItemModel> parsedItems = [];
    if (rawItems is List) {
      parsedItems = rawItems
          .where((i) => i != null)
          .map((i) => CartItemModel.fromMap(Map<String, dynamic>.from(i)))
          .toList();
    }

    final parsedSubtotal = (double.tryParse(
              json['products_total']?.toString() ??
                  json['subtotal']?.toString() ??
                  '0',
            ) ??
            0)
        .toInt();

    final parsedDeliveryFee = (double.tryParse(
              json['delivery_fee']?.toString() ??
                  json['deliveryFee']?.toString() ??
                  '0',
            ) ??
            0)
        .toInt();

    final parsedDiscount =
        (double.tryParse(json['discount']?.toString() ?? '0') ?? 0).toInt();

    final parsedTotalRaw = (double.tryParse(
              json['total_price']?.toString() ??
                  json['total']?.toString() ??
                  json['total_amount']?.toString() ??
                  '0',
            ) ??
            0)
        .toInt();

    final computedTotal = parsedTotalRaw > 0
        ? parsedTotalRaw
        : (parsedSubtotal + parsedDeliveryFee - parsedDiscount);

    final rawId = json['id']?.toString() ?? '';
    final addressValue = json['address'];

    return OrderModel(
      id: rawId,
      customerId: json['customer_id']?.toString() ??
          json['customerId']?.toString() ??
          '',
      customerName: json['customer_name']?.toString() ??
          json['customerName']?.toString() ??
          'بدون اسم',
      customerPhone: json['phone']?.toString() ??
          json['customerPhone']?.toString() ??
          '',
      address: addressValue is Map
          ? AddressModel.fromJson(Map<String, dynamic>.from(addressValue))
          : AddressModel(
              id: 'legacy-$rawId',
              title: 'العنوان',
              area: addressValue?.toString() ?? 'تعز',
              details: '',
            ),
      items: parsedItems,
      subtotal: parsedSubtotal,
      deliveryFee: parsedDeliveryFee,
      discount: parsedDiscount,
      total: computedTotal,
      paymentMethod: json['payment_method']?.toString() ??
          json['paymentMethod']?.toString() ??
          'cash',
      paymentStatus: json['payment_status']?.toString() ??
          json['paymentStatus']?.toString() ??
          'unpaid',
      paymentAccount: json['payment_account']?.toString() ?? '',
      status: json['status']?.toString() ?? OrderStatuses.waitingForPricing,
      deliveryManId: json['delivery_man_id']?.toString() ??
          json['deliveryManId']?.toString(),
      assignedCourier:
          json['assigned_courier']?.toString() ?? 'لم يتم التعيين',
      itemsDescription: json['items_description']?.toString() ??
          json['items_desc']?.toString() ??
          json['itemsDesc']?.toString() ??
          '',
      notes: json['notes']?.toString() ?? '',
      isFeeSent: json['is_fee_sent'] == true || json['isFeeSent'] == true,
      createdAt: DateTime.tryParse(
            json['created_at']?.toString() ??
                json['createdAt']?.toString() ??
                '',
          ) ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(
            json['updated_at']?.toString() ??
                json['updatedAt']?.toString() ??
                '',
          ) ??
          DateTime.now(),
    );
  }
}

class OrderStatuses {
  static const pending = 'pending';
  static const accepted = 'accepted';
  static const preparing = 'preparing';
  static const ready = 'ready';
  static const assigned = 'assigned';
  static const waitingForPricing = 'waitingForPricing';
  static const pricingSentToCustomer = 'pricingSentToCustomer';
  static const approvedByCustomer = 'approvedByCustomer';
  static const waitingCourierApproval = 'waitingCourierApproval';
  static const acceptedByCourier = 'acceptedByCourier';
  static const onTheWay = 'onTheWay';
  static const arrivedToCustomer = 'arrivedToCustomer';
  static const arrived = 'arrived';
  static const delivered = 'delivered';
  static const finalPricingSentToCustomer = 'finalPricingSentToCustomer';
  static const cancelled = 'cancelled';
  static const cancelledByCustomer = 'cancelledByCustomer';

  static String label(String status) {
    const labels = <String, String>{
      pending: 'قيد الانتظار',
      accepted: 'تم القبول',
      preparing: 'قيد التجهيز',
      ready: 'جاهز للاستلام',
      assigned: 'تم الإسناد',
      waitingForPricing: 'بانتظار التسعير',
      'waiting_for_pricing': 'بانتظار التسعير',
      pricingSentToCustomer: 'بانتظار موافقة العميل',
      'pricing_sent_to_customer': 'بانتظار موافقة العميل',
      approvedByCustomer: 'وافق العميل على التسعير',
      'approved_by_customer': 'وافق العميل على التسعير',
      waitingCourierApproval: 'بانتظار موافقة المندوب',
      'waiting_courier_approval': 'بانتظار موافقة المندوب',
      acceptedByCourier: 'قبل المندوب الطلب',
      'accepted_by_courier': 'قبل المندوب الطلب',
      onTheWay: 'في الطريق',
      'on_the_way': 'في الطريق',
      arrivedToCustomer: 'وصل للموقع',
      'arrived_to_customer': 'وصل للموقع',
      arrived: 'وصل للموقع',
      finalPricingSentToCustomer: 'بانتظار موافقة العميل على السعر النهائي',
      'final_pricing_sent_to_customer': 'بانتظار موافقة العميل على السعر النهائي',
      delivered: 'تم التسليم',
      cancelled: 'ملغي',
      cancelledByCustomer: 'ألغى العميل الطلب',
      'cancelled_by_customer': 'ألغى العميل الطلب',
    };
    return labels[status] ?? status;
  }
}
