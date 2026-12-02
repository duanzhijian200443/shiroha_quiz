import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Keeps the same history pixels visible when the reversed timeline tail grows.
///
/// This measures the actual tail extent, not the lazy history's estimated total.
/// The viewport consumes the correction in its current layout pass; no delayed
/// callback can outlive a conversation or a screen.
class AssistantTailAnchor extends SingleChildRenderObjectWidget {
  const AssistantTailAnchor({
    super.key,
    required this.preserveAnchor,
    required super.child,
  });

  final bool Function() preserveAnchor;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAssistantTailAnchor(preserveAnchor);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderProxySliver renderObject,
  ) {
    (renderObject as _RenderAssistantTailAnchor).preserveAnchor =
        preserveAnchor;
  }
}

class _RenderAssistantTailAnchor extends RenderProxySliver {
  _RenderAssistantTailAnchor(this.preserveAnchor);

  bool Function() preserveAnchor;
  double? _previousExtent;

  @override
  void performLayout() {
    super.performLayout();
    final current = geometry!;
    if (current.scrollOffsetCorrection != null) return;
    final previous = _previousExtent;
    _previousExtent = current.scrollExtent;
    if (previous != null && preserveAnchor()) {
      final change = current.scrollExtent - previous;
      if (change != 0) {
        geometry = SliverGeometry(scrollOffsetCorrection: change);
      }
    }
  }
}
