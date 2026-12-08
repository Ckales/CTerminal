import 'dart:convert';
import 'dart:io';

import 'package:cterminal/app_state.dart';
import 'package:cterminal/src/rust/api/update.dart';
import 'package:cterminal/src/rust/frb_generated.dart';
import 'package:cterminal/theme.dart';
import 'package:cterminal/terminal/terminal_session.dart';
import 'package:cterminal/ui/tab_bar.dart';
import 'package:cterminal/update_check.dart';
import 'package:cterminal/window_control.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _localProfile = {
  'id': 'test:sh',
  'name': 'Test shell',
  'type': 'local',
  'options': {'command': '/bin/sh'},
};

class _FakeApi extends Fake implements RustLibApi {
  @override
  String crateApiSettingsColorSchemes() => '[]';

  @override
  Future<String> crateApiSettingsDefaultProfile() async =>
      jsonEncode(_localProfile);

  @override
  Future<void> crateApiSettingsStateSave({required String json}) async {}
}

void main() {
  setUpAll(() => RustLib.initMock(api: _FakeApi()));

  Future<AppState> mountBar(
    WidgetTester tester, {
    int count = 20,
    int pinned = 0,
    bool flexible = false,
    double width = 480,
  }) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      WindowControl.channel,
      (_) async => null,
    );
    final app = AppState(
      config: {
        'hotkeys': <String, dynamic>{},
        'application': <String, dynamic>{},
        'appearance': <String, dynamic>{'flexibleTabs': flexible},
        'recentProfiles': ['test:sh'],
      },
    );
    for (var i = 0; i < count; i++) {
      app.tabs.add(WelcomeTab()..pinned = i < pinned);
    }
    await tester.binding.setSurfaceSize(Size(width, 200));
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      app.dispose();
      UpdateCheck.available.value = null;
      await tester.binding.setSurfaceSize(null);
    });
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: AppTheme(
          colors: AppColors.dark,
          child: MaterialApp(
            theme: materialTheme(AppColors.dark),
            home: const Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: AppTabBar(vertical: false),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return app;
  }

  testWidgets('标签过多时右侧按钮仍在窗口内且可点击', (tester) async {
    final app = await mountBar(tester);
    expect(tester.takeException(), isNull);
    for (final label in ['新建标签页', '配置和连接', 'AI 助手', '设置']) {
      final button = find.byTooltip(label);
      expect(tester.getRect(button).right, lessThanOrEqualTo(480));
      expect(button.hitTestable(), findsOneWidget);
    }
    await tester.tap(find.byTooltip('AI 助手'));
    await tester.pump();
    expect(app.aiVisible, isTrue);
    final aiButton = find.byTooltip('AI 助手');
    final openIcon = find.descendant(
      of: aiButton,
      matching: find.byIcon(Icons.chat_bubble),
    );
    final closedIcon = find.descendant(
      of: aiButton,
      matching: find.byIcon(Icons.chat_bubble_outline),
    );
    expect(openIcon, findsOneWidget);
    app.selectTab(1);
    await tester.pump();
    expect(closedIcon, findsOneWidget);
    app.selectTab(0);
    await tester.pump(const Duration(seconds: 1));
    expect(openIcon, findsOneWidget);
  });

  testWidgets('拖动设置按钮右侧的空白会启动窗口拖动', (tester) async {
    await mountBar(tester);
    final methods = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      WindowControl.channel,
      (call) async {
        methods.add(call.method);
        return null;
      },
    );
    final bar = tester.getRect(find.byType(AppTabBar));
    final settings = tester.getRect(find.byTooltip('设置'));
    final start = Offset((bar.right + settings.right) / 2, bar.center.dy);
    await tester.dragFrom(start, const Offset(-50, 14));
    await tester.pump(kDoubleTapTimeout);
    expect(methods, ['startDrag']);
  }, skip: !Platform.isMacOS);

  testWidgets('第2页点加号在末尾新增第11页并激活，保留原有标签', (tester) async {
    final app = await mountBar(tester, count: 10, width: 1000);
    for (var i = 0; i < app.tabs.length; i++) {
      app.tabs[i] = TerminalTab(TerminalSession(profile: _localProfile))
        ..customTitle = 'Existing shell ${i + 1}';
    }
    app.selectTab(1);
    await tester.pumpAndSettle();
    final originalTabs = List<AppTab>.of(app.tabs);

    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    expect(app.tabs, hasLength(11));
    expect(originalTabs, isNot(contains(app.activeTab)));
    expect(app.activeTab, isA<TerminalTab>());
    expect(app.activeIndex, 10, reason: '新标签应追加到末尾，不应占用原有第3页的位置');
    expect(app.tabs.take(10), orderedEquals(originalTabs));
    expect(app.activeTab, same(app.tabs.last));
    final active = tester.getRect(find.byKey(ValueKey(app.activeTab!.key)));
    final viewport = tester.getRect(find.byType(ReorderableListView));
    expect(active.left, greaterThanOrEqualTo(viewport.left));
    expect(active.right, lessThanOrEqualTo(viewport.right));
    await tester.pump(const Duration(seconds: 1));
  });

  for (final flexible in [false, true]) {
    testWidgets('标签可横向滚动，操作按钮位置不变（铺满：$flexible）', (tester) async {
      await mountBar(tester, flexible: flexible);
      expect(tester.takeException(), isNull);
      final buttonRect = tester.getRect(find.byTooltip('设置'));
      final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
      expect(scrollable.position.maxScrollExtent, greaterThan(0));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(find.byType(ReorderableListView)),
          scrollDelta: const Offset(160, 0),
        ),
      );
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, greaterThan(0));
      expect(tester.getRect(find.byTooltip('设置')), buttonRect);
      expect(find.byTooltip('设置').hitTestable(), findsOneWidget);
    });
  }

  testWidgets('大量固定标签和更新提示不会挤出操作按钮', (tester) async {
    UpdateCheck.available.value = const UpdateInfo(
      latest: 'v2.1.0',
      url: 'https://example.com/releases/v2.1.0',
      newer: true,
    );
    await mountBar(tester, pinned: 20, flexible: true);
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('设置').hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byTooltip('设置')).right, lessThanOrEqualTo(480));
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
  });

  testWidgets('新建和切换到两端标签时自动滚入可见区域', (tester) async {
    final app = await mountBar(tester);
    void expectActiveVisible() {
      final viewport = tester.getRect(find.byType(ReorderableListView));
      final active = tester.getRect(find.byKey(ValueKey(app.activeTab!.key)));
      expect(active.left, greaterThanOrEqualTo(viewport.left));
      expect(active.right, lessThanOrEqualTo(viewport.right));
    }

    app.selectTab(app.tabs.length - 1);
    await tester.pumpAndSettle();
    expectActiveVisible();
    await tester.pump(const Duration(seconds: 1));
    app.tabs.add(WelcomeTab());
    app.selectTab(app.tabs.length - 1);
    await tester.pumpAndSettle();
    expectActiveVisible();
    app.selectTab(0);
    await tester.pumpAndSettle();
    expectActiveVisible();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('鼠标滚轮可浏览横向标签且不会被普通重建拉回', (tester) async {
    final app = await mountBar(tester);
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: tester.getCenter(find.byType(ReorderableListView)),
        scrollDelta: const Offset(0, 160),
      ),
    );
    await tester.pumpAndSettle();
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, greaterThan(0));
    final offset = scrollable.position.pixels;
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, offset);
  });

  testWidgets('固定标签占满视口时普通标签仍保留最小宽度', (tester) async {
    final app = await mountBar(tester, count: 21, pinned: 20, flexible: true);
    expect(tester.takeException(), isNull);
    app.selectTab(20);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final active = tester.getRect(find.byKey(ValueKey(app.activeTab!.key)));
    expect(active.width, greaterThanOrEqualTo(90));
    expect(
      active.right,
      lessThanOrEqualTo(tester.getRect(find.byType(ReorderableListView)).right),
    );
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('增加标签和缩窄窗口时按钮靠右且当前标签可见', (tester) async {
    final app = await mountBar(tester, count: 1, width: 1000);
    final settingsRect = tester.getRect(find.byTooltip('设置'));
    app.tabs.addAll(List.generate(19, (_) => WelcomeTab()));
    app.selectTab(19);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byTooltip('设置')), settingsRect);

    await tester.binding.setSurfaceSize(const Size(480, 200));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final resizedSettingsRect = tester.getRect(find.byTooltip('设置'));
    expect(480 - resizedSettingsRect.right, 4 + settingsRect.width / 2);
    final active = tester.getRect(find.byKey(ValueKey(app.activeTab!.key)));
    final viewport = tester.getRect(find.byType(ReorderableListView));
    expect(active.left, greaterThanOrEqualTo(viewport.left));
    expect(active.right, lessThanOrEqualTo(viewport.right));
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(app.activeTab, isA<SettingsTab>());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('横向滚动布局仍支持拖动标签排序', (tester) async {
    final app = await mountBar(tester, width: 900);
    final first = app.tabs.first;
    final drag = await tester.startGesture(
      tester.getCenter(find.byKey(ValueKey(first.key))),
    );
    await tester.pump();
    await drag.moveBy(const Offset(20, 0));
    await tester.pump();
    await drag.moveBy(const Offset(300, 0));
    await tester.pump(const Duration(milliseconds: 300));
    await drag.up();
    await tester.pumpAndSettle();
    expect(app.tabs.indexOf(first), 2);
    expect(find.byTooltip('设置').hitTestable(), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });
}
