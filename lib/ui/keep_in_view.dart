import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Scrolls the list around [row] only as far as it takes to show the row
/// whole, for a highlight moved with the arrow keys.
void keepInView(BuildContext row) {
  for (final edge in const [
    ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    ScrollPositionAlignmentPolicy.keepVisibleAtStart,
  ]) {
    unawaited(Scrollable.ensureVisible(row, alignmentPolicy: edge));
  }
}
