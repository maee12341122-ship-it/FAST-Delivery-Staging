class CartItemModel {
  final String id;
  final String name;
  final String description;
  final double price;
  int quantity;
  final String restaurantId;
  final String restaurantName;
  final String unit;
  final String imageUrl;

  /// True only when the courier must determine the final price.
  /// Customer-entered prices remain ordinary fixed-price cart items.
  final bool isVariablePrice;

  double get lineTotal => isVariablePrice
      ? 0.0
      : (price < 0 ? 0.0 : price) * (quantity < 1 ? 1 : quantity);

  bool get isPricedLater => isVariablePrice;

  CartItemModel({
    required this.id,
    required this.name,
    this.description = '',
    required this.price,
    this.quantity = 1,
    this.restaurantId = '',
    this.restaurantName = '',
    this.unit = '',
    this.imageUrl = '',
    this.isVariablePrice = false,
  });

  CartItemModel copyWith({
    String? id,
    String? name,
    String? description,
    double? price,
    int? quantity,
    String? restaurantId,
    String? restaurantName,
    String? unit,
    String? imageUrl,
    bool? isVariablePrice,
  }) {
    return CartItemModel(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      price: price ?? this.price,
      quantity: quantity ?? this.quantity,
      restaurantId: restaurantId ?? this.restaurantId,
      restaurantName: restaurantName ?? this.restaurantName,
      unit: unit ?? this.unit,
      imageUrl: imageUrl ?? this.imageUrl,
      isVariablePrice: isVariablePrice ?? this.isVariablePrice,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'description': description,
      'price': price,
      'quantity': quantity,
      'restaurantId': restaurantId,
      'restaurantName': restaurantName,
      'unit': unit,
      'imageUrl': imageUrl,
      'isVariablePrice': isVariablePrice,
      'is_variable_price': isVariablePrice,
    };
  }

  Map<String, dynamic> toJson() => toMap();

  Map<String, dynamic> toOrderItemMap({dynamic orderId}) {
    final safePrice = isVariablePrice ? 0.0 : (price < 0 ? 0.0 : price);
    final safeQty = quantity < 1 ? 1 : quantity;
    final map = <String, dynamic>{
      'product_name': name,
      if (description.trim().isNotEmpty) 'description': description.trim(),
      if (unit.trim().isNotEmpty) 'unit': unit.trim(),
      'price': safePrice,
      'quantity': safeQty,
      'total_price': safePrice * safeQty,
    };
    if (orderId != null) {
      map['order_id'] = orderId;
    }
    if (restaurantId.trim().isNotEmpty) {
      map['restaurant_id'] = restaurantId.trim();
    }
    if (restaurantName.trim().isNotEmpty) {
      map['restaurant_name'] = restaurantName.trim();
    }
    return map;
  }

  factory CartItemModel.fromMap(Map<String, dynamic> map) {
    final rawId = map['id'] ?? map['product_id'];
    final rawName = map['name'] ?? map['product_name'];
    final rawDescription = map['description'] ?? map['notes'] ?? '';
    final rawPrice = map['price'] ?? map['unit_price'];
    final rawQty = map['quantity'];
    final rawRestaurantId = map['restaurantId'] ?? map['restaurant_id'] ?? '';
    final rawRestaurantName =
        map['restaurantName'] ?? map['restaurant_name'] ?? '';
    final rawUnit = map['unit'] ?? '';
    final rawImageUrl = map['imageUrl'] ?? map['image_url'] ?? '';
    final rawVariablePrice =
        map['isVariablePrice'] ?? map['is_variable_price'] ?? false;

    final parsedPrice = rawPrice is num
        ? rawPrice.toDouble()
        : (double.tryParse(rawPrice?.toString() ?? '0.0') ?? 0.0);
    final parsedQty = rawQty is int
        ? rawQty
        : (rawQty is num
            ? rawQty.toInt()
            : (int.tryParse(rawQty?.toString() ?? '1') ?? 1));

    final parsedVariablePrice = rawVariablePrice is bool
        ? rawVariablePrice
        : const {'1', 'true', 'yes', 'on'}
            .contains(rawVariablePrice.toString().trim().toLowerCase());

    return CartItemModel(
      id: rawId?.toString() ?? '',
      name: rawName?.toString() ?? '',
      description: rawDescription?.toString() ?? '',
      price: parsedPrice < 0 ? 0.0 : parsedPrice,
      quantity: parsedQty > 0 ? parsedQty : 1,
      restaurantId: rawRestaurantId?.toString() ?? '',
      restaurantName: rawRestaurantName?.toString() ?? '',
      unit: rawUnit?.toString() ?? '',
      imageUrl: rawImageUrl?.toString() ?? '',
      // Old cart entries without this flag are treated as fixed-price.
      isVariablePrice: parsedVariablePrice,
    );
  }

  factory CartItemModel.fromJson(Map<String, dynamic> json) =>
      CartItemModel.fromMap(json);
}
