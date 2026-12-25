import 'package:flutter/material.dart';

/// One product of the example's catalog, addressed by the deep-link route
/// `products/<id>`: the path of its AdTo link, or `adto_deeplink=products/<id>`
/// on a shared URL.
class Product {
  const Product({
    required this.id,
    required this.name,
    required this.price,
    required this.description,
    required this.icon,
    required this.color,
  });

  final String id;
  final String name;
  final double price;
  final String description;
  final IconData icon;
  final Color color;

  String get route => 'products/$id';

  String get priceLabel => '€${price.toStringAsFixed(2)}';
}

const products = [
  Product(
    id: 'headphones',
    name: 'Studio Headphones',
    price: 149,
    description: 'Closed-back, 40 hours of battery and a case that folds flat.',
    icon: Icons.headphones,
    color: Colors.indigo,
  ),
  Product(
    id: 'watch',
    name: 'Trail Watch',
    price: 229,
    description: 'GPS, heart rate and a week between charges.',
    icon: Icons.watch,
    color: Colors.teal,
  ),
  Product(
    id: 'camera',
    name: 'Pocket Camera',
    price: 389,
    description: 'A 1-inch sensor in something that fits a jacket pocket.',
    icon: Icons.photo_camera,
    color: Colors.deepOrange,
  ),
  Product(
    id: 'speaker',
    name: 'Desk Speaker',
    price: 89,
    description:
        'Small, loud enough for a room, pairs with two phones at once.',
    icon: Icons.speaker,
    color: Colors.purple,
  ),
  Product(
    id: 'backpack',
    name: 'Commuter Backpack',
    price: 119,
    description:
        'Waterproof, a padded laptop sleeve and a hidden passport pocket.',
    icon: Icons.backpack,
    color: Colors.brown,
  ),
  Product(
    id: 'mug',
    name: 'Thermal Mug',
    price: 29,
    description:
        'Keeps coffee hot for six hours and fits every car cup holder.',
    icon: Icons.coffee,
    color: Colors.blueGrey,
  ),
];

/// The product a deep-link route names (`products/camera`,
/// `/products/camera?ref=share`), or null.
Product? productForRoute(String? route) {
  final m = RegExp(r'^/?products/([\w-]+)').firstMatch(route ?? '');
  if (m == null) return null;
  for (final p in products) {
    if (p.id == m.group(1)) return p;
  }
  return null;
}
