// 端到端：真实 Rust 内核 + 真实 /bin/sh，界面用 WidgetTester 驱动（无头，不碰鼠标）。
// 需要先编译 rust/target/release/libcterminal_rust.dylib，并设置 CTERMINAL_CONFIG_DIR，
// 用 tool/test.sh 运行。
@TestOn('mac-os')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cterminal/app_state.dart';
import 'package:cterminal/i18n.dart';
import 'package:cterminal/pane_tree.dart';
import 'package:cterminal/src/rust/api/settings.dart' as rust;
import 'package:cterminal/src/rust/api/terminal.dart';
import 'package:cterminal/src/rust/frb_generated.dart';
import 'package:cterminal/terminal/terminal_session.dart';
import 'package:cterminal/terminal/terminal_painter.dart';
import 'package:cterminal/terminal/terminal_view.dart';
import 'package:cterminal/ui/app_shell.dart';
import 'package:cterminal/ui/settings/profiles_page.dart';
import 'package:cterminal/ui/tab_split_drag.dart';
import 'package:cterminal/window_control.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';

const _dylib = 'rust/target/release/libcterminal_rust.dylib';

final _shProfile = {
  'id': 'test:sh',
  'name': 'sh',
  'type': 'local',
  'behaviorOnSessionEnd': 'keep',
  'options': {
    'command': '/bin/sh',
    'args': <String>[],
    'env': [
      ['PS1', r'$ '],
      ['ENV', ''],
    ],
  },
};

final _zshProfile = {
  ..._shProfile,
  'options': {
    'command': '/bin/zsh',
    'args': ['-f'],
    'env': [['PS1', r'$ '], ['RPROMPT', 'right-prompt']],
  },
};

String screen(TerminalSession session) {
  final frame = session.frame;
  if (frame == null) return '';
  return frame.lines.map((line) => line.runs.map((run) => run.text).join().trimRight()).join('\n');
}

/// 真实的异步 I/O 要在 runAsync 里等，再 pump 让界面拉帧
TerminalSession? _watched;

Future<void> waitFor(WidgetTester tester, bool Function() done, {String what = ''}) async {
  for (var i = 0; i < 200; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    if (done()) return;
  }
  final watched = _watched;
  fail('等待超时：$what\n当前屏幕：\n${watched == null ? '' : screen(watched)}');
}

Future<void> press(WidgetTester tester, LogicalKeyboardKey key, {bool meta = false, bool shift = false}) async {
  if (meta) await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  if (meta) await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await tester.pump();
}

/// 模拟平台发来的输入法增量（与 macOS 组合输入时的消息一致）
Future<void> sendDeltas(WidgetTester tester, List<Map<String, dynamic>> deltas) async {
  final setClient = tester.testTextInput.log.lastWhere((call) => call.method == 'TextInput.setClient');
  final clientId = (setClient.arguments as List)[0] as int;
  final message = SystemChannels.textInput.codec.encodeMethodCall(
    MethodCall('TextInputClient.updateEditingStateWithDeltas', [clientId, {'deltas': deltas}]),
  );
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(SystemChannels.textInput.name, message, (_) {});
  await tester.pump();
}

Map<String, dynamic> delta(String oldText, String text, int start, int end, {int composingBase = -1, int composingExtent = -1}) => {
      'oldText': oldText,
      'deltaText': text,
      'deltaStart': start,
      'deltaEnd': end,
      'selectionBase': start + text.length,
      'selectionExtent': start + text.length,
      'selectionAffinity': 'TextAffinity.downstream',
      'selectionIsDirectional': false,
      'composingBase': composingBase,
      'composingExtent': composingExtent,
    };

