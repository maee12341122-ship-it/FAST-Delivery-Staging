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

  double get lineTotal =>
      (price < 0 ? 0.0 : price) * (quantity < 1 ? 1 : quantity);

  bool get isPricedLater => price <= 0;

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
    };
  }

  Map<String, dynamic> toJson() => toMap();

  Map<String, dynamic> toOrderItemMap({dynamic orderId}) {
    final safePrice = price < 0 ? 0.0 : price;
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

    final parsedPrice = rawPrice is num
        ? rawPrice.toDouble()
        : (double.tryParse(rawPrice?.toString() ?? '0.0') ?? 0.0);

    final parsedQty = rawQty is int
        ? rawQty
        : (rawQty is num
            ? rawQty.toInt()
            : (int.tryParse(rawQty?.toString() ?? '1') ?? 1));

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
    );
  }

  factory CartItemModel.fromJson(Map<String, dynamic> json) =>
      CartItemModel.fromMap(json);
}
