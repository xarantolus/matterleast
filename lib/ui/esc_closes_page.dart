import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Around the body of a page's [Scaffold]: Esc closes the page while a text
/// field in it has the keyboard. The Scaffold answers for its drawer, and a
/// field asks nothing beyond the nearest answer.
class EscClosesPage extends StatelessWidget {
  const EscClosesPage({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Actions(actions: {DismissIntent: _ClosePage(context)}, child: child);
}

class _ClosePage extends DismissAction {
  _ClosePage(this.context);

  final BuildContext context;

  @override
  bool isEnabled(DismissIntent intent) =>
      ModalRoute.of(context)?.barrierDismissible ?? false;

  @override
  void invoke(DismissIntent intent) =>
      unawaited(Navigator.of(context).maybePop());
}
