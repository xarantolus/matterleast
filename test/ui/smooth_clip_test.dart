import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/ui/smooth_clip.dart';

const _blue = Color(0xFF0000FF);
const _white = Color(0xFFFFFFFF);

/// Reads the colours of a 40 pixel round picture on white with a blue bar
/// next to it.
Future<Color Function(int x, int y)> _paint(
  WidgetTester tester,
  Widget picture,
) async {
  final key = GlobalKey();
  await tester.pumpWidget(
    Center(
      child: RepaintBoundary(
        key: key,
        child: ColoredBox(
          color: _white,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            textDirection: TextDirection.ltr,
            children: [
              SmoothClip(child: SizedBox.square(dimension: 40, child: picture)),
              const SizedBox(
                width: 10,
                height: 40,
                child: ColoredBox(color: _blue),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bytes = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData();
    image.dispose();
    return data!;
  });
  return (int x, int y) {
    final i = (y * 50 + x) * 4;
    return Color.fromARGB(
      bytes!.getUint8(i + 3),
      bytes.getUint8(i),
      bytes.getUint8(i + 1),
      bytes.getUint8(i + 2),
    );
  };
}

void main() {
  for (final (name, picture) in [
    ('a picture', const ColoredBox(color: _blue)),
    (
      'initials that are partly transparent',
      const Opacity(opacity: 0.5, child: ColoredBox(color: _blue)),
    ),
  ]) {
    testWidgets('$name is shown round, and what follows is untouched', (
      tester,
    ) async {
      final at = await _paint(tester, picture);
      expect(at(1, 1), _white);
      expect(at(38, 38), _white);
      expect(at(20, 20), isNot(_white));
      expect(at(45, 1), _blue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }
}