void main() {
  final configDir = Platform.environment['CTERMINAL_CONFIG_DIR'];
  final ready = configDir != null && File(_dylib).existsSync();

  setUpAll(() async {
    if (!ready) return;
    await RustLib.init(externalLibrary: ExternalLibrary.open(_dylib));
  });

  Future<AppState> boot(WidgetTester tester, {Map<String, Object>? profile, Key? captureKey}) async {
    final shell = profile ?? _shProfile;
    final config = jsonDecode(rust.configDefaults()) as Map<String, dynamic>;
    config['application']['enableWelcomeTab'] = false;
    config['application']['restoreTabs'] = false;
    config['application']['defaultProfile'] = shell['id'];
    config['profiles'] = [shell];
    final saved = await tester.runAsync(() => rust.configSave(json: jsonEncode(config)));
    final app = AppState(config: jsonDecode(saved!) as Map<String, dynamic>);
    await tester.runAsync(app.reloadProfiles);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(WindowControl.channel, (call) async => null);
    await tester.binding.setSurfaceSize(const Size(1000, 640));
    final window = CTerminalApp(state: app);
    await tester.pumpWidget(captureKey == null ? window : RepaintBoundary(key: captureKey, child: window));
    await waitFor(tester, () => app.activeSession != null, what: '首个标签页');
    _watched = app.activeSession;
    await waitFor(tester, () => app.activeSession?.frame != null && screen(app.activeSession!).contains(r'$'), what: 'shell 提示符');
    return app;
  }

  group('真实内核', () {
    testWidgets('三窗格的非整数分割位置在拖动前后均无透明缝隙', (tester) async {
      const captureKey = ValueKey('split-capture');
      final app = await boot(tester, captureKey: captureKey);
      try {
        await app.split(SplitSide.bottom);
        await app.split(SplitSide.bottom);
        final tab = app.activeTab! as TerminalTab;
        final leaves = [for (final session in tab.sessions) LeafNode(session)];
        tab.tree.root = SplitNode(
          vertical: true,
          ratios: [0.6389352413700141, 0.3610647586299859],
          children: [SplitNode(vertical: true, children: leaves.take(2).toList()), leaves.last],
        );
        await tester.pump();
        final panes = find.byType(TerminalView);
        expect(panes, findsNWidgets(3));

        Future<void> expectOpaqueDividers(double pixelRatio) async {
          final rects = [for (var i = 0; i < 3; i++) tester.getRect(panes.at(i))];
          final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(captureKey));
          final minimumAlphas = await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: pixelRatio);
            try {
              final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
              final alphas = <int>[];
              for (var i = 0; i + 1 < rects.length; i++) {
                final upper = rects[i];
                final lower = rects[i + 1];
                final left = ((upper.left + upper.width / 10) * pixelRatio).floor();
                final right = ((upper.right - upper.width / 10) * pixelRatio).ceil();
                var minimum = 255;
                for (var y = (upper.bottom * pixelRatio).floor(); y < (lower.top * pixelRatio).ceil(); y++) {
                  for (var x = left; x < right; x++) {
                    final alpha = bytes.getUint8((y * image.width + x) * 4 + 3);
                    if (alpha < minimum) minimum = alpha;
                  }
                }
                alphas.add(minimum);
              }
              return alphas;
            } finally {
              image.dispose();
            }
          });
          expect(minimumAlphas, [255, 255], reason: '分割区域在 $pixelRatio 倍像素密度应完全不透明');
        }

        await expectOpaqueDividers(1);
        await expectOpaqueDividers(2);
        final divider = find.byWidgetPredicate((widget) => widget is MouseRegion && widget.cursor == SystemMouseCursors.resizeRow);
        final before = tester.getRect(panes.first).height;
        await tester.drag(divider.first, const Offset(0, 47.37));
        await tester.pump();
        expect(tester.getRect(panes.first).height, greaterThan(before));
        await expectOpaqueDividers(1);
        await expectOpaqueDividers(2);
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.numpadEnter]) {
      testWidgets('多行粘贴弹窗可用 ${key.keyLabel} 确认，确认键不进入终端', (tester) async {
        final app = await boot(tester);
        final session = app.activeSession!;
        app.terminal['warnOnMultilinePaste'] = true;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': "printf 'paste-first\\n'\nprintf 'paste-last\\n'"};
          }
          return null;
        });

        try {
          final paste = app.pasteClipboard();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(screen(session), isNot(contains('paste-first')));

          await press(tester, key);
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AlertDialog), findsNothing);
          await paste;
          await waitFor(tester, () => screen(session).split('\n').contains('paste-first'), what: '确认后粘贴多行内容');
          expect(screen(session).split('\n'), isNot(contains('paste-last')), reason: '确认弹窗的回车不能执行最后一行命令');

          await press(tester, LogicalKeyboardKey.enter);
          await waitFor(tester, () => screen(session).split('\n').contains('paste-last'), what: '用户另按回车后执行最后一行');
        } finally {
          await tester.pumpWidget(const SizedBox());
          app.dispose();
        }
      });
    }

    testWidgets('多行粘贴可用 Escape、取消按钮或 Tab 后回车取消', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      app.terminal['warnOnMultilinePaste'] = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': 'paste-cancel-first\npaste-cancel-last'};
        return null;
      });

      try {
        for (final cancel in ['escape', 'click', 'tab']) {
          final paste = app.pasteClipboard();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AlertDialog), findsOneWidget);
          if (cancel == 'escape') {
            await press(tester, LogicalKeyboardKey.escape);
          } else if (cancel == 'click') {
            await tester.tap(find.widgetWithText(TextButton, tr('取消')));
          } else {
            await press(tester, LogicalKeyboardKey.tab);
            await press(tester, LogicalKeyboardKey.enter);
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AlertDialog), findsNothing);
          await paste;
          expect(screen(session), isNot(contains('paste-cancel')));
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('单击本地 zsh 命令中的字符边界移动编辑光标，拖选保留光标位置', (tester) async {
      final app = await boot(tester, profile: _zshProfile);
      final session = app.activeSession!;
      final paint = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is TerminalPainter);
      final painter = tester.widget<CustomPaint>(paint).painter! as TerminalPainter;
      const command = 'go run main.go http';
      const promptWidth = 2;

      Offset at(double col) => tester.getTopLeft(paint) + Offset(
        painter.padding + col * painter.metrics.cellWidth,
        painter.padding + (session.frame!.cursorRow + 0.5) * painter.metrics.cellHeight,
      );

      try {
        tester.testTextInput.enterText(command);
        await waitFor(tester, () => screen(session).contains(command), what: '待编辑命令');
        final end = promptWidth + command.length;
        final h = promptWidth + command.indexOf('http');
        expect(session.frame!.cursorCol, end);

        final drag = await tester.startGesture(at(h + 0.25), kind: PointerDeviceKind.mouse);
        await drag.moveTo(at(end + 0.25));
        await drag.up();
        await tester.pump();
        expect(termSelectionText(id: session.id), 'http');
        expect(session.frame!.cursorCol, end);

        await tester.tapAt(at(h - 0.15), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorCol == h, what: '单击跳到 h 前');
        await tester.tapAt(at(session.frame!.cols - 3.75), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorCol == end, what: '右提示符外的空白不计入命令');
        await tester.tapAt(at(h + 0.25), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorCol == h, what: '再次跳到 h 前');
        await tester.tapAt(at(end + 0.25), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorCol == end, what: '向右跳回命令末尾');
        await tester.tapAt(at(h + 0.25), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorCol == h, what: '再次跳到 h 前');
        tester.testTextInput.enterText('https://');
        await waitFor(tester, () => screen(session).contains('go run main.go https://http'), what: '新文字插入到 h 前');
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('从右往左拖入终端左边距时选中行首字符', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      final paint = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is TerminalPainter);
      final painter = tester.widget<CustomPaint>(paint).painter! as TerminalPainter;
      const line = 'ubuntu@example.com';

      try {
        tester.testTextInput.enterText('printf \'%s\\n\' $line');
        await press(tester, LogicalKeyboardKey.enter);
        await waitFor(tester, () => screen(session).split('\n').contains(line), what: '行首输出');
        final row = screen(session).split('\n').indexOf(line);
        Offset at(double col) => tester.getTopLeft(paint) + Offset(
          painter.padding + col * painter.metrics.cellWidth,
          painter.padding + (row + 0.5) * painter.metrics.cellHeight,
        );

        final drag = await tester.startGesture(at(line.length + 0.25), kind: PointerDeviceKind.mouse);
        await drag.moveTo(at(0.25));
        expect(termSelectionText(id: session.id), line);
        await drag.moveTo(at(-0.25));
        expect(termSelectionText(id: session.id), line);
        await drag.up();
        await tester.pump();
        expect(termSelectionText(id: session.id), line);
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('单击本地 zsh 折行命令中的宽字符边界', (tester) async {
      final app = await boot(tester, profile: _zshProfile);
      final session = app.activeSession!;
      final paint = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is TerminalPainter);
      final painter = tester.widget<CustomPaint>(paint).painter! as TerminalPainter;
      final startRow = session.frame!.cursorRow;
      final width = session.frame!.cols;

      Offset at(double col, int row) => tester.getTopLeft(paint) + Offset(
        painter.padding + col * painter.metrics.cellWidth,
        painter.padding + (row + 0.5) * painter.metrics.cellHeight,
      );

      try {
        tester.testTextInput.enterText('echo 中${'x' * width}');
        await waitFor(tester, () => session.frame!.cursorRow == startRow + 1, what: '命令折到下一行');
        await tester.tapAt(at(7.25, startRow), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorRow == startRow && session.frame!.cursorCol == 7, what: '跨行跳到宽字符左侧');
        await tester.tapAt(at(8.75, startRow), kind: PointerDeviceKind.mouse);
        await waitFor(tester, () => session.frame!.cursorCol == 9, what: '跨过宽字符只移动一次');
        tester.testTextInput.enterText('-');
        await waitFor(tester, () => screen(session).contains('echo 中-x'), what: '宽字符之后插入');
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('vim 中闪烁熄灭后快速按上下方向键，光标立即恢复且持续可见', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      TerminalPainter painter() => tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((widget) => widget.painter)
          .whereType<TerminalPainter>()
          .single;

      try {
        tester.testTextInput.enterText('vim -Nu NONE -i NONE -n -c \'call setline(1, repeat(["cursor-regression"], 60))\' -c \'normal! 20G\'');
        await press(tester, LogicalKeyboardKey.enter);
        await waitFor(tester, () => session.frame!.altScreen && screen(session).contains('cursor-regression'), what: '本地 vim 启动');
        expect(painter().focused, isTrue);
        expect(session.frame!.cursorVisible, isTrue);
        await tester.pump(const Duration(milliseconds: 530));
        expect(painter().cursorOn, isFalse, reason: '先进入光标闪烁的熄灭阶段');

        for (var i = 0; i < 12; i++) {
          await press(tester, i.isEven ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowUp);
          session.refresh();
          await tester.pump();
          expect(painter().cursorOn, isTrue, reason: '按键后即使只有终端帧刷新，也应立即画出光标');
          await tester.pump(const Duration(milliseconds: 40));
          expect(painter().cursorOn, isTrue);
        }

        await tester.pump(const Duration(milliseconds: 490));
        expect(painter().cursorOn, isFalse, reason: '停止输入后恢复正常闪烁');
        await tester.pump(const Duration(milliseconds: 530));
        expect(painter().cursorOn, isTrue);
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('输入命令、看到输出、Ctrl-C 与退格', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;

      tester.testTextInput.enterText('echo hel');
      await tester.pump();
      await press(tester, LogicalKeyboardKey.backspace);
      tester.testTextInput.enterText('llo 世界');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).split('\n').contains('hello 世界'), what: 'echo 输出');

      // 等 sleep 真正开始运行再发 Ctrl-C：命令还没被 shell 读走时中断会被丢弃，
      // 慢速 CI 上 sleep 会继续占住终端，后续 echo 只能排队。
      tester.testTextInput.enterText('echo sleep-5; sleep 30');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).split('\n').contains('sleep-5'), what: 'sleep 开始运行');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      tester.testTextInput.enterText('echo after-interrupt');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).contains('\nafter-interrupt'), what: 'Ctrl-C 后继续执行');

      await tester.runAsync(app.saveState);
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('AI 草稿和粘贴不进入 shell，切换停靠位置保持终端会话', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      final id = session.id;
      String? clipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String;
        if (call.method == 'Clipboard.getData') return {'text': clipboard};
        return null;
      });
      await tester.tap(find.byTooltip(tr('AI 助手')));
      await tester.pump();
      await tester.pump();
      final input = find.byKey(const ValueKey('ai-input'));
      await tester.enterText(input, 'AI-only-draft');
      await tester.pump();
      await press(tester, LogicalKeyboardKey.enter);
      expect(screen(session), isNot(contains('AI-only-draft')));
      await Clipboard.setData(const ClipboardData(text: 'AI-only-paste'));
      await press(tester, LogicalKeyboardKey.keyA, meta: true);
      await press(tester, LogicalKeyboardKey.keyV, meta: true);
      await tester.pump();
      expect(tester.widget<TextField>(input).controller!.text, 'AI-only-paste');
      expect(screen(session), isNot(contains('AI-only-paste')));
      await tester.runAsync(() => app.updateConfig((config) {
        (config['ai'] as Map<String, dynamic>)['panelPosition'] = 'bottom';
      }));
      await tester.pump();
      await tester.pump();
      expect(session.id, id);
      expect(tester.widget<TextField>(input).controller!.text, 'AI-only-paste');
      tester.testTextInput.enterText('AI-after-layout');
      await tester.pump();
      expect(tester.widget<TextField>(input).controller!.text, 'AI-after-layout');
      expect(screen(session), isNot(contains('AI-after-layout')));
      await press(tester, LogicalKeyboardKey.escape);
      expect(app.aiVisible, isFalse);
      tester.testTextInput.enterText('echo terminal-still-connected');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).split('\n').contains('terminal-still-connected'));
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('输入法组合：组合中不发送，确认后只发送最终文字', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      tester.testTextInput.enterText('echo ');
      await tester.pump();
      await sendDeltas(tester, [delta('', 'n', 0, 0, composingBase: 0, composingExtent: 1)]);
      await sendDeltas(tester, [delta('n', 'ni', 0, 1, composingBase: 0, composingExtent: 2)]);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      expect(screen(session), isNot(contains('echo n')), reason: '组合中的拼音不能发给终端');
      await sendDeltas(tester, [delta('ni', '你好', 0, 2)]);
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).split('\n').contains('你好'), what: '确认后的中文');
      expect(screen(session), isNot(contains('ni')));
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('历史命令建议：回车记下，输入前缀时列出，↑↓ 选择后回车 / → 补全', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      int count(String line) => screen(session).split('\n').where((row) => row == line).length;

      for (final word in ['history-marker', 'history-other']) {
        tester.testTextInput.enterText('echo $word');
        await waitFor(tester, () => screen(session).contains('\$ echo $word'), what: '命令回显');
        await press(tester, LogicalKeyboardKey.enter);
        await waitFor(tester, () => count(word) == 1, what: 'echo 输出');
      }

      tester.testTextInput.enterText('echo hist');
      await waitFor(tester, () => find.text('→').evaluate().isNotEmpty, what: '建议弹框');
      expect(session.frame!.suggestions, ['echo history-other', 'echo history-marker']);
      // ↓↓ 选中第二项，回车只补全不执行，再回车才执行
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => count(r'$ echo history-marker') == 2, what: '回车补全选中项');
      expect(find.text('→'), findsNothing);
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => count('history-marker') == 2, what: '补全后执行');

      // 没选中时 → 补全第一项（最近用过的）
      tester.testTextInput.enterText('echo hist');
      await waitFor(tester, () => find.text('→').evaluate().isNotEmpty, what: '建议弹框');
      await press(tester, LogicalKeyboardKey.arrowRight);
      await waitFor(tester, () => count(r'$ echo history-marker') == 3, what: '→ 补全第一项');

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('点击终端暂时隐藏历史命令建议，继续编辑时恢复', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      final suggestion = find.text('→');

      tester.testTextInput.enterText('echo click-history');
      await waitFor(tester, () => screen(session).contains(r'$ echo click-history'), what: '历史命令回显');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).split('\n').contains('click-history'), what: '历史命令执行');

      tester.testTextInput.enterText('echo click');
      await waitFor(tester, () => suggestion.evaluate().isNotEmpty, what: '建议弹框');
      await press(tester, LogicalKeyboardKey.arrowDown);
      await tester.tapAt(tester.getCenter(find.byType(TerminalView)), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(suggestion, findsNothing);

      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(suggestion, findsNothing);
      expect(session.frame!.suggestions, contains('echo click-history'));

      await sendDeltas(tester, [delta('', '-', 0, 0)]);
      await waitFor(tester, () => screen(session).split('\n').lastWhere((row) => row.isNotEmpty) == r'$ echo click-', what: '继续输入且未误补全');
      expect(suggestion, findsOneWidget);

      await tester.tapAt(tester.getCenter(suggestion), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(suggestion, findsNothing);

      await press(tester, LogicalKeyboardKey.backspace);
      await waitFor(tester, () => screen(session).split('\n').lastWhere((row) => row.isNotEmpty) == r'$ echo click', what: '退格编辑');
      expect(suggestion, findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('分屏关闭按钮只关闭对应的终端窗格', (tester) async {
      final app = await boot(tester);
      try {
        await app.split(SplitSide.bottom);
        await app.split(SplitSide.bottom);
        await tester.pump();

        final tab = app.activeTab as TerminalTab;
        final [first, middle, last] = tab.sessions;
        final close = find.byTooltip(tr('关闭窗格'));
        expect(close, findsNWidgets(3));
        expect(tab.focused, same(last));

        await tester.tap(close.at(1));
        await tester.pump();
        expect(app.activeTab, same(tab));
        expect(tab.sessions, [first, last]);
        expect(tab.focused, same(last));

        app.runAction('pane-maximize');
        await tester.pump();
        expect(tab.maximized, same(last));
        await tester.tap(close);
        await tester.pump();
        expect(tab.sessions, [first]);
        expect(tab.maximized, isNull);
        expect(tab.focused, same(first));
        expect(close, findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('快捷键：新建标签、拆分、切换、关闭、重新打开', (tester) async {
      final app = await boot(tester);
      expect(app.tabs.length, 1);

      await press(tester, LogicalKeyboardKey.keyT, meta: true);
      await waitFor(tester, () => app.tabs.length == 2, what: '⌘T 新建标签页');
      expect(app.activeIndex, 1);

      await press(tester, LogicalKeyboardKey.keyD, meta: true, shift: true);
      final tab = app.activeTab as TerminalTab;
      expect(tab.sessions.length, 2);
      expect(tab.focused, tab.sessions[1]);
      await waitFor(tester, () => tab.sessions.every((session) => session.frame != null), what: '拆分出的窗格启动');

      await press(tester, LogicalKeyboardKey.digit1, meta: true);
      expect(app.activeIndex, 0);

      await press(tester, LogicalKeyboardKey.keyW, meta: true);
      expect(app.tabs.length, 1);
      await press(tester, LogicalKeyboardKey.keyT, meta: true, shift: true);
      expect(app.tabs.length, 2);

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('第2个终端点加号追加第11页并显示新会话', (tester) async {
      final app = await boot(tester);
      try {
        for (var i = 1; i < 10; i++) {
          await app.newTab(profile: _shProfile);
          await tester.pump();
        }
        app.selectTab(1);
        await waitFor(tester, () => app.activeSession?.frame != null && screen(app.activeSession!).contains(r'$'), what: '第2个终端就绪');
        final originalTabs = List<AppTab>.of(app.tabs);
        final originalSessions = app.tabs.whereType<TerminalTab>().map((tab) => tab.focused).toList();

        await tester.tap(find.byTooltip(tr('新建标签页')));
        await waitFor(tester, () => app.tabs.length == 11 && app.activeSession?.frame != null && screen(app.activeSession!).contains(r'$'), what: '加号打开新终端');
        expect(app.activeIndex, 10);
        expect(app.tabs.take(10), orderedEquals(originalTabs));
        expect(app.activeTab, same(app.tabs.last));
        final newSession = app.activeSession!;
        expect(originalSessions, isNot(contains(newSession)));
        expect(originalSessions.map((session) => session.id), isNot(contains(newSession.id)));
        final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint))
            .map((widget) => widget.painter).whereType<TerminalPainter>().single;
        expect(painter.session, same(newSession), reason: '终端区域必须显示新会话，不能复用旧第3页');
        expect(find.text('11'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      }
    });

    testWidgets('鼠标拖动标签页调整顺序', (tester) async {
      final app = await boot(tester);
      await press(tester, LogicalKeyboardKey.keyT, meta: true);
      await waitFor(tester, () => app.tabs.length == 2, what: '⌘T 新建标签页');
      final first = app.tabs[0];
      final second = app.tabs[1];

      final start = tester.getCenter(find.text('1'));
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: start);
      await gesture.down(start);
      await tester.pump(const Duration(milliseconds: 50));
      for (var i = 0; i < 20; i++) {
        await gesture.moveBy(const Offset(15, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(app.tabs, [second, first]);

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    for (final side in SplitSide.values) {
      testWidgets('拖动已打开标签到 ${side.name} 边缘复用会话分屏', (tester) async {
        final app = await boot(tester);
        final targetTab = app.activeTab! as TerminalTab;
        final target = targetTab.focused;
        await press(tester, LogicalKeyboardKey.keyT, meta: true);
        await waitFor(
          tester,
          () => app.tabs.length == 2 && app.activeSession?.started == true,
          what: '第二个终端已启动',
        );
        final sourceTab = app.activeTab! as TerminalTab;
        final source = sourceTab.focused;
        final sourceId = source.id;
        final targetId = target.id;
        app.selectTab(0);
        await tester.pumpAndSettle();

        final rect = tester.getRect(find.byType(TabSplitDropPane));
        final drop = switch (side) {
          SplitSide.left => Offset(rect.left + 8, rect.center.dy),
          SplitSide.right => Offset(rect.right - 8, rect.center.dy),
          SplitSide.top => Offset(rect.center.dx, rect.top + 8),
          SplitSide.bottom => Offset(rect.center.dx, rect.bottom - 8),
        };
        final start = tester.getCenter(find.text('2'));
        final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await gesture.addPointer(location: start);
        await gesture.down(start);
        for (var step = 1; step <= 8; step++) {
          await gesture.moveTo(Offset.lerp(start, drop, step / 8)!);
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(find.byKey(ValueKey('tab-split-preview-${side.name}')), findsOneWidget);
        await gesture.up();
        await tester.pumpAndSettle();

        expect(app.tabs, [targetTab]);
        expect(app.activeSession, same(source));
        expect(source.id, sourceId);
        expect(target.id, targetId);
        final tree = targetTab.tree.root as SplitNode<TerminalSession>;
        final vertical = side == SplitSide.top || side == SplitSide.bottom;
        final before = side == SplitSide.left || side == SplitSide.top;
        expect(tree.vertical, vertical);
        expect(targetTab.sessions, before ? [source, target] : [target, source]);
        expect(find.byType(TabSplitDropPane), findsNWidgets(2));

        await tester.pumpWidget(const SizedBox());
        app.dispose();
      });
    }

    testWidgets('单击标签页立即切换，双击重命名', (tester) async {
      final app = await boot(tester);
      await press(tester, LogicalKeyboardKey.keyT, meta: true);
      await waitFor(tester, () => app.tabs.length == 2, what: '⌘T 新建标签页');
      expect(app.activeIndex, 1);

      // 只推一帧：不能等双击超时才切换
      await tester.tap(find.text('1'));
      await tester.pump();
      expect(app.activeIndex, 0);

      var renamed = 0;
      app.showRenameDialog = (title, value, onDone) async => renamed++;
      await tester.tap(find.text('1'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('1'));
      await tester.pump();
      expect(renamed, 1);

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('拖放文件：路径转义后粘贴到落点窗格', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      app.dropFiles(['/tmp/with space/it\'s.txt'], const Offset(300, 300));
      await waitFor(tester, () => screen(session).contains(r"'/tmp/with space/it'\''s.txt'"), what: '粘贴路径');
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('exit 后标签页保留并可重启', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      tester.testTextInput.enterText('exit 3');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => session.exited, what: '会话结束');
      expect(session.exitReason, contains('3'));
      expect(app.tabs.length, 1, reason: '非正常退出时按 behaviorOnSessionEnd=keep 保留');

      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => !session.exited && screen(session).contains(r'$'), what: '重启');
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('固定标签页、上一次标签页、按序号聚焦窗格、配置快捷键', (tester) async {
      final app = await boot(tester);
      final first = app.tabs.single;
      app.runAction('new-tab');
      await waitFor(tester, () => app.tabs.length == 2, what: '新建标签页');
      final second = app.tabs[1];

      expect(app.runAction('toggle-last-tab'), isTrue);
      expect(app.activeTab, first);
      app.runAction('toggle-last-tab');
      expect(app.activeTab, second);

      // 固定：排到最左，“关闭其他”关不掉它，单独关闭要确认
      app.runAction('pin-tab');
      expect(app.tabs, [second, first]);
      expect(second.pinned, isTrue);
      app.closeOtherTabs(first);
      expect(app.tabs, [second, first]);
      app.confirmClosePinned = (_) async => false;
      app.selectTab(0);
      app.runAction('close-tab');
      await tester.pump();
      expect(app.tabs.length, 2, reason: '取消确认时固定的标签页不关闭');
      // 新标签页不会插进固定区
      app.runAction('new-tab');
      await waitFor(tester, () => app.tabs.length == 3, what: '固定标签页后新建');
      expect(app.tabs.first, second);
      await tester.runAsync(app.saveState);
      final state = jsonDecode((await tester.runAsync(rust.stateLoad))!) as Map<String, dynamic>;
      expect([for (final tab in state['tabs'] as List) (tab as Map)['pinned']], [true, false, false]);

      // 按序号聚焦窗格
      app.selectTab(1);
      final tab = app.activeTab as TerminalTab;
      app.runAction('split-right');
      expect(tab.focused, tab.sessions[1]);
      expect(app.runAction('pane-nav-1'), isTrue);
      expect(tab.focused, tab.sessions[0]);
      expect(app.runAction('pane-nav-5'), isFalse);
      expect(app.runAction('restart-ssh-session'), isFalse, reason: '本地会话不响应重启 SSH');

      // 配置快捷键：profile:<id>
      await tester.runAsync(() => app.updateConfig((config) => config['hotkeys']['profile:test:sh'] = ['⌘-Shift-9']));
      final before = app.tabs.length;
      await press(tester, LogicalKeyboardKey.digit9, meta: true, shift: true);
      await waitFor(tester, () => app.tabs.length == before + 1, what: '配置快捷键打开标签页');
      expect(app.activeSession!.profileId, 'test:sh');

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('智能 Ctrl-C、复制当前路径、同时输入到所有标签页', (tester) async {
      final app = await boot(tester);
      final session = app.activeSession!;
      String? clipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
        return null;
      });

      tester.testTextInput.enterText('echo marker-one');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).split('\n').contains('marker-one'), what: 'echo 输出');
      app.runAction('select-all');
      expect(app.runAction('ctrl-c'), isTrue);
      expect(clipboard, contains('marker-one'), reason: '有选区时复制');
      expect(termSelectionText(id: session.id), isNull, reason: '复制后清除选区');

      tester.testTextInput.enterText('sleep 30');
      await press(tester, LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      app.runAction('ctrl-c');
      tester.testTextInput.enterText('echo after-smart-ctrl-c');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(tester, () => screen(session).contains('\nafter-smart-ctrl-c'), what: '无选区时发送 ^C');

      clipboard = null;
      expect(app.runAction('copy-current-path'), isTrue);
      expect(clipboard, isNotNull);
      expect(Directory(clipboard!).existsSync(), isTrue);

      app.runAction('new-tab');
      await waitFor(tester, () => app.tabs.length == 2 && screen(app.activeSession!).contains(r'$'), what: '第二个标签页');
      final other = app.activeSession!;
      app.runAction('focus-all-tabs');
      tester.testTextInput.enterText('echo both-tabs');
      await press(tester, LogicalKeyboardKey.enter);
      await waitFor(
        tester,
        () => screen(session).split('\n').contains('both-tabs') && screen(other).split('\n').contains('both-tabs'),
        what: '两个标签页都收到输入',
      );
      app.runAction('focus-all-tabs');
      expect(app.inputTargets(), [other]);

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('高亮设置页：确认后恢复默认规则', (tester) async {
      final app = await boot(tester);
      await tester.runAsync(() => app.updateConfig((config) => config['highlightRules'] = [
            {'pattern': 'mine', 'ignoreCase': false, 'foreground': 1, 'background': null, 'bold': false, 'enabled': true},
          ]));
      // 规则行控件多，测试字体比真实字体宽，窗口放宽一些
      await tester.binding.setSurfaceSize(const Size(1400, 640));
      app.openSettings('highlight');
      await tester.pumpAndSettle();

      await tester.tap(find.text(tr('恢复默认规则')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('取消')));
      await tester.pumpAndSettle();
      expect(app.config['highlightRules'], hasLength(1), reason: '取消时不改规则');

      await tester.tap(find.text(tr('恢复默认规则')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('恢复')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      final defaults = jsonDecode(rust.configDefaults()) as Map<String, dynamic>;
      expect(app.config['highlightRules'], defaults['highlightRules']);

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });

    testWidgets('新建配置在弹窗里编辑，保存后关闭', (tester) async {
      final app = await boot(tester);
      await tester.binding.setSurfaceSize(const Size(1400, 800));
      app.openSettings('profiles');
      await tester.pumpAndSettle();
      final before = (app.config['profiles'] as List).length;

      await tester.tap(find.text(tr('新建')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('SSH 连接')));
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(Dialog), matching: find.text(tr('保存'))), findsOneWidget);
      // 列表页留在弹窗背后
      expect(find.text(tr('配置和连接')), findsWidgets);
      // 桌面密度下输入框与下拉框等高
      final field = find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)).first;
      expect(tester.getSize(field).height, ProfileEditor.fieldHeight);
      // 右栏按标签页切换
      expect(find.text(tr('添加转发')), findsNothing);
      await tester.tap(find.text(tr('端口转发')));
      await tester.pumpAndSettle();
      expect(find.text(tr('添加转发')), findsOneWidget);

      await tester.tap(find.text(tr('取消')));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect((app.config['profiles'] as List).length, before);

      await tester.tap(find.text(tr('新建')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('SSH 连接')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('保存')));
      await waitFor(tester, () => (app.config['profiles'] as List).length == before + 1, what: '保存配置');
      // 保存完才关弹窗，这里再多等一轮真实异步，然后让退出动画播完
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);

      await tester.pumpWidget(const SizedBox());
      app.dispose();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('私钥文件：系统面板从 ~/.ssh 打开，追加去重，逐行删除', (tester) async {
      final app = await boot(tester);
      await tester.binding.setSurfaceSize(const Size(1400, 800));
      String? directory;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(WindowControl.channel, (call) async {
        if (call.method != 'pickFiles') return null;
        directory = (call.arguments as Map)['directory'] as String;
        return ['/keys/a', '/keys/b'];
      });
      app.openSettings('profiles');
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('新建')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('SSH 连接')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('认证')));
      await tester.pumpAndSettle();

      for (var round = 0; round < 2; round++) {
        await tester.tap(find.text(tr('添加私钥')));
        await tester.pumpAndSettle();
      }
      expect(directory, endsWith('${Platform.pathSeparator}.ssh'));
      expect(find.text('/keys/a'), findsOneWidget);
      expect(find.text('/keys/b'), findsOneWidget);

      // 每行的删除按钮只删自己那一行
      await tester.tap(find.descendant(of: find.ancestor(of: find.text('/keys/a'), matching: find.byType(Row)).first, matching: find.byIcon(Icons.delete_outline)));
      await tester.pumpAndSettle();
      expect(find.text('/keys/a'), findsNothing);
      expect(find.text('/keys/b'), findsOneWidget);

      await tester.tap(find.text(tr('取消')));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });
  }, skip: ready ? false : '需要编译 Rust 动态库并设置 CTERMINAL_CONFIG_DIR，请用 tool/test.sh 运行');
}
