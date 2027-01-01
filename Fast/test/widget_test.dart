import 'package:flutter_test/flutter_test.dart';
import 'package:fast/models/cart_item_model.dart';
import 'package:fast/models/product_model.dart';

void main() {
  group('CartItemModel', () {
    test('calculates a fixed-price line total', () {
      final item = CartItemModel(
        id: 'product-1',
        name: 'Test product',
        price: 125.0,
        quantity: 3,
      );

      expect(item.lineTotal, 375.0);
    });

    test('does not calculate a customer price for variable-price items', () {
      final item = CartItemModel(
        id: 'product-2',
        name: 'Variable item',
        price: 500.0,
        quantity: 2,
        isVariablePrice: true,
      );

      expect(item.lineTotal, 0.0);
      expect(item.isPricedLater, isTrue);
      expect(item.toOrderItemMap()['total_price'], 0.0);
    });

    test('normalizes invalid persisted price and quantity values', () {
      final item = CartItemModel.fromMap({
        'id': 'product-3',
        'name': 'Legacy item',
        'price': -25,
        'quantity': 0,
        'is_variable_price': false,
      });

      expect(item.price, 0.0);
      expect(item.quantity, 1);
      expect(item.lineTotal, 0.0);
    });
  });

  group('ProductModel', () {
    test('parses numeric and boolean values from Supabase-shaped data', () {
      final product = ProductModel.fromMap({
        'id': 'product-4',
        'name': 'Fresh item',
        'description': 'Example',
        'restaurant_name': 'Store',
        'price': '245.5',
        'category': 'groceries',
        'available': 'false',
        'is_variable_price': 1,
        'image_url': '',
      });

      expect(product.price, 245.5);
      expect(product.available, isFalse);
      expect(product.isVariablePrice, isTrue);
    });
  });
}
