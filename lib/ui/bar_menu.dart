import 'package:material_ui/material_ui.dart';

/// An icon in a bar that opens a menu below it. Android's Back closes the
/// menu, which a [MenuAnchor] alone leaves to the page.
class BarMenu extends StatefulWidget {
  const BarMenu({
    required this.tooltip,
    required this.icon,
    required this.items,
    super.key,
  });

  final String tooltip;
  final IconData icon;
  final List<Widget> items;

  @override
  State<BarMenu> createState() => _BarMenuState();
}

class _BarMenuState extends State<BarMenu> {
  final _menu = MenuController();
  var _open = false;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_open,
    onPopInvokedWithResult: (_, _) => _menu.close(),
    child: MenuAnchor(
      controller: _menu,
      onOpen: () => setState(() => _open = true),
      onClose: () {
        if (mounted) setState(() => _open = false);
      },
      menuChildren: widget.items,
      builder: (context, controller, _) => IconButton(
        tooltip: widget.tooltip,
        icon: Icon(widget.icon),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    ),
  );
}
