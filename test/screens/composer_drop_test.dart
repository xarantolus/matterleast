import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:matterleast/screens/channel/composer_desktop.dart';

void main() {
  test('a dropped file that cannot be read is counted, the others are '
      'attached', () async {
    final dir = await Directory.systemTemp.createTemp('drop');
    addTearDown(() => dir.delete(recursive: true));
    final readable = await File('${dir.path}/chart.pdf').writeAsString('tide');
    final attached = <String>[];

    final result = await attachDropped(
      [XFile('/run/nowhere/plan.pdf'), XFile(readable.path)],
      have: 0,
      attach: ({required open, required name, required size, path}) async =>
          attached.add('$name $size'),
    );

    expect(attached, ['chart.pdf 4']);
    expect(result, (skipped: 0, unreadable: 1));
  });
}
