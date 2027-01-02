import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/desktop/desktop_shell.dart';
import 'package:matterleast/app/desktop/window_visibility.dart';

/// Something is loading. Stands still while the desktop window is in the
/// background, where turning would redraw the whole window all the time.
class Spinner extends StatelessWidget {
  const Spinner({this.strokeWidth, this.semanticsLabel, super.key});

  final double? strokeWidth;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) => TickersWhile(
    active: DesktopShell.focus,
    child: CircularProgressIndicator.adaptive(
      strokeWidth: strokeWidth,
      semanticsLabel: semanticsLabel,
    ),
  );
}

/// How far something is, or only that it runs while [value] is null; like
/// [Spinner] it stands still in the background.
class ProgressBar extends StatelessWidget {
  const ProgressBar({this.value, this.minHeight, super.key});

  final double? value;
  final double? minHeight;

  @override
  Widget build(BuildContext context) => TickersWhile(
    active: DesktopShell.focus,
    child: LinearProgressIndicator(value: value, minHeight: minHeight),
  );
}
