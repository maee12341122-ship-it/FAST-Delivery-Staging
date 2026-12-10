import '../models/cart_item_model.dart';

/// أدوات مشتركة لقراءة وكتابة وصف الأصناف في الطلب،
/// حتى تعرض كل الشاشات (العميل/المندوب/المشرف/التتبع) نفس البيانات.
class OrderTextUtils {
  OrderTextUtils._();

  static final RegExp _uuidLike = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// وسم المطعم في بداية الوصف القديم: [المطعم: أ + ب]
  static final RegExp _legacyHeader = RegExp(
    r'(?:^|\s—\s)\[(?:المطعم|المتجر|الطلب من)\s*:[^\]]*\]\s*',
  );

  /// صنف بالصيغة القديمة: اسم — [مطعم] × 1 (1500 ر.ي)
  static final RegExp _legacyLine = RegExp(
    r'^(.*?)\s+—\s+\[([^\]]+)\]\s*(?:×|x|X)\s*(\d+)\s*(\([^)]*\))?\s*$',
  );

  /// اسم المطعم/المتجر للصنف. بعض مسارات الإضافة للسلة تضع الاسم في
  /// restaurantId وتترك restaurantName فارغاً، لذلك نقرأ الحقلين.
  static String cartItemStoreName(CartItemModel item) {
    final name = item.restaurantName.trim();
    if (name.isNotEmpty) return name;
    final id = item.restaurantId.trim();
    if (id.isNotEmpty && !_uuidLike.hasMatch(id)) return id;
    return '';
  }

  /// يحوّل أي وصف قديم (مكرر أو بصيغة مختلفة) إلى الصيغة الموحدة:
  /// [المطعم] اسم الصنف x1 (السعر) / ...
  /// الوصف الجديد يمرّ كما هو.
  static String normalizeItemsDescription(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return text;

    final header = _legacyHeader.firstMatch(text);
    if (header == null) return text;

    final tail = text.substring(header.end).trim();
    if (tail.isEmpty) return text;

    final converted = tail
        .split(RegExp(r'\s*/\s*'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .map((seg) {
      final m = _legacyLine.firstMatch(seg);
      if (m == null) return seg;
      final name = (m.group(1) ?? '').trim();
      final store = (m.group(2) ?? '').trim();
      final qty = (m.group(3) ?? '1').trim();
      final price = (m.group(4) ?? '').trim();
      return '[$store] $name x$qty${price.isNotEmpty ? ' $price' : ''}';
    }).toList();

    return converted.join(' / ');
  }
}
