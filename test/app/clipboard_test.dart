import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/app/clipboard_providers.dart';

final _gif = base64Decode(
  'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
);

void main() {
  testWidgets('on Linux a copied picture reaches the clipboard as a PNG', (
    tester,
  ) async {
    Uint8List? written;
    const channel = MethodChannel('matterleast/clipboard');
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'writeImage') {
          written = call.arguments as Uint8List;
        }
        return null;
      });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.runAsync(() => copyImage(_gif));

    expect(written!.sublist(1, 4), 'PNG'.codeUnits);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
