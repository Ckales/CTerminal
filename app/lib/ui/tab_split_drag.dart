import 'package:flutter/material.dart';

import '../app_state.dart';
import '../pane_tree.dart';
import '../terminal/terminal_session.dart';
import '../theme.dart';

typedef TabSplitTarget = ({
  TerminalTab tab,
  TerminalSession pane,
  SplitSide side,
});

/// Coordinates the tab-bar drag and the visible terminal pane under the pointer.
class TabSplitDrag extends ValueNotifier<TabSplitTarget?> {
  TabSplitDrag() : super(null);

  final _panes = <_TabSplitDropPaneState>{};
  TerminalTab? _source;

  void start(AppTab source) {
    _source = source is TerminalTab ? source : null;
    value = null;
  }

  void update(Offset position) {
    final source = _source;
    if (source == null) return;
    for (final pane in _panes) {
      final view = pane.widget;
      if (!view.visible || identical(view.tab, source)) continue;
      final box = pane.context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final local = box.globalToLocal(position);
      if (!(Offset.zero & box.size).contains(local)) continue;
      final side = _edge(local, box.size);
      value = side == null
          ? null
          : (tab: view.tab, pane: view.pane, side: side);
      return;
    }
    value = null;
  }

  ({TerminalTab source, TabSplitTarget target})? finish() {
    final source = _source;
    final target = value;
    cancel();
    return source == null || target == null
        ? null
        : (source: source, target: target);
  }

  void cancel() {
    _source = null;
    value = null;
  }

  static SplitSide? _edge(Offset point, Size size) {
    final x = point.dx / size.width;
    final y = point.dy / size.height;
    final distances = {
      SplitSide.left: x,
      SplitSide.right: 1 - x,
      SplitSide.top: y,
      SplitSide.bottom: 1 - y,
    };
    const edgeFraction = 0.28;
    var distance = edgeFraction;
    SplitSide? side;
    for (final entry in distances.entries) {
      if (entry.value < distance) {
        distance = entry.value;
        side = entry.key;
      }
    }
    return side;
  }
}

class TabSplitDropPane extends StatefulWidget {
  const TabSplitDropPane({
    super.key,
    required this.drag,
    required this.tab,
    required this.pane,
    required this.visible,
    required this.child,
  });

  final TabSplitDrag drag;
  final TerminalTab tab;
  final TerminalSession pane;
  final bool visible;
  final Widget child;

  @override
  State<TabSplitDropPane> createState() => _TabSplitDropPaneState();
}

class _TabSplitDropPaneState extends State<TabSplitDropPane> {
  @override
  void initState() {
    super.initState();
    widget.drag._panes.add(this);
  }

  @override
  void didUpdateWidget(TabSplitDropPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.drag != widget.drag) {
      oldWidget.drag._panes.remove(this);
      widget.drag._panes.add(this);
    }
  }

  @override
  void dispose() {
    widget.drag._panes.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.of(context);
    return Stack(
      fit: StackFit.passthrough,
      children: [
        // Keep the terminal pane mounted when only the drop preview is hidden.
        widget.child,
        if (widget.visible) Positioned.fill(
          child: IgnorePointer(
            child: ValueListenableBuilder<TabSplitTarget?>(
              valueListenable: widget.drag,
              builder: (context, target, child) {
                if (target?.tab != widget.tab || target?.pane != widget.pane) {
                  return const SizedBox.shrink();
                }
                final side = target!.side;
                final vertical =
                    side == SplitSide.top || side == SplitSide.bottom;
                return FractionallySizedBox(
                  key: ValueKey('tab-split-preview-${side.name}'),
                  alignment: switch (side) {
                    SplitSide.left => Alignment.centerLeft,
                    SplitSide.right => Alignment.centerRight,
                    SplitSide.top => Alignment.topCenter,
                    SplitSide.bottom => Alignment.bottomCenter,
                  },
                  widthFactor: vertical ? 1 : .5,
                  heightFactor: vertical ? .5 : 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.accent.withValues(alpha: .22),
                      border: Border.all(color: colors.accent),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
