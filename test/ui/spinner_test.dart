import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/desktop/desktop_shell.dart';
import 'package:matterleast/ui/spinner.dart';

import '../support/pump_app.dart';

void main() {
  tearDown(() => DesktopShell.windowFocused = true);

  for (final (name, loading) in const [
    ('spinner', Spinner()),
    ('progress bar', ProgressBar()),
  ]) {
    testWidgets('a $name asks for frames only while the window has the '
        'focus', (tester) async {
      await pumpApp(tester, Scaffold(body: loading));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isTrue);

      DesktopShell.windowFocused = false;
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse);

      DesktopShell.windowFocused = true;
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }
}
