import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Anchors the combined transient reply and bounded newest history window.
///
/// Measuring both sides of a successful reply projection avoids treating its
/// move into history as content removal. Rows leaving this two-item window keep
/// their measured extent when they move into the lazy history sliver.
class AssistantTailAnchor extends SingleChildRenderObjectWidget {
  AssistantTailAnchor({
    super.key,
    required this.preserveAnchor,
    required Widget tail,
    required List<Widget> recentMessages,
  })  : assert(recentMessages.length <= 2),
        assert(recentMessages.every((message) => message.key != null)),
        _historyKeys = recentMessages.reversed
            .map((message) => message.key!)
            .toList(growable: false),
        super(
          child: SliverMainAxisGroup(slivers: [
            SliverToBoxAdapter(child: tail),
            for (final message in recentMessages.reversed)
              SliverToBoxAdapter(key: message.key, child: message),
          ]),
        );

  final bool Function() preserveAnchor;
  final List<Key> _historyKeys;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAssistantTailAnchor(preserveAnchor, _historyKeys);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderProxySliver renderObject,
  ) {
    (renderObject as _RenderAssistantTailAnchor)
      ..preserveAnchor = preserveAnchor
      ..historyKeys = _historyKeys;
  }
}

class _RenderAssistantTailAnchor extends RenderProxySliver {
  _RenderAssistantTailAnchor(this.preserveAnchor, this.historyKeys);

  bool Function() preserveAnchor;
  List<Key> historyKeys;
  double? _previousExtent;
  Map<Key, double> _previousHistoryExtents = {};

  @override
  void performLayout() {
    super.performLayout();
    final current = geometry!;
    if (current.scrollOffsetCorrection != null) return;
    final previous = _previousExtent;
    final movedToHistory = _previousHistoryExtents.entries
        .where((entry) => !historyKeys.contains(entry.key))
        .fold(0.0, (extent, entry) => extent + entry.value);
    final group = child! as RenderSliverMainAxisGroup;
    var message = group.childAfter(group.firstChild!);
    final measuredHistory = <Key, double>{};
    for (final key in historyKeys) {
      measuredHistory[key] = message!.geometry!.scrollExtent;
      message = group.childAfter(message);
    }
    _previousExtent = current.scrollExtent;
    _previousHistoryExtents = measuredHistory;
    if (previous != null && preserveAnchor()) {
      final change = current.scrollExtent - previous + movedToHistory;
      if (change != 0) {
        geometry = SliverGeometry(scrollOffsetCorrection: change);
      }
    }
  }
}
