import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Stops the animated picture in [child] while it isn't drawn. A list keeps
/// rows a little past its edges, and one with a GIF would otherwise redraw
/// the whole window all the time with nothing on screen moving.
class PlayWhileSeen extends StatefulWidget {
  const PlayWhileSeen({required this.child, super.key});

  final Widget child;

  @override
  State<PlayWhileSeen> createState() => _PlayWhileSeenState();
}

class _PlayWhileSeenState extends State<PlayWhileSeen> {
  var _seen = true;

  void _onSeen(bool seen) {
    if (mounted && seen != _seen) setState(() => _seen = seen);
  }

  @override
  Widget build(BuildContext context) => _PaintProbe(
    onSeen: _onSeen,
    child: TickerMode(enabled: _seen, child: widget.child),
  );
}

class _PaintProbe extends SingleChildRenderObjectWidget {
  const _PaintProbe({required this.onSeen, required super.child});

  final ValueChanged<bool> onSeen;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPaintProbe(onSeen);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPaintProbe renderObject,
  ) => renderObject.onSeen = onSeen;
}

/// Tells after each frame that asked for a repaint whether one came: what is
/// off screen isn't painted, and is once it scrolls into view.
class _RenderPaintProbe extends RenderProxyBox {
  _RenderPaintProbe(this.onSeen);

  ValueChanged<bool> onSeen;
  var _painted = false;
  var _checking = false;

  void _check() {
    if (_checking) return;
    _checking = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _checking = false;
      if (attached) onSeen(_painted);
    });
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _painted = false;
    _check();
  }

  @override
  void markNeedsPaint() {
    super.markNeedsPaint();
    if (!attached) return;
    _painted = false;
    _check();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _painted = true;
    _check();
    super.paint(context, offset);
  }
}
