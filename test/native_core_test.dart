import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The Kotlin in `android/.../core/` is shared as source, so another module
/// may compile it in Kotlin's explicit API mode, which refuses a declaration
/// that leaves its visibility out.
void main() {
  test('every top-level declaration in the shared Kotlin names its '
      'visibility', () {
    final bare = RegExp(
      r'^((abstract|open|final|sealed|data|enum|value|inline|const|suspend|annotation|fun) )*'
      r'(class|object|interface|typealias|fun|val|var)\b.*',
      multiLine: true,
    );
    final files =
        Directory(
          'android/src/main/kotlin/app/adto/core',
        ).listSync().whereType<File>().toList();
    expect(files, isNotEmpty);
    for (final file in files) {
      expect(
        bare.allMatches(file.readAsStringSync()).map((m) => m[0]),
        isEmpty,
        reason: file.path,
      );
    }
  });
}
