import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/ui/play_while_seen.dart';

import '../support/animated_gif.dart';

/// The number of the frame the picture shows, once it has loaded.
var _frame = -1;

Future<void> _wait(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    // Decoding the next frame takes real time.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  tearDown(() {
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  });

  // The boundary is where a list row, or an emoji in it, keeps its drawing.
  for (final boundary in [false, true]) {
    testWidgets('a moving picture scrolled just past the edge draws no '
        'frames, and moves again once back (own layer: $boundary)', (
      tester,
    ) async {
      _frame = -1;
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final picture = PlayWhileSeen(
        child: Image.memory(
          animatedGif,
          height: 50,
          frameBuilder: (context, child, frame, synchronous) {
            _frame = frame ?? -1;
            return child;
          },
        ),
      );
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: ListView(
            controller: scroll,
            children: [
              const SizedBox(height: 700),
              if (boundary) RepaintBoundary(child: picture) else picture,
              const SizedBox(height: 2000),
            ],
          ),
        ),
      );
      await _wait(tester);
      expect(_frame, lessThan(2), reason: 'built below the edge');
      expect(tester.binding.hasScheduledFrame, isFalse);

      scroll.jumpTo(200);
      await _wait(tester);
      final seen = _frame;
      expect(seen, greaterThan(1));

      scroll.jumpTo(0);
      await _wait(tester);
      final left = _frame;
      await _wait(tester);
      expect(_frame, left);
      expect(tester.binding.hasScheduledFrame, isFalse);

      scroll.jumpTo(200);
      await _wait(tester);
      expect(_frame, greaterThan(left + 1));
    });
  }
}
