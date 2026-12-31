import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../pane_tree.dart';
import '../terminal/terminal_session.dart';
import '../terminal/terminal_view.dart';
import '../theme.dart';
import 'sftp_panel.dart';
import 'tab_split_drag.dart';
import '../i18n.dart';

const _paneBorderWidth = 1.0;

/// 渲染一个终端标签页的分屏树
class SplitView extends StatelessWidget {
  const SplitView({super.key, required this.tab, required this.visible, this.splitDrag});

  final TerminalTab tab;
  /// 标签页是否在前台（后台标签页也保持挂载，会话不中断）
  final bool visible;
  final TabSplitDrag? splitDrag;

  @override
  Widget build(BuildContext context) {
    final maximized = tab.maximized;
    if (maximized != null) return _pane(context, maximized);
    return _node(context, tab.tree.root);
  }

  Widget _pane(BuildContext context, TerminalSession session) {
    final colors = AppTheme.of(context);
    final multiple = tab.sessions.length > 1;
    final focused = tab.focused == session;
    final borderColor = focused
        ? Color.alphaBlend(colors.accent.withValues(alpha: 0.6), colors.chrome)
        : colors.chrome;
    final app = AppScope.of(context);
    final closeButton = multiple
        ? IconButton(
            tooltip: tr('关闭窗格'),
            icon: const Icon(Icons.close, size: 14),
            style: IconButton.styleFrom(
              minimumSize: Size.zero,
              fixedSize: const Size.square(24),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              backgroundColor: colors.surfaceRaised.withValues(alpha: 0.8),
              foregroundColor: colors.textDim,
              side: BorderSide(color: colors.border),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
            ),
            onPressed: () => app.closePane(tab, session),
          )
        : null;
    final child = Container(
      key: ObjectKey(session),
      decoration: BoxDecoration(
        border: multiple ? Border.all(color: borderColor, width: _paneBorderWidth) : null,
      ),
      child: ListenableBuilder(listenable: session.meta, builder: (context, _) {
        final ssh = session.profileType == 'ssh' && session.started && !session.exited;
        final showSftpPanel = session.sftpVisible && session.started;
        return LayoutBuilder(builder: (context, constraints) => Stack(children: [
          Positioned.fill(child: TerminalView(session: session, tab: tab, active: visible && focused)),
          if (!showSftpPanel && (ssh || closeButton != null))
            Positioned(
              top: 6,
              right: 14,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (ssh) SftpButton(onTap: () {
                  app.focusPane(tab, session);
                  app.runAction('open-sftp');
                }),
                if (ssh && closeButton != null) const SizedBox(width: 6),
                ?closeButton,
              ]),
            ),
          if (showSftpPanel)
            Positioned(
              top: 0,
              right: 0,
              bottom: 0,
              width: (constraints.maxWidth * 0.6).clamp(280.0, 520.0),
              child: SftpPanel(
                key: ValueKey(session.id),
                session: session,
                visible: visible,
                onClose: () {
                  app.focusPane(tab, session);
                  app.runAction('open-sftp');
                },
              ),
            ),
          if (tab.broadcast || (app.broadcastAllTabs && focused))
            Positioned(
              top: 4,
              left: 4,
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: colors.danger.withValues(alpha: 0.8), borderRadius: BorderRadius.circular(3)),
                  child: Text(tr(app.broadcastAllTabs ? '广播到所有标签页' : '广播输入'), style: TextStyle(fontSize: 11, color: Colors.white)),
                ),
              ),
            ),
        ]));
      }),
    );
    final drag = splitDrag;
    if (drag == null) return child;
    return TabSplitDropPane(
      key: ObjectKey(session),
      drag: drag,
      tab: tab,
      pane: session,
      visible: visible,
      child: child,
    );
  }

  Widget _node(BuildContext context, PaneNode<TerminalSession> node) {
    switch (node) {
      case LeafNode<TerminalSession>():
        return _pane(context, node.pane);
      case SplitNode<TerminalSession>():
        return _SplitBranch(node: node, builder: (child) => _node(context, child));
    }
  }
}

class _SplitBranch extends StatefulWidget {
  const _SplitBranch({required this.node, required this.builder});

  final SplitNode<TerminalSession> node;
  final Widget Function(PaneNode<TerminalSession> child) builder;

  @override
  State<_SplitBranch> createState() => _SplitBranchState();
}

class _SplitBranchState extends State<_SplitBranch> {
  static const _divider = 5.0;

  @override
  Widget build(BuildContext context) {
    final node = widget.node;
    final colors = AppTheme.of(context);
    final reverse = !node.vertical && Directionality.of(context) == TextDirection.rtl;
    final overlap = _paneBorderWidth + 1 / View.of(context).devicePixelRatio;
    return LayoutBuilder(builder: (context, constraints) {
      final total = (node.vertical ? constraints.maxHeight : constraints.maxWidth) - _divider * (node.children.length - 1);
      final children = <Widget>[];
      final strips = <Rect>[];
      var offset = 0.0;
      for (var i = 0; i < node.children.length; i++) {
        final extent = total * node.ratios[i];
        children.add(SizedBox(
          width: node.vertical ? null : extent,
          height: node.vertical ? extent : null,
          child: KeyedSubtree(key: ObjectKey(node.children[i]), child: widget.builder(node.children[i])),
        ));
        offset += extent;
        if (i < node.children.length - 1) {
          final start = (reverse ? constraints.maxWidth - offset - _divider : offset) - overlap;
          final thickness = _divider + 2 * overlap;
          strips.add(node.vertical
              ? Rect.fromLTWH(0, start, constraints.maxWidth, thickness)
              : Rect.fromLTWH(start, 0, thickness, constraints.maxHeight));
          offset += _divider;
          children.add(MouseRegion(
            cursor: node.vertical ? SystemMouseCursors.resizeRow : SystemMouseCursors.resizeColumn,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanUpdate: (details) {
                final delta = (node.vertical ? details.delta.dy : details.delta.dx) / total;
                final a = node.ratios[i] + delta;
                final b = node.ratios[i + 1] - delta;
                if (a < 0.05 || b < 0.05) return;
                setState(() {
                  node.ratios[i] = a;
                  node.ratios[i + 1] = b;
                });
              },
              child: SizedBox(
                width: node.vertical ? null : _divider,
                height: node.vertical ? _divider : null,
              ),
            ),
          ));
        }
      }
      return CustomPaint(
        painter: _DividerBackdrop(colors.chrome, strips),
        child: node.vertical
            ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children)
            : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      );
    });
  }
}

class _DividerBackdrop extends CustomPainter {
  const _DividerBackdrop(this.color, this.strips);

  final Color color;
  final List<Rect> strips;

  @override
  void paint(Canvas canvas, Size size) {
    // 分割条和两侧边框共用底色，覆盖亚像素边缘的透明接缝。
    final paint = Paint()
      ..color = color
      ..isAntiAlias = false;
    final bounds = Offset.zero & size;
    for (final strip in strips) {
      canvas.drawRect(strip.intersect(bounds), paint);
    }
  }

  @override
  bool shouldRepaint(_DividerBackdrop oldDelegate) =>
      color != oldDelegate.color || !listEquals(strips, oldDelegate.strips);
}
