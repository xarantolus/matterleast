import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:matterleast/app/platform.dart';

/// Clips a small picture to a circle, or to corners of [radius], with a
/// smooth edge. The desktop renderer smooths the shapes it draws but not the
/// edges it clips, so there the shape is drawn and the picture put into it.
class SmoothClip extends StatelessWidget {
  const SmoothClip({required this.child, this.radius, super.key});

  /// Null for a circle.
  final double? radius;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (isDesktop) return _DrawnClip(radius: radius, child: child);
    final corners = radius;
    return corners == null
        ? ClipOval(child: child)
        : ClipRRect(borderRadius: BorderRadius.circular(corners), child: child);
  }
}

class _DrawnClip extends SingleChildRenderObjectWidget {
  const _DrawnClip({required this.radius, required super.child});

  final double? radius;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDrawnClip(radius);

  @override
  void updateRenderObject(BuildContext context, _RenderDrawnClip render) =>
      render.radius = radius;
}

class _RenderDrawnClip extends RenderProxyBox {
  _RenderDrawnClip(this._radius);

  double? _radius;
  set radius(double? value) {
    if (value == _radius) return;
    _radius = value;
    markNeedsPaint();
  }

  final _clip = LayerHandle<ClipRRectLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    if (size.isEmpty) return;
    final shape = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(_radius ?? size.shortestSide / 2),
    );
    // What has layers of its own can't be drawn into the shape.
    if (needsCompositing) {
      _clip.layer = context.pushClipRRect(
        true,
        offset,
        Offset.zero & size,
        shape,
        super.paint,
        oldLayer: _clip.layer,
      );
      return;
    }
    _clip.layer = null;
    final bounds = offset & size;
    context.canvas
      ..saveLayer(bounds, Paint())
      ..drawRRect(shape.shift(offset), Paint()..color = const Color(0xFFFFFFFF))
      ..saveLayer(bounds, Paint()..blendMode = BlendMode.srcIn);
    super.paint(context, offset);
    context.canvas
      ..restore()
      ..restore();
  }

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}
