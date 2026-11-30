class ProductModel {
  final String id;
  final String name;
  final String description; // وصف المنتج
  final String restaurantName;
  final String? restaurantId;
  final double price;
  final String category; // المطاعم، حلويات ومعجنات، البقالات، الخضار والفواكه، الصيدلية الآمنة، هدايا واكسسوارات
  final String subCategory; // القسم الداخلي الخاص بالمتجر/المطعم
  final bool available;
  final String imageUrl;
  final String unit; // كيلو، حبة، صندوق، جرام (مهم للخضار والفواكه)
  final bool isVariablePrice; // لتحديد ما إذا كان المنتج يتطلب تحديد السعر يدوياً من العميل

  ProductModel({
    required this.id,
    required this.name,
    required this.description,
    required this.restaurantName,
    this.restaurantId,
    required this.price,
    required this.category,
    this.subCategory = '',
    required this.available,
    required this.imageUrl,
    this.unit = 'حبة',
    this.isVariablePrice = false,
  });

  ProductModel copyWith({
    String? id,
    String? name,
    String? description,
    String? restaurantName,
    String? restaurantId,
    double? price,
    String? category,
    String? subCategory,
    bool? available,
    String? imageUrl,
    String? unit,
    bool? isVariablePrice,
  }) {
    return ProductModel(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      restaurantName: restaurantName ?? this.restaurantName,
      restaurantId: restaurantId ?? this.restaurantId,
      price: price ?? this.price,
      category: category ?? this.category,
      subCategory: subCategory ?? this.subCategory,
      available: available ?? this.available,
      imageUrl: imageUrl ?? this.imageUrl,
      unit: unit ?? this.unit,
      isVariablePrice: isVariablePrice ?? this.isVariablePrice,
    );
  }

  Map<String, dynamic> toMap() {
    final map = <String, dynamic>{
      'id': id,
      'name': name,
      'description': description,
      'restaurant_name': restaurantName,
      'price': price,
      'category': category,
      'sub_category': subCategory,
      'available': available,
      'image_url': imageUrl,
      'unit': unit,
      'is_variable_price': isVariablePrice,
    };
    if (restaurantId != null && restaurantId!.trim().isNotEmpty) {
      map['restaurant_id'] = restaurantId!.trim();
    }
    return map;
  }

  Map<String, dynamic> toJson() => toMap();

  static bool _parseBool(dynamic raw, {required bool fallback}) {
    if (raw is bool) return raw;
    if (raw is num) return raw != 0;
    if (raw != null) {
      final s = raw.toString().trim().toLowerCase();
      if (s == 'true' || s == '1') return true;
      if (s == 'false' || s == '0') return false;
    }
    return fallback;
  }

  factory ProductModel.fromMap(Map<String, dynamic> map) {
    final rawAvailable = map['available'];
    final rawVariablePrice =
        map['is_variable_price'] ?? map['isVariablePrice'];

    return ProductModel(
      id: map['id']?.toString() ?? '',
      name: map['name']?.toString() ?? '',
      description: map['description']?.toString() ?? '',
      restaurantName: map['restaurant_name']?.toString() ??
          map['restaurantName']?.toString() ??
          '',
      restaurantId: map['restaurant_id']?.toString() ??
          map['restaurantId']?.toString(),
      price: double.tryParse(map['price']?.toString() ?? '0.0') ?? 0.0,
      category: map['category']?.toString() ?? 'المطاعم',
      subCategory: map['sub_category']?.toString().trim() ??
          map['subCategory']?.toString().trim() ??
          '',
      available: _parseBool(rawAvailable, fallback: true),
      imageUrl:
          map['image_url']?.toString() ?? map['imageUrl']?.toString() ?? '',
      unit: map['unit']?.toString() ?? 'حبة',
      isVariablePrice: _parseBool(rawVariablePrice, fallback: false),
    );
  }

  factory ProductModel.fromJson(Map<String, dynamic> json) =>
      ProductModel.fromMap(json);
}
