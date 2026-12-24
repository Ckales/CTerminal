import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cterminal/app_state.dart';
import 'package:cterminal/i18n.dart';
import 'package:cterminal/pane_tree.dart';
import 'package:cterminal/src/rust/api/ai.dart' as ai;
import 'package:cterminal/src/rust/api/terminal.dart' as terminal;
import 'package:cterminal/src/rust/frb_generated.dart';
import 'package:cterminal/terminal/terminal_session.dart';
import 'package:cterminal/terminal/terminal_view.dart';
import 'package:cterminal/theme.dart';
import 'package:cterminal/ui/ai_workspace.dart';
import 'package:cterminal/ui/settings/ai_page.dart';
import 'package:cterminal/ui/settings/settings_page.dart';
import 'package:cterminal/ui/settings/widgets.dart';
import 'package:cterminal/ui/split_view.dart';
import 'package:cterminal/window_control.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

class _FakeApi extends Fake implements RustLibApi {
  String history = '[]';
  int historySaveCount = 0;
  String memory = '{"generation":0,"entries":[]}';
  int nextMemoryId = 1;
  bool failHistoryLoad = false;
  String Function(String)? resumeHistory;
  Completer<String>? nextHistoryTitle;
  final memoryAppends = <({String scopeJson, String notesJson, BigInt generation})>[];
  final memoryDeletes = <String>[];
  final conversationDigests = <({int requestId, String purpose, String messagesJson})>[];
  final digestResponses = <String, String>{};

  Iterable<({int requestId, String purpose, String messagesJson})>
  get titleRequests =>
      conversationDigests.where((call) => call.purpose == 'title');

  @override
  String crateApiAiAiMemoryScope({
    required String profileType,
    required String profileId,
    required String profileName,
    required String cwd,
  }) => jsonEncode({
    'key': '$profileType/$profileId/$cwd',
    'label': '$profileName · $cwd',
  });

  @override
  String crateApiAiAiMemoryGroupScope({required String scopesJson}) {
    final scopes = (jsonDecode(scopesJson) as List)
        .map((scope) => Map<String, dynamic>.from(scope as Map))
        .toList();
    return jsonEncode({
      'key': 'group:${scopes.map((scope) => scope['key']).join('|')}',
      'label': scopes.map((scope) => scope['label']).join('、'),
    });
  }

  @override
  String crateApiAiAiMemoryLoad() => memory;

  @override
  String crateApiAiAiMemoryContext({required String scopeJson}) {
    final requestedScope = jsonDecode(scopeJson) as Map<String, dynamic>;
    final entries = (jsonDecode(memory)['entries'] as List)
        .where(
          (entry) =>
              ((entry as Map)['scope'] as Map?)?['key'] ==
              requestedScope['key'],
        )
        .map((entry) => (entry as Map)['text'] as String)
        .toList();
    return entries.isEmpty ? '' : jsonEncode(entries);
  }

  @override
  Future<void> crateApiAiAiMemoryAppend({
    required String scopeJson,
    required String notesJson,
    required BigInt generation,
  }) async {
    memoryAppends.add((
      scopeJson: scopeJson,
      notesJson: notesJson,
      generation: generation,
    ));
    final data = Map<String, dynamic>.from(jsonDecode(memory) as Map);
    final scope = jsonDecode(scopeJson) as Map<String, dynamic>;
    final notes = jsonDecode(notesJson) as List;
    final entries = List<Map<String, dynamic>>.from(
      (data['entries'] as List).map(
        (entry) => Map<String, dynamic>.from(entry as Map),
      ),
    );
    for (final note in notes) {
      final text = note is String ? note : (note as Map)['text'] as String?;
      if (text == null || text.trim().isEmpty) continue;
      entries.add({
        'id': 'memory-${nextMemoryId++}',
        'scope': scope,
        'text': text,
      });
    }
    memory = jsonEncode({'generation': generation.toInt(), 'entries': entries});
  }

  @override
  Future<void> crateApiAiAiMemoryDelete({required String id}) async {
    memoryDeletes.add(id);
    final data = Map<String, dynamic>.from(jsonDecode(memory) as Map);
    final entries = (data['entries'] as List)
        .where((entry) => (entry as Map)['id'] != id)
        .toList();
    memory = jsonEncode({
      'generation': (data['generation'] as int) + 1,
      'entries': entries,
    });
  }

  @override
  Future<String> crateApiAiAiConversationDigest({
    required int requestId,
    required String purpose,
    required String messagesJson,
  }) async {
    conversationDigests.add((
      requestId: requestId,
      purpose: purpose,
      messagesJson: messagesJson,
    ));
    if (purpose == 'title') return nextHistoryTitle?.future ?? '';
    return digestResponses[purpose] ?? (purpose == 'handoff' ? '## Handoff summary' : '[]');
  }

  @override
  String crateApiAiAiHistoryLoad() {
    if (failHistoryLoad) throw StateError('invalid history');
    return history;
  }

  @override
  void crateApiAiAiHistorySave({required String json}) {
    historySaveCount++;
    history = json;
  }

  @override
  String crateApiAiAiHistoryResume({required String messagesJson}) =>
      resumeHistory?.call(messagesJson) ?? messagesJson;

  bool hasApiKey = true;
  int nextRequestId = 100;
  final agentChats =
      <
        ({
          int requestId,
          String presetId,
          String messages,
          String context,
          int terminalId,
          String? targetsJson,
          StreamController<ai.AiChatEvent> events,
        })
      >[];
  final toolExecutions =
      <({int terminalId, String callId, String command, bool currentShell})>[];
  final autoExecuteArgumentsJson = <String>[];
  final screenReads = <({int terminalId, int offset})>[];
  final terminalInputs = <({int terminalId, String text})>[];
  final openedTerminalIds = <int>[];
  final closedTerminalIds = <int>[];
  final _terminalEvents = <int, StreamController<terminal.TermEvent>>{};
  Completer<String>? nextToolExecution;
  final chats =
      <
        ({
          int requestId,
          String presetId,
          String messages,
          String context,
          StreamController<ai.AiChatEvent> events,
        })
      >[];
  final cancelledIds = <int>[];
  final apiKeys = <String>[];
  final savedConfigs = <String>[];

  @override
  String crateApiSettingsColorSchemes() => '[]';

  @override
  String crateApiTerminalTermCwd({required int id}) => '/tmp';

  @override
  Future<void> crateApiSettingsStateSave({required String json}) async {}

  @override
  bool crateApiAiAiStatus() => hasApiKey;

  @override
  bool crateApiAiAiToolCanAutoExecute({required String argumentsJson}) {
    autoExecuteArgumentsJson.add(argumentsJson);
    final arguments = jsonDecode(argumentsJson);
    return arguments is Map && arguments['effect'] == 'read_only';
  }

  @override
  Future<String> crateApiAiAiToolReadScreen({
    required int terminalId,
    required int scrollbackOffset,
  }) async {
    screenReads.add((terminalId: terminalId, offset: scrollbackOffset));
    return jsonEncode({'status': 'screen', 'output': 'continue? [y/n]'});
  }

  @override
  Future<String> crateApiAiAiToolSendInput({
    required int terminalId,
    required String text,
  }) async {
    terminalInputs.add((terminalId: terminalId, text: text));
    return jsonEncode({'status': 'sent', 'output': ''});
  }

  @override
  Future<void> crateApiAiAiSetApiKey({required String value}) async {
    apiKeys.add(value);
    hasApiKey = value.isNotEmpty;
  }

  @override
  int crateApiAiAiChatPrepare() => nextRequestId++;

  @override
  void crateApiAiAiChatCancel({required int requestId}) {
    cancelledIds.add(requestId);
  }

  @override
  Stream<ai.AiChatEvent> crateApiAiAiAgentStream({
    required int requestId,
    required String presetId,
    required String messagesJson,
    required String context,
    required int terminalId,
    String? targetsJson,
  }) {
    final events = StreamController<ai.AiChatEvent>();
    agentChats.add((
      requestId: requestId,
      presetId: presetId,
      messages: messagesJson,
      context: context,
      terminalId: terminalId,
      targetsJson: targetsJson,
      events: events,
    ));
    return events.stream;
  }

  @override
  Future<String> crateApiAiAiToolExecute({
    required int terminalId,
    required String callId,
    required String command,
    required bool currentShell,
  }) {
    toolExecutions.add((
      terminalId: terminalId,
      callId: callId,
      command: command,
      currentShell: currentShell,
    ));
    return nextToolExecution?.future ??
        Future.value(
          jsonEncode({
            'output': '/tmp/example',
            'exitCode': 0,
            'status': 'completed',
          }),
        );
  }

  @override
  void crateApiAiAiToolCancel({
    required int terminalId,
    required String callId,
  }) {}

  @override
  Stream<ai.AiChatEvent> crateApiAiAiChatStream({
    required int requestId,
    required String presetId,
    required String messagesJson,
    required String context,
  }) {
    final events = StreamController<ai.AiChatEvent>();
    chats.add((
      requestId: requestId,
      presetId: presetId,
      messages: messagesJson,
      context: context,
      events: events,
    ));
    return events.stream;
  }

  @override
  String crateApiAiAiPresetsDefaults() => jsonEncode([
    {'id': 'general', 'name': '通用', 'prompt': 'Be helpful.'},
    {'id': 'concise', 'name': '简洁', 'prompt': 'Be concise.'},
  ]);

  @override
  Future<String> crateApiSettingsConfigSave({required String json}) async {
    savedConfigs.add(json);
    return json;
  }

  @override
  Future<String> crateApiSettingsProfilesList() async => '[]';

  @override
  void crateApiTerminalTermApplySettings() {}

  @override
  Stream<terminal.TermEvent> crateApiTerminalTermOpen({
    required int id,
    required String profileJson,
    required terminal.TermSize size,
  }) {
    openedTerminalIds.add(id);
    final events = StreamController<terminal.TermEvent>();
    _terminalEvents[id] = events;
    return events.stream;
  }

  @override
  void crateApiTerminalTermClose({required int id}) {
    closedTerminalIds.add(id);
    _terminalEvents.remove(id)?.close();
  }

  @override
  terminal.TermFrame? crateApiTerminalTermFrame({required int id}) => null;

  @override
  void crateApiTerminalTermResize({
    required int id,
    required terminal.TermSize size,
  }) {}

  @override
  void crateApiTerminalTermSelectStart({
    required int id,
    required int col,
    required int row,
    required bool rightHalf,
    required int kind,
  }) {}

  @override
  void crateApiTerminalTermSelectUpdate({
    required int id,
    required int col,
    required int row,
    required bool rightHalf,
  }) {}

  @override
  bool crateApiTerminalTermMoveCommandCursor({
    required int id,
    required int col,
    required int row,
    required bool rightHalf,
  }) => false;
}

/// 输入框实际绘制的内容，包含未采纳的灰色建议。
String _renderedDraft(WidgetTester tester, Finder input) {
  final controller = tester.widget<TextField>(input).controller;
  return tester
      .renderObject<RenderEditable>(
        find.descendant(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is EditableText && widget.controller == controller,
          ),
          matching: find.byElementPredicate(
            (element) => element.renderObject is RenderEditable,
          ),
        ),
      )
      .text!
      .toPlainText();
}

Map<String, dynamic> _config({bool service = true}) => {
  'hotkeys': <String, dynamic>{},
  'application': <String, dynamic>{'englishInputOnActivate': false},
  'appearance': <String, dynamic>{},
  'terminal': <String, dynamic>{
    'font': 'monospace',
    'fontSize': 14,
    'lineHeight': 1,
  },
  'ai': <String, dynamic>{
    'baseUrl': service ? 'https://api.example.com/v1' : '',
    'model': service ? 'test-model' : '',
    'panelPosition': 'right',
    'inputSource': 'current',
    'activePreset': 'general',
    'systemPrompt': '',
  },
};

TerminalSession _session(String id) => TerminalSession(
  profile: {
    'id': id,
    'name': id,
    'type': 'local',
    'options': <String, dynamic>{},
  },
);

void _emitToolCall(
  StreamController<ai.AiChatEvent> events, {
  String command = 'pwd',
  String effect = 'read_only',
  int? terminalId,
  bool done = true,
  String name = 'execute_terminal_command',
  String callId = 'call_1',
  Map<String, dynamic>? toolArguments,
}) {
  final arguments = <String, dynamic>{
    ...toolArguments ??
        {'command': command, 'description': '查看当前目录', 'effect': effect},
  };
  if (terminalId != null) arguments['terminal_id'] = terminalId;
  events.add(
    ai.AiChatEvent(
      kind: 'tool_calls',
      text: jsonEncode({
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          {
            'id': callId,
            'type': 'function',
            'function': {'name': name, 'arguments': jsonEncode(arguments)},
          },
        ],
      }),
    ),
  );
  if (done) events.add(const ai.AiChatEvent(kind: 'done', text: ''));
}

void main() {
  late _FakeApi api;

  setUpAll(() {
    api = _FakeApi();
    RustLib.initMock(api: api);
  });

  setUp(() {
    api.history = '[]';
    api.historySaveCount = 0;
    api.memory = '{"generation":0,"entries":[]}';
    api.nextMemoryId = 1;
    api.memoryAppends.clear();
    api.memoryDeletes.clear();
    api.conversationDigests.clear();
    api.digestResponses.clear();
    api.failHistoryLoad = false;
    api.resumeHistory = null;
    api.hasApiKey = true;
    api.chats.clear();
    api.agentChats.clear();
    api.autoExecuteArgumentsJson.clear();
    api.toolExecutions.clear();
    api.screenReads.clear();
    api.terminalInputs.clear();
    api.openedTerminalIds.clear();
    api.closedTerminalIds.clear();
    api.nextToolExecution = null;
    api.cancelledIds.clear();
    api.nextRequestId = 100;
    api.apiKeys.clear();
    api.savedConfigs.clear();
  });

  Future<AppState> mountWorkspace(
    WidgetTester tester, {
    bool service = true,
    List<TerminalSession>? sessions,
    bool startSessions = false,
    Widget child = const ColoredBox(color: Colors.black),
  }) async {
    final app = AppState(config: _config(service: service));
    for (final session in sessions ?? <TerminalSession>[]) {
      app.tabs.add(TerminalTab(session));
      if (startSessions) {
        session.start(
          const terminal.TermSize(
            cols: 80,
            rows: 24,
            cellWidth: 8,
            cellHeight: 16,
          ),
        );
      }
    }
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      WindowControl.channel,
      (_) async => null,
    );
    await tester.binding.setSurfaceSize(const Size(900, 700));
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: AppTheme(
          colors: AppColors.dark,
          child: MaterialApp(
            theme: materialTheme(AppColors.dark),
            home: Scaffold(body: AiWorkspace(child: child)),
          ),
        ),
      ),
    );
    app.toggleAi();
    await tester.pumpAndSettle();
    return app;
  }

  testWidgets('AI 输入框独立保存输入法，聚焦时切换，离开时恢复', (tester) async {
    final app = await mountWorkspace(
      tester,
      child: SettingsPage(tab: SettingsTab('application')),
    );
    final inputSources = <String?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(WindowControl.channel, (call) async {
      if (call.method == 'setAiInputSource') {
        inputSources.add(call.arguments as String?);
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(WindowControl.channel, null);
    });
    final dropdown = find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is ConfigDropdown && widget.path == 'ai.inputSource',
      ),
      matching: find.byType(ChoiceDropdown),
    );
    await tester.ensureVisible(dropdown);
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceDropdown>(dropdown).value, 'current');
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('中文'));
    await tester.pumpAndSettle();
    final saved = jsonDecode(api.savedConfigs.single) as Map;
    expect(saved['ai']['inputSource'], 'zh');
    expect(saved['application']['englishInputOnActivate'], false);

    final input = find.byKey(const ValueKey('ai-input'));
    await tester.showKeyboard(input);
    await tester.pumpAndSettle();
    expect(inputSources, ['zh']);

    tester.widget<TextField>(input).focusNode!.unfocus();
    await tester.pumpAndSettle();
    expect(inputSources, ['zh', null]);

    await app.updateConfig((config) => config['ai']['inputSource'] = 'en');
    await tester.pumpAndSettle();
    expect(inputSources, ['zh', null]);
    await tester.showKeyboard(input);
    await tester.pumpAndSettle();
    expect(inputSources, ['zh', null, 'en']);

    await app.updateConfig((config) => config['ai']['inputSource'] = 'current');
    await tester.pumpAndSettle();
    expect(inputSources, ['zh', null, 'en', null]);
    await app.updateConfig((config) => config['ai']['inputSource'] = 'en');
    await tester.pumpAndSettle();
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(inputSources, ['zh', null, 'en', null, 'en', null]);
    app.dispose();
  }, skip: !Platform.isMacOS);

  testWidgets('消息和草稿保存到本地，重建后可从历史恢复并独立续聊', (tester) async {
    const answer = 'saved **answer**';
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'saved question',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: answer),
    );
    await tester.pump();
    expect(find.text('复制输出'), findsNothing);
    api.chats.single.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('重新生成'), findsOneWidget);
    expect(find.textContaining('处理耗时'), findsOneWidget);
    await tester.tap(find.text('复制输出'));
    await tester.pump();
    expect(clipboard, answer);
    expect(find.textContaining('已复制'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'next draft',
    );
    await app.saveState();
    final stored = jsonDecode(api.history) as List;
    expect(stored.single['messages'], [
      {'role': 'user', 'content': 'saved question'},
      {'role': 'assistant', 'content': answer, 'elapsedMs': isA<int>()},
    ]);
    expect(stored.single['draft'], 'next draft');
    expect(stored.single.containsKey('terminalId'), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
    final reopened = await mountWorkspace(
      tester,
      sessions: [_session('different')],
      startSessions: true,
    );
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('saved question'));
    await tester.pumpAndSettle();
    expect(find.text('saved answer', findRichText: true), findsOneWidget);
    expect(find.text('复制输出'), findsOneWidget);
    expect(find.textContaining('处理耗时'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-input')))
          .controller!
          .text,
      'next draft',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats, hasLength(1));
    expect(api.agentChats.single.terminalId, reopened.activeSession!.id);
    expect(
      jsonDecode(api.agentChats.single.messages),
      contains(equals({'role': 'assistant', 'content': answer})),
    );
    reopened.dispose();
  });

  testWidgets('输入时不重建 transcript，草稿在最后输入后 350ms 保存', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'question');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.chats.single.events
      ..add(const ai.AiChatEvent(kind: 'delta', text: 'answer'))
      ..add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    api.historySaveCount = 0;

    final markdownFinder = find.byType(MarkdownBody);
    expect(markdownFinder, findsWidgets);
    final transcriptBefore = tester.widget<MarkdownBody>(markdownFinder.first);

    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'd');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'draft');
    await tester.pump();
    expect(api.historySaveCount, 0);
    expect(
      identical(
        transcriptBefore,
        tester.widget<MarkdownBody>(markdownFinder.first),
      ),
      isTrue,
    );

    await tester.pump(const Duration(milliseconds: 349));
    expect(api.historySaveCount, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(api.historySaveCount, 1);
    expect((jsonDecode(api.history) as List).single['draft'], 'draft');
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('回复未完成时在输入框灰显下一步建议，Tab 采纳和切换，发送后才继续对话', (tester) async {
    await mountWorkspace(tester);
    final input = find.byKey(const ValueKey('ai-input'));
    await tester.enterText(input, '排查并修复服务报错');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: '已定位问题。'),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(_renderedDraft(tester, input), isEmpty);

    const first = '请修正配置中失效的引用，再运行配置检查。';
    const second = '请先预览现有配置与上次配置的差异，再准备回退。';
    api.chats.single.events.add(
      ai.AiChatEvent(
        kind: 'repair_confirmation',
        text: jsonEncode([
          {'label': '修正配置引用', 'draft': first},
          {'label': '恢复上次配置', 'draft': second},
        ]),
      ),
    );
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(input).controller!;

    expect(_renderedDraft(tester, input), first);
    expect(controller.text, isEmpty);
    expect(find.text('Tab 采纳建议，再按 Tab 切换 · Enter 发送 · Shift+Enter 换行'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(controller.text, first);
    expect(_renderedDraft(tester, input), first);
    expect(find.text('Tab 切换建议 · Enter 发送 · Shift+Enter 换行'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(controller.text, second);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(controller.text, first);

    expect(api.chats, hasLength(1));
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect((jsonDecode(api.chats.last.messages) as List).last['content'], first);
    expect(api.chats, hasLength(2));
    expect(
      find.text('Enter 发送 · Shift+Enter 换行 · 手动附加终端内容'),
      findsOneWidget,
    );

    api.chats.last.events
      ..add(const ai.AiChatEvent(kind: 'delta', text: '这是验证结果。'))
      ..add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pumpAndSettle();
    expect(_renderedDraft(tester, input), isEmpty);
    expect(
      tester.widget<TextField>(input).decoration!.hintText,
      tr('描述你想完成的操作…'),
    );
  });

  testWidgets('历史会话恢复下一步建议，自己输入时不显示，发送时清除', (tester) async {
    api.history = jsonEncode([
      {
        'id': 'pending-repair',
        'title': '服务报错排查',
        'messages': [
          {'role': 'user', 'content': '排查服务报错'},
          {'role': 'assistant', 'content': '服务配置缺失，尚未处理。'},
        ],
        'draft': '',
        'awaitingRepairConfirmation': true,
        'repairSuggestions': [
          {'label': '补齐服务配置', 'draft': '请补齐缺失的服务配置后重新验证。'},
        ],
        'updatedAt': 1000,
      },
    ]);
    final app = await mountWorkspace(tester);
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('服务报错排查'));
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('ai-input'));
    const suggestion = '请补齐缺失的服务配置后重新验证。';
    expect(_renderedDraft(tester, input), suggestion);
    expect(find.text('Tab 采纳建议 · Enter 发送 · Shift+Enter 换行'), findsOneWidget);
    expect(api.chats, isEmpty);

    await tester.enterText(input, '我自己来查');
    await tester.pump();
    expect(_renderedDraft(tester, input), '我自己来查');
    await tester.enterText(input, '');
    await tester.pump();
    expect(_renderedDraft(tester, input), suggestion);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(input).controller!.text, suggestion);
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats, hasLength(1));
    expect(
      (jsonDecode(api.chats.single.messages) as List).last['content'],
      suggestion,
    );
    expect(_renderedDraft(tester, input), isEmpty);
    await app.saveState();
    final record = (jsonDecode(api.history) as List).single as Map;
    expect(record['awaitingRepairConfirmation'], isNull);
    expect(record['repairSuggestions'], isNull);
    expect(record['messages'], hasLength(3));
    app.dispose();
  });

  testWidgets('图片可预览、保存为草稿并单独发送', (tester) async {
    const dataUrl =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l0sAAAAASUVORK5CYII=';
    api.history = jsonEncode([
      {
        'id': 'image-draft',
        'messages': [],
        'draft': 'image draft',
        'draftImages': [dataUrl],
        'context': '',
        'presetId': null,
        'partial': '',
        'updatedAt': 1,
      },
    ]);
    final app = await mountWorkspace(tester);
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('image draft'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('ai-input')), '');
    await tester.pump();
    await app.saveState();
    final saved = jsonDecode(api.history) as List;
    expect(saved.single['draftImages'], [dataUrl]);

    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final sent = jsonDecode(api.chats.single.messages) as List;
    expect(sent.last['role'], 'user');
    expect(sent.last['content'], '');
    expect(sent.last['images'], [dataUrl]);
    expect(find.byType(Image), findsOneWidget);
    api.chats.single.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets(
    'AI 输入框快捷粘贴图片，文字剪贴板沿用文本粘贴',
    (tester) async {
      const png =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';
      var clipboardHasImage = true;
      final app = await mountWorkspace(tester);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(WindowControl.channel, (call) async {
        return call.method == 'readClipboardImage' && clipboardHasImage
            ? base64Decode(png)
            : null;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return switch (call.method) {
          'Clipboard.getData' => clipboardHasImage ? null : {'text': '粘贴的文字'},
          'Clipboard.hasStrings' => {'value': !clipboardHasImage},
          _ => null,
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(WindowControl.channel, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final input = find.byKey(const ValueKey('ai-input'));
      final controller = tester.widget<TextField>(input).controller!;
      await tester.enterText(input, '保留原来的文字');

      Future<void> paste() async {
        final modifier = defaultTargetPlatform == TargetPlatform.macOS
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft;
        await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();
      }

      await paste();
      expect(find.byType(Image), findsOneWidget);
      expect(controller.text, '保留原来的文字');
      expect(api.chats, isEmpty);
      await app.saveState();
      expect((jsonDecode(api.history) as List).single['draftImages'], [
        'data:image/png;base64,$png',
      ]);

      clipboardHasImage = false;
      controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: controller.text.length,
      );
      await paste();
      expect(controller.text, '粘贴的文字');
      expect(find.byType(Image), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      app.dispose();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('新对话归档旧草稿，历史支持打开和删除', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'archived draft',
    );
    await tester.tap(find.byTooltip('新对话'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-input')))
          .controller!
          .text,
      isEmpty,
    );
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('archived draft'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-input')))
          .controller!
          .text,
      'archived draft',
    );
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    expect(jsonDecode(api.history), hasLength(1), reason: api.history);
    await tester.tap(find.byTooltip('删除会话'));
    await tester.pumpAndSettle();
    expect(find.text('暂无历史会话'), findsOneWidget);
    expect(jsonDecode(api.history), isEmpty);
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();
    app.dispose();
  });

  testWidgets('对话标题生成后更新已打开的历史列表并保存', (tester) async {
    final result = Completer<String>();
    api.nextHistoryTitle = result;
    addTearDown(() => api.nextHistoryTitle = null);
    final app = await mountWorkspace(tester);
    await tester.enterText(find.byKey(const ValueKey('ai-input')), '4');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.chats.single.events
      ..add(const ai.AiChatEvent(kind: 'delta', text: '第四项是重启应用。'))
      ..add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump();
    expect(jsonDecode(api.titleRequests.single.messagesJson), containsAll([
      containsPair('content', '4'),
      containsPair('content', '第四项是重启应用。'),
      ]),
    );
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    final before = (jsonDecode(api.history) as List).single as Map;
    result.complete('重启应用');
    await tester.pumpAndSettle();
    expect(find.text('重启应用'), findsOneWidget);
    final after = (jsonDecode(api.history) as List).single as Map;
    expect(after['title'], '重启应用');
    expect(after['updatedAt'], before['updatedAt']);
    await tester.tap(find.text('重启应用'));
    await tester.pumpAndSettle();
    expect(api.titleRequests, hasLength(1));
    await tester.enterText(find.byKey(const ValueKey('ai-input')), '待发送草稿');
    await tester.tap(find.byTooltip('清空对话'));
    await tester.pumpAndSettle();
    await app.saveState();
    final cleared = (jsonDecode(api.history) as List).single as Map;
    expect(cleared['title'], isNull);
    expect(cleared['draft'], '待发送草稿');
    app.dispose();
  });

  testWidgets('归档工具结果在卡片内滚动，续聊时仍用文字提供旧记录', (tester) async {
    final output = List.generate(40, (index) => 'Output line $index').join('\n');
    final messages = [
      {'role': 'user', 'content': 'Show directory'},
      {
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          {
            'id': 'archived-call',
            'type': 'function',
            'function': {
              'name': 'execute_terminal_command',
              'arguments': '{"command":"pwd","description":"Show path"}',
            },
          },
        ],
      },
      {
        'role': 'tool',
        'tool_call_id': 'archived-call',
        'content': jsonEncode({
          'status': 'completed',
          'exitCode': 0,
          'terminal': 'Example terminal',
          'terminalId': 4,
          'output': output,
        }),
      },
    ];
    final resumed = [
      messages.first,
      {'role': 'assistant', 'content': 'Command: pwd'},
      {'role': 'assistant', 'content': 'Recorded command result:\n$output'},
    ];
    final resumeRequests = <Object?>[];
    api.resumeHistory = (json) {
      resumeRequests.add(jsonDecode(json));
      return jsonEncode(resumed);
    };
    api.history = jsonEncode([
      {
        'id': 'archive',
        'title': 'Tool archive',
        'messages': messages,
        'updatedAt': 1,
      },
    ]);
    final app = await mountWorkspace(tester);
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tool archive'));
    await tester.pumpAndSettle();

    expect(find.text('Show path'), findsOneWidget);
    expect(find.text('pwd'), findsNothing);
    expect(find.text(output), findsNothing);
    await tester.tap(find.text('Show path'));
    await tester.pumpAndSettle();
    expect(find.text('pwd'), findsOneWidget);
    final outputText = find.text(output);
    final viewport = find.ancestor(
      of: outputText,
      matching: find.byType(SingleChildScrollView),
    );
    expect(find.text('命令退出码：0'), findsOneWidget);
    expect(find.text('来源终端：Example terminal · #4'), findsOneWidget);
    expect(
      tester.getSize(viewport).height,
      lessThan(tester.getSize(outputText).height),
    );
    final position = Scrollable.of(tester.element(outputText)).position;
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: tester.getCenter(viewport),
        scrollDelta: const Offset(0, 120),
      ),
    );
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    expect(resumeRequests, isEmpty);
    expect((jsonDecode(api.history) as List).single['messages'], messages);

    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'Continue');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(resumeRequests, [messages]);
    expect(jsonDecode(api.chats.single.messages), [
      ...resumed,
      {'role': 'user', 'content': 'Continue'},
    ]);
    expect(api.toolExecutions, isEmpty);
    await tester.pumpWidget(const SizedBox());
    app.dispose();
  });

  testWidgets('已经保存为文字的旧命令按用途折叠，保留原始命令和结果', (tester) async {
    final output = List.generate(40, (index) => 'Legacy line $index').join('\n');
    const requestTitle = 'Command request (a recorded tool result follows; '
        'the request alone does not establish success)';
    const title = 'Recorded command result (status: completed) (exit code: 0)';
    api.history = jsonEncode([
      {
        'id': 'legacy',
        'title': 'Legacy archive',
        'messages': [
          {
            'role': 'assistant',
            'content': 'I will check.\n\n$requestTitle:\n'
                'Command description: Print the working directory\n'
                'Command: pwd\nprintf done',
          },
          {'role': 'assistant', 'content': '$title:\n$output'},
        ],
        'updatedAt': 1,
      },
    ]);
    final app = await mountWorkspace(tester);
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Legacy archive'));
    await tester.pumpAndSettle();

    expect(find.text('I will check.', findRichText: true), findsOneWidget);
    final summary = find.text('Print the working directory');
    final outputText = find.text(output);
    expect(summary, findsOneWidget);
    expect(outputText, findsNothing);
    expect(find.text('pwd\nprintf done'), findsNothing);
    await tester.tap(summary);
    await tester.pumpAndSettle();
    expect(find.text('pwd\nprintf done'), findsOneWidget);
    final viewport = find.ancestor(
      of: outputText,
      matching: find.byType(SingleChildScrollView),
    );
    expect(find.text(title), findsOneWidget);
    expect(
      tester.getSize(viewport).height,
      lessThan(tester.getSize(outputText).height),
    );
    await tester.tap(summary);
    await tester.pumpAndSettle();
    expect(outputText, findsNothing);
    app.dispose();
  });

  testWidgets('打开长历史会话定位到末尾，上滚后可一键回到底部', (tester) async {
    api.history = jsonEncode([
      {
        'id': 'long-history',
        'title': 'Long history',
        'messages': [
          for (var index = 0; index < 35; index++)
            {'role': 'user', 'content': 'Earlier message $index'},
          {
            'role': 'assistant',
            'content': List.generate(
              55,
              (index) => 'Detail $index',
            ).followedBy(['End of history']).join('\n\n'),
          },
        ],
        'updatedAt': 1,
      },
    ]);
    final app = await mountWorkspace(tester);
    final history = find.byTooltip('历史会话');
    await tester.tap(history);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Long history'));
    await tester.pumpAndSettle();

    final messages = find.descendant(
      of: find.byKey(const ValueKey('ai-dock-panel')),
      matching: find.byType(ListView),
    );
    final controller = tester.widget<ListView>(messages).controller!;
    final end = find.text('End of history', findRichText: true);
    final jump = find.byTooltip('滚动到底部');
    expect(controller.position.extentAfter, closeTo(0, 1));
    expect(end.hitTestable(), findsOneWidget);
    expect(jump, findsNothing);

    for (final position in ['right', 'bottom']) {
      app.config['ai']['panelPosition'] = position;
      app.notifyListeners();
      await tester.pumpAndSettle();
      final scrollPoint = tester.getTopLeft(messages) + const Offset(12, 12);
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: scrollPoint,
          scrollDelta: const Offset(0, -450),
        ),
      );
      await tester.pumpAndSettle();
      final arrow = find.byIcon(Icons.arrow_downward);
      expect(
        controller.position.extentAfter,
        greaterThan(200),
        reason: position,
      );
      expect(jump, findsOneWidget, reason: position);
      expect(arrow.hitTestable(), findsOneWidget, reason: position);
      await tester.tap(arrow);
      await tester.pumpAndSettle();
      expect(controller.position.extentAfter, closeTo(0, 1));
      expect(end.hitTestable(), findsOneWidget);
      expect(jump, findsNothing);
    }

    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('旧会话按打开补标题，删除后忽略迟到的标题', (tester) async {
    final result = Completer<String>();
    api.nextHistoryTitle = result;
    addTearDown(() => api.nextHistoryTitle = null);
    api.history = jsonEncode([
      {
        'id': 'old-conversation',
        'messages': [
          {'role': 'user', 'content': '4'},
          {'role': 'assistant', 'content': '第四项是检查日志。'},
        ],
        'updatedAt': 1,
      },
    ]);
    final app = await mountWorkspace(tester);
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    expect(api.titleRequests, isEmpty);
    await tester.tap(find.text('4'));
    await tester.pumpAndSettle();
    final request = api.titleRequests.single;
    expect(request.messagesJson, contains('第四项是检查日志。'));
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除会话'));
    await tester.pumpAndSettle();
    expect(api.cancelledIds, contains(request.requestId));
    result.complete('检查日志');
    await tester.pumpAndSettle();
    expect(find.text('暂无历史会话'), findsOneWidget);
    expect(jsonDecode(api.history), isEmpty);
    app.dispose();
  });

  testWidgets('关闭终端后历史仍保留未完成回复', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'partial question',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.agentChats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'partial answer'),
    );
    await tester.pump(const Duration(milliseconds: 40));
    app.closeTab(app.tabs.first);
    app.toggleAi();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('partial question'));
    await tester.pumpAndSettle();
    expect(find.text('partial answer'), findsOneWidget);
    expect(api.cancelledIds, isNotEmpty);
    expect(api.toolExecutions, isEmpty);
    app.dispose();
  });

  testWidgets('终端关闭后迟到的执行结果显示在已打开的历史并保存', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    api.nextToolExecution = Completer<String>();
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'inspect');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.ensureVisible(find.text('确认执行'));
    await tester.tap(find.text('确认执行'));
    await tester.pump();
    app.closeTab(app.tabs.first);
    await tester.pump();
    if (!app.aiVisible) app.toggleAi();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('inspect'));
    await tester.pumpAndSettle();
    api.nextToolExecution!.complete(
      jsonEncode({
        'status': 'completed',
        'output': 'late output',
        'exitCode': 0,
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('查看当前目录'), findsOneWidget);
    expect(find.text('late output'), findsNothing);
    await tester.tap(find.text('查看当前目录'));
    await tester.pumpAndSettle();
    expect(find.text('命令退出码：0'), findsOneWidget);
    expect(find.text('late output'), findsOneWidget);
    final messages =
        (jsonDecode(api.history) as List).single['messages'] as List;
    expect(messages.last['role'], 'tool');
    expect(
      jsonDecode(messages.last['content'] as String)['output'],
      'late output',
    );
    expect(api.agentChats, hasLength(1));
    app.dispose();
  });

  testWidgets('历史读取失败显示错误并保留原文件', (tester) async {
    api.history = '{';
    api.failHistoryLoad = true;
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'do not overwrite',
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('读取历史会话失败'), findsOneWidget);
    await app.saveState();
    expect(api.history, '{');
    app.dispose();
  });

  testWidgets('未配置服务显示入口且发送不可用', (tester) async {
    final app = await mountWorkspace(tester, service: false);
    expect(find.text('连接你的 AI 服务后即可开始。'), findsOneWidget);
    expect(find.text('配置 AI 服务'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'hello');
    await tester.pump();
    final sendButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '发送',
    );
    expect(tester.widget<IconButton>(sendButton).onPressed, isNull);
    expect(api.chats, isEmpty);
    app.dispose();
  });

  testWidgets('Enter 发送，Shift+Enter 换行，输入法组合时不发送', (tester) async {
    final app = await mountWorkspace(tester);
    final inputFinder = find.byKey(const ValueKey('ai-input'));
    await tester.enterText(inputFinder, 'send this');
    await tester.pump();
    await tester.tap(inputFinder);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(api.chats, hasLength(1));
    expect(
      (jsonDecode(api.chats.single.messages) as List).last['content'],
      'send this',
    );
    expect(tester.widget<TextField>(inputFinder).controller!.text, '');

    api.chats.single.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.enterText(inputFinder, 'line one');
    await tester.pump();
    await tester.tap(inputFinder);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    expect(api.chats, hasLength(1));
    expect(
      tester.widget<TextField>(inputFinder).controller!.text,
      'line one\n',
    );

    final controller = tester.widget<TextField>(inputFinder).controller!;
    controller.value = const TextEditingValue(
      text: 'composing',
      composing: TextRange(start: 0, end: 9),
    );
    await tester.pump();
    await tester.tap(inputFinder);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(api.chats, hasLength(1));
    expect(controller.text, 'composing');
    app.dispose();
  });

  testWidgets('AI 输入框换行超出可见区域时跟随光标滚动', (tester) async {
    final app = await mountWorkspace(tester);
    final input = find.byKey(const ValueKey('ai-input'));
    final resizeHandle = find.byKey(const ValueKey('ai-input-resize-handle'));
    await tester.drag(resizeHandle, const Offset(0, 50));
    await tester.pumpAndSettle();
    await tester.enterText(input, '!!\n1');
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();

    final editable = tester.state<EditableTextState>(find.byType(EditableText));
    expect(editable.textEditingValue.text, '!!\n1\n');
    expect(
      editable.textEditingValue.selection,
      const TextSelection.collapsed(offset: 5),
    );
    final renderEditable = editable.renderEditable;
    final caret = renderEditable.getLocalRectForCaret(
      editable.textEditingValue.selection.extent,
    );
    expect(caret.top, greaterThanOrEqualTo(0));
    expect(caret.bottom, lessThanOrEqualTo(renderEditable.size.height));
    app.dispose();
  });

  testWidgets('流式增量立即显示；中断后重试不重复追加用户消息', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'show a command',
    );
    await tester.pump();
    final sendButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '发送',
    );
    expect(tester.widget<IconButton>(sendButton).onPressed, isNotNull);
    await tester.tap(sendButton);
    await tester.pump();
    expect(api.chats, hasLength(1));
    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'partial '),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('partial', findRichText: true), findsOneWidget);

    api.chats.single.events.addError(StateError('temporary failure'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('temporary failure'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(api.chats, hasLength(2));
    final sent = jsonDecode(api.chats.last.messages) as List;
    expect(sent.where((message) => message['role'] == 'user'), hasLength(1));
    expect(sent.last['content'], 'show a command');
    expect(sent.any((message) => message['content'] == 'partial '), isFalse);
    api.chats.last.events.add(
      const ai.AiChatEvent(kind: 'delta', text: '```sh\necho ready\n```'),
    );
    api.chats.last.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('echo ready'), findsOneWidget);

    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    final input = find.byKey(const ValueKey('ai-input'));
    final inputRect = tester.getRect(input);
    final sendRect = tester.getRect(find.byTooltip('发送'));
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(clipboard, 'echo ready');
    final copyTip = find.byKey(const ValueKey('ai-copy-tip'));
    final aiPanel = find.byKey(const ValueKey('ai-dock-panel'));
    expect(copyTip, findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.getRect(input), inputRect);
    expect(tester.getRect(find.byTooltip('发送')), sendRect);
    expect(tester.getCenter(copyTip), tester.getCenter(aiPanel));
    expect(copyTip.hitTestable(), findsNothing);
    expect(find.textContaining('Shift+Enter 换行'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('复制'));
    await tester.pump(const Duration(seconds: 1));
    expect(copyTip, findsOneWidget);
    app.config['ai']['panelPosition'] = 'bottom';
    app.notifyListeners();
    await tester.pump();
    expect(tester.getCenter(copyTip), tester.getCenter(aiPanel));
    await tester.pump(const Duration(milliseconds: 550));
    expect(copyTip, findsNothing);
    app.dispose();
  });

  for (final panelPosition in ['right', 'bottom']) {
    testWidgets('流式输出时鼠标上滚可暂停跟随，回到底部后恢复（$panelPosition）', (tester) async {
      final app = await mountWorkspace(tester);
      app.config['ai']['panelPosition'] = panelPosition;
      app.notifyListeners();
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ai-input')), 'explain');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      final events = api.chats.single.events;
      events.add(
        ai.AiChatEvent(
          kind: 'delta',
          text: List.generate(80, (index) => 'Response line $index').join('\n'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();

      final messages = find.descendant(
        of: find.byKey(const ValueKey('ai-dock-panel')),
        matching: find.byType(ListView),
      );
      final controller = tester.widget<ListView>(messages).controller!;
      final scrollPoint = tester.getTopLeft(messages) + const Offset(12, 12);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(controller.position.maxScrollExtent, greaterThan(200));
      expect(
        controller.offset,
        closeTo(controller.position.maxScrollExtent, 1),
      );
      expect(controller.position.extentAfter, closeTo(0, 1));

      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: scrollPoint,
          scrollDelta: const Offset(0, -24),
        ),
      );
      await tester.pump();
      final readingOffset = controller.offset;
      expect(controller.position.extentAfter, greaterThan(20));
      expect(controller.position.extentAfter, lessThan(72));
      final outputExtent = controller.position.maxScrollExtent;

      for (var index = 0; index < 3; index++) {
        events.add(
          ai.AiChatEvent(kind: 'delta', text: '\n\nMore output $index'),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump();
        expect(
          find.text('More output $index', findRichText: true),
          findsOneWidget,
        );
        expect(controller.offset, closeTo(readingOffset, 1));
      }
      expect(controller.position.maxScrollExtent, greaterThan(outputExtent));

      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: scrollPoint,
          scrollDelta: const Offset(0, 10000),
        ),
      );
      await tester.pump();
      expect(controller.position.extentAfter, closeTo(0, 1));
      events.add(
        const ai.AiChatEvent(kind: 'delta', text: '\n\nLatest output'),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      expect(controller.position.extentAfter, closeTo(0, 1));

      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: scrollPoint,
          scrollDelta: const Offset(0, -250),
        ),
      );
      await tester.pump();
      expect(controller.position.extentAfter, greaterThan(200));
      final busyTip = find.byKey(const ValueKey('ai-busy-tip'));
      expect(busyTip.hitTestable(), findsOneWidget);
      await tester.tap(busyTip);
      await tester.pump();
      expect(controller.position.extentAfter, closeTo(0, 1));

      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: scrollPoint,
          scrollDelta: const Offset(0, -250),
        ),
      );
      await tester.pump();
      final input = find.byKey(const ValueKey('ai-input'));
      await tester.enterText(input, 'queued follow-up');
      await tester.pump();
      expect(controller.position.extentAfter, greaterThan(200));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(api.chats, hasLength(1));
      expect(controller.position.extentAfter, closeTo(0, 1));
      expect(tester.widget<TextField>(input).controller!.text, isEmpty);

      events.add(const ai.AiChatEvent(kind: 'done', text: ''));
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.chats, hasLength(2));
      expect(api.chats.last.messages, contains('queued follow-up'));
      api.chats.last.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
      await tester.pumpAndSettle();
      expect(busyTip, findsNothing);

      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: scrollPoint,
          scrollDelta: const Offset(0, -250),
        ),
      );
      await tester.pump();
      expect(controller.position.extentAfter, greaterThan(200));
      await tester.enterText(input, 'follow up');
      await tester.pump();
      expect(controller.position.extentAfter, greaterThan(200));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.chats, hasLength(3));
      expect(controller.position.extentAfter, closeTo(0, 1));
      api.chats.last.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
      await tester.pumpAndSettle();
      app.dispose();
    });
  }

  testWidgets(
    '拖选 AI 回复的多个段落和代码块后一次复制',
    (tester) async {
      final app = await mountWorkspace(tester);
      await tester.enterText(find.byKey(const ValueKey('ai-input')), 'explain');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      final events = api.chats.single.events;
      events.add(
        const ai.AiChatEvent(
          kind: 'delta',
          text:
              'First **paragraph**.\n\nSecond `paragraph`.\n\n'
              '```text\nexample.com\n192.0.2.1\n```\n\nLast paragraph.',
        ),
      );
      events.add(const ai.AiChatEvent(kind: 'done', text: ''));
      await tester.pumpAndSettle();

      String? clipboard;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final first = find.text('First paragraph.', findRichText: true);
      for (final text in [
        'First paragraph.',
        'Second paragraph.',
        'example.com\n192.0.2.1',
      ]) {
        final paragraph = find.byWidgetPredicate(
          (widget) => widget is RichText && widget.text.toPlainText() == text,
        );
        expect(
          tester.widget<RichText>(paragraph).selectionColor,
          const Color(0xff365a9d),
        );
      }
      final last = find.text('Last paragraph.', findRichText: true);
      final firstBounds = tester.getRect(first);
      final lastBounds = tester.getRect(last);
      final mouse = await tester.startGesture(
        firstBounds.centerLeft + const Offset(1, 0),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(tester.getCenter(last));
      await tester.pump();
      await mouse.moveTo(lastBounds.centerRight - const Offset(1, 0));
      await mouse.up();
      await tester.pump();
      final modifier = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();

      expect(
        clipboard,
        'First paragraph.\n\nSecond paragraph.\n\n'
        'example.com\n192.0.2.1\n\nLast paragraph.',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      app.dispose();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    '跨轮拖选 AI 回复和用户追问后一次复制',
    (tester) async {
      final app = await mountWorkspace(tester);
      final input = find.byKey(const ValueKey('ai-input'));
      for (final (question, answer) in [
        ('Explain this', 'First **reply**.'),
        ('Can this be improved?', 'Second `reply`.'),
      ]) {
        await tester.enterText(input, question);
        await tester.pump();
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        final events = api.chats.last.events;
        events.add(ai.AiChatEvent(kind: 'delta', text: answer));
        events.add(const ai.AiChatEvent(kind: 'done', text: ''));
        await tester.pumpAndSettle();
      }

      final clipboard = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final first = tester.getRect(
        find.text('First reply.', findRichText: true),
      );
      final question = tester.getCenter(find.text('Can this be improved?'));
      final last = tester.getRect(
        find.text('Second reply.', findRichText: true),
      );
      const selected = 'First reply.\n\nCan this be improved?\n\nSecond reply.';
      for (final reverse in [false, true]) {
        await app.updateConfig(
          (config) => config['terminal']['copyOnSelect'] = reverse,
        );
        await tester.pumpAndSettle();
        final start = first.centerLeft + const Offset(1, 0);
        final end = last.centerRight - const Offset(1, 0);
        final mouse = await tester.startGesture(
          reverse ? end : start,
          kind: PointerDeviceKind.mouse,
        );
        await mouse.moveTo(question);
        await tester.pump();
        await mouse.moveTo(reverse ? start : end);
        await tester.pump();
        expect(clipboard, isEmpty);
        await mouse.up();
        await tester.pump();

        if (!reverse) {
          expect(clipboard, isEmpty);
          final modifier = defaultTargetPlatform == TargetPlatform.macOS
              ? LogicalKeyboardKey.metaLeft
              : LogicalKeyboardKey.controlLeft;
          await tester.sendKeyDownEvent(modifier);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
          await tester.sendKeyUpEvent(modifier);
          await tester.pump();
        }
        expect(clipboard, [selected]);
        clipboard.clear();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      app.dispose();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('跨轮拖选时滚动离开起点仍保留已选中的消息', (tester) async {
    final messages = [
      for (var index = 1; index <= 20; index++) ...[
        {'role': 'assistant', 'content': 'Reply $index'},
        {'role': 'user', 'content': 'Question $index'},
      ],
      {'role': 'assistant', 'content': 'Final reply.'},
    ];
    api.history = jsonEncode([
      {
        'id': 'archive',
        'title': 'Selection history',
        'messages': messages,
        'updatedAt': 1,
      },
    ]);
    final app = await mountWorkspace(tester);
    await app.updateConfig(
      (config) => config['terminal']['copyOnSelect'] = true,
    );
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Selection history'));
    await tester.pumpAndSettle();

    final clipboard = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final scrollable = find.descendant(
      of: find.byType(SelectionArea),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable).position;
    final viewport = tester.getRect(scrollable);
    final finalReply = tester.getRect(
      find.text('Final reply.', findRichText: true),
    );
    final mouse = await tester.startGesture(
      finalReply.centerRight - const Offset(1, 0),
      kind: PointerDeviceKind.mouse,
    );
    final dragPoint = Offset(finalReply.left + 2, viewport.top + 30);
    await mouse.moveTo(dragPoint);
    await tester.pump();
    for (var step = 0; step < 30 && position.pixels > 0; step++) {
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: dragPoint,
          scrollDelta: const Offset(0, -200),
        ),
      );
      await tester.pump();
      await mouse.moveTo(dragPoint + Offset(0, step.isEven ? 1 : 0));
      await tester.pump();
    }
    expect(position.pixels, 0);
    final firstReply = tester.getRect(find.text('Reply 1', findRichText: true));
    await mouse.moveTo(firstReply.centerLeft + const Offset(1, 0));
    await tester.pump();
    await mouse.up();
    await tester.pump();

    expect(clipboard, [
      messages.map((message) => message['content']).join('\n\n'),
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('AI 回复拖选完成后按现有设置自动复制', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'explain');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final events = api.chats.single.events;
    events.add(
      const ai.AiChatEvent(
        kind: 'delta',
        text:
            'First paragraph.\n\n```text\nexample.com\n```\n\nLast paragraph.',
      ),
    );
    events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pumpAndSettle();

    final clipboard = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final first = find.text('First paragraph.', findRichText: true);
    final last = find.text('Last paragraph.', findRichText: true);
    for (final enabled in [false, true]) {
      await app.updateConfig(
        (config) => config['terminal']['copyOnSelect'] = enabled,
      );
      await tester.pumpAndSettle();
      final start = tester.getRect(first).centerLeft + const Offset(1, 0);
      final end = tester.getRect(last).centerRight - const Offset(1, 0);
      final mouse = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(tester.getCenter(last));
      await tester.pump();
      await mouse.moveTo(end);
      await tester.pump();
      expect(clipboard, isEmpty);
      await mouse.up();
      await tester.pump();
      expect(
        clipboard,
        enabled
            ? ['First paragraph.\n\nexample.com\n\nLast paragraph.']
            : isEmpty,
      );
    }
    await tester.tapAt(tester.getCenter(first), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(clipboard, hasLength(1));

    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('AI 输入框拖选草稿后自动复制选中的文字', (tester) async {
    final app = await mountWorkspace(tester);
    await app.updateConfig(
      (config) => config['terminal']['copyOnSelect'] = true,
    );
    final input = find.byKey(const ValueKey('ai-input'));
    await tester.enterText(input, 'Draft selection');
    await tester.pumpAndSettle();

    final clipboard = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final editable = find.descendant(
      of: input,
      matching: find.byType(EditableText),
    );
    final render = tester.state<EditableTextState>(editable).renderEditable;
    Offset at(int offset) => render.localToGlobal(
      render.getLocalRectForCaret(TextPosition(offset: offset)).centerLeft,
    );
    final mouse = await tester.startGesture(
      at(0),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(at(5));
    await tester.pump();
    expect(clipboard, isEmpty);
    await mouse.up();
    await tester.pump();
    expect(clipboard, ['Draft']);
    expect(tester.widget<TextField>(input).controller!.text, 'Draft selection');

    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('AI 回复选择后应用重建仍可用 Cmd+C 复制', (tester) async {
    final session = _session('shell');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
      child: Builder(
        builder: (context) {
          final tab = AppScope.of(context).activeTab;
          return tab is TerminalTab
              ? SplitView(tab: tab, visible: true)
              : const SizedBox.shrink();
        },
      ),
    );
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'explain');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.agentChats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'Copyable response.'),
    );
    api.agentChats.single.events.add(
      const ai.AiChatEvent(kind: 'done', text: ''),
    );
    await tester.pumpAndSettle();

    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final response = find.text('Copyable response.', findRichText: true);
    final bounds = tester.getRect(response);
    final mouse = await tester.startGesture(
      bounds.centerLeft + const Offset(1, 0),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(bounds.centerRight - const Offset(1, 0));
    await mouse.up();
    await tester.pump();
    expect(app.aiPanelFocus?.hasFocus, isTrue);

    app.notifyListeners();
    await tester.pump();
    expect(app.aiPanelFocus?.hasFocus, isTrue);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();

    expect(clipboard, 'Copyable response.');
    expect(app.aiPanelFocus?.hasFocus, isTrue);

    final terminalView = find.byType(TerminalView);
    await tester.tapAt(tester.getTopLeft(terminalView) + const Offset(20, 40));
    await tester.pump();
    expect(app.aiPanelFocus?.hasFocus, isFalse);
    final terminalFocus = find.byWidgetPredicate(
      (widget) =>
          widget is Focus && widget.focusNode?.debugLabel == 'terminal',
    );
    expect(tester.widget<Focus>(terminalFocus).focusNode!.hasFocus, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('交接摘要可预览，新对话保留旧会话并携带摘要', (tester) async {
    final app = await mountWorkspace(tester);
    api.digestResponses['handoff'] =
        'Keep the constraints and current findings.';
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'analyze this',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'The answer so far.'),
    );
    api.chats.single.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('交接到新对话'));
    await tester.pumpAndSettle();
    expect(
      find.text('Keep the constraints and current findings.'),
      findsOneWidget,
    );
    final handoffDigest = api.conversationDigests.singleWhere(
      (request) => request.purpose == 'handoff',
    );
    final handoffTranscript =
        jsonDecode(handoffDigest.messagesJson) as List;
    expect(handoffTranscript.map((message) => message['role']), [
      'user',
      'assistant',
    ]);

    await tester.tap(find.text('创建新对话'));
    await tester.pumpAndSettle();
    expect(find.text('The answer so far.'), findsNothing);
    final history = jsonDecode(api.history) as List;
    final savedOldConversation = history.singleWhere(
      (record) => (record['messages'] as List).any(
        (message) => message['content'] == 'The answer so far.',
      ),
    );
    expect(
      (savedOldConversation['messages'] as List).map(
        (message) => message['content'],
      ),
      containsAll(['analyze this', 'The answer so far.']),
    );

    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'continue');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats, hasLength(2));
    expect(
      api.chats.last.context,
      contains(
        'Conversation handoff:\nKeep the constraints and current findings.',
      ),
    );
    app.dispose();
  });

  testWidgets('自动长期记忆排除工具记录、按作用域注入，删除后不再注入', (tester) async {
    final first = _session('local-one');
    final app = await mountWorkspace(
      tester,
      sessions: [first],
      startSessions: true,
    );
    api.digestResponses['memory'] = jsonEncode([
      'Use example.com for documentation URLs.',
    ]);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect project',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(
      api.agentChats.single.events,
      name: 'read_terminal_screen',
      toolArguments: {'scrollback_offset': 0},
    );
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
    expect(api.screenReads, hasLength(1));
    expect(api.agentChats, hasLength(2));
    api.agentChats.last.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'Use example.com in docs.'),
    );
    api.agentChats.last.events.add(
      const ai.AiChatEvent(kind: 'done', text: ''),
    );
    await tester.pumpAndSettle();

    final memoryDigest = api.conversationDigests.singleWhere(
      (request) => request.purpose == 'memory',
    );
    final memoryTranscript = jsonDecode(memoryDigest.messagesJson) as List;
    expect(memoryTranscript.map((message) => message['role']), [
      'user',
      'assistant',
    ]);
    expect(
      memoryTranscript.any((message) => message.containsKey('tool_calls')),
      isFalse,
    );
    expect(api.memoryAppends, hasLength(1));
    final savedScope = jsonDecode(api.memoryAppends.single.scopeJson) as Map;
    expect(savedScope['key'], 'local/local-one//tmp');
    expect(jsonDecode(api.memoryAppends.single.notesJson), [
      'Use example.com for documentation URLs.',
    ]);

    await tester.tap(find.byTooltip('新对话'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'follow up');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.agentChats, hasLength(3));
    expect(
      api.agentChats.last.context,
      contains('Use example.com for documentation URLs.'),
    );

    api.digestResponses['memory'] = '[]';
    api.agentChats.last.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'No additional durable facts.'),
    );
    api.agentChats.last.events.add(
      const ai.AiChatEvent(kind: 'done', text: ''),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('长期记忆'));
    await tester.pumpAndSettle();
    expect(
      find.text('Use example.com for documentation URLs.'),
      findsOneWidget,
    );
    expect(find.text('local-one · /tmp'), findsOneWidget);
    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    expect(api.memoryDeletes, ['memory-1']);
    expect(find.text('Use example.com for documentation URLs.'), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('新对话'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'after deletion',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.agentChats, hasLength(4));
    expect(
      api.agentChats.last.context,
      isNot(contains('Use example.com for documentation URLs.')),
    );
    app.dispose();
  });

  testWidgets('SDK 状态事件显示安装进度且不结束请求', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'use Cline');
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'status', text: '正在安装 SDK…'),
    );
    await tester.pump();

    expect(find.text('正在安装 SDK…'), findsOneWidget);
    expect(find.byTooltip('停止生成'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('ai-input'))).enabled,
      isTrue,
    );

    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'ready'),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('正在安装 SDK…'), findsNothing);
    expect(find.textContaining('ready', findRichText: true), findsOneWidget);
    api.chats.single.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('切换 session 保留草稿，pending 回复归属于原 session', (tester) async {
    final first = _session('first');
    final second = _session('second');
    final app = await mountWorkspace(tester, sessions: [first, second]);

    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'first draft',
    );
    app.selectTab(1);
    app.toggleAi();
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'second question',
    );
    await tester.pump();
    final sendButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '发送',
    );
    await tester.tap(sendButton);
    await tester.pump();
    expect(api.chats, hasLength(1));

    app.selectTab(0);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-input')))
          .controller!
          .text,
      'first draft',
    );
    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'answer for second'),
    );
    api.chats.single.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pumpAndSettle();
    expect(find.text('answer for second'), findsNothing);

    app.selectTab(1);
    await tester.pumpAndSettle();
    expect(find.text('answer for second'), findsOneWidget);
    app.dispose();
  });

  testWidgets('停止保留已生成内容并取消正确请求；迟到事件不进入下一轮', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'first request',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final first = api.chats.single;
    first.events.add(const ai.AiChatEvent(kind: 'delta', text: 'kept partial'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.textContaining('kept partial', findRichText: true),
      findsOneWidget,
    );

    final input = tester.widget<TextField>(
      find.byKey(const ValueKey('ai-input')),
    );
    expect(input.enabled, isTrue);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'next request',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('停止生成'));
    await tester.pump();
    expect(api.cancelledIds, [first.requestId]);
    expect(find.text('已停止'), findsOneWidget);
    expect(
      find.textContaining('kept partial', findRichText: true),
      findsOneWidget,
    );

    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats, hasLength(2));
    final second = api.chats.last;
    first.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'late stale text'),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.textContaining('late stale text', findRichText: true),
      findsNothing,
    );
    expect(second.presetId, 'general');
    second.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    app.dispose();
  });

  testWidgets('命令执行期间发送的补充消息排在对应工具结果后续传给 AI', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'show current directory',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    _emitToolCall(api.agentChats.single.events);
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('确认执行'), findsOneWidget);

    final toolExecution = Completer<String>();
    api.nextToolExecution = toolExecution;
    await tester.tap(find.text('确认执行'));
    await tester.pump();
    expect(api.toolExecutions, hasLength(1));
    expect(find.text('正在执行命令…'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('ai-busy-tip')).hitTestable(),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'also explain the result',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.agentChats, hasLength(1));
    expect(find.text('待发送'), findsOneWidget);

    toolExecution.complete(
      jsonEncode({
        'output': '/tmp/example',
        'exitCode': 0,
        'status': 'completed',
      }),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.agentChats, hasLength(2));

    final nextMessages = jsonDecode(api.agentChats.last.messages) as List;
    final assistantIndex = nextMessages.indexWhere(
      (message) =>
          message['role'] == 'assistant' && message['tool_calls'] is List,
    );
    final toolIndex = nextMessages.indexWhere(
      (message) => message['role'] == 'tool',
    );
    final supplementIndex = nextMessages.indexWhere(
      (message) =>
          message['role'] == 'user' &&
          message['content'] == 'also explain the result',
    );
    expect(assistantIndex, greaterThanOrEqualTo(0));
    expect(toolIndex, greaterThan(assistantIndex));
    expect(supplementIndex, greaterThan(toolIndex));
    expect(nextMessages[toolIndex]['tool_call_id'], 'call_1');
    expect(
      jsonDecode(nextMessages[toolIndex]['content'] as String)['status'],
      'completed',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('终端读取工具可连续调用超过八轮', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect the terminal repeatedly',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    const callCount = 10;
    for (var index = 0; index < callCount; index++) {
      _emitToolCall(
        api.agentChats[index].events,
        name: 'read_terminal_screen',
        callId: 'read_$index',
        toolArguments: {'scrollback_offset': index},
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.agentChats, hasLength(index + 2));
    }

    expect(api.screenReads, hasLength(callCount));
    expect(api.agentChats, hasLength(callCount + 1));
    final finalMessages = jsonDecode(api.agentChats.last.messages) as List;
    expect(
      finalMessages.where((message) => message['role'] == 'tool').length,
      callCount,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('生成期间发送的补充消息在当前回复结束后开始新请求', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'first question',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats, hasLength(1));

    api.chats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'first answer'),
    );
    await tester.pump(const Duration(milliseconds: 50));
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'follow-up question',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats, hasLength(1));
    expect(find.text('待发送'), findsOneWidget);

    api.chats.first.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.chats, hasLength(2));
    expect(jsonDecode(api.chats.last.messages), [
      {'role': 'user', 'content': 'first question'},
      {'role': 'assistant', 'content': 'first answer'},
      {'role': 'user', 'content': 'follow-up question'},
    ]);

    api.chats.last.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('已排队的补充消息先于尚未执行的工具提议', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    final input = find.byKey(const ValueKey('ai-input'));
    final send = find.byTooltip('发送');
    await tester.enterText(input, 'inspect the terminal');
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    final first = api.agentChats.single;

    await tester.enterText(input, 'do not run that command yet');
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    expect(find.text('待发送'), findsOneWidget);

    _emitToolCall(
      first.events,
      name: 'read_terminal_screen',
      toolArguments: {'scrollback_offset': 0},
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.screenReads, isEmpty);
    expect(api.agentChats, hasLength(2));
    final messages = jsonDecode(api.agentChats.last.messages) as List;
    expect(messages.last['content'], 'do not run that command yet');
    expect(messages.any((message) => message['tool_calls'] != null), isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('工具调用需要确认；批准后结果会继续发送给 AI', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'show current directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.agentChats, hasLength(1));
    expect(api.agentChats.single.terminalId, session.id);

    _emitToolCall(api.agentChats.single.events);
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('确认执行'), findsOneWidget);
    expect(find.text('拒绝执行'), findsOneWidget);
    expect(api.toolExecutions, isEmpty);
    final clearButton = tester.widget<IconButton>(
      find
          .ancestor(
            of: find.byTooltip('清空对话'),
            matching: find.byType(IconButton),
          )
          .first,
    );
    expect(clearButton.onPressed, isNull);
    await tester.tap(find.byTooltip('清空对话'));
    await tester.pump();
    expect(find.text('确认执行'), findsOneWidget);
    expect(api.toolExecutions, isEmpty);

    final toolExecution = Completer<String>();
    api.nextToolExecution = toolExecution;
    await tester.tap(find.text('确认执行'));
    await tester.pump();
    expect(api.toolExecutions, [
      (terminalId: session.id, callId: 'call_1', command: 'pwd', currentShell: false),
    ]);
    expect(find.text('正在执行命令…'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(
            find
                .ancestor(
                  of: find.byTooltip('清空对话'),
                  matching: find.byType(IconButton),
                )
                .first,
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip('清空对话'));
    await tester.pump();
    expect(find.textContaining('pwd'), findsOneWidget);
    expect(api.toolExecutions, hasLength(1));

    toolExecution.complete(
      jsonEncode({
        'output': '/tmp/example',
        'exitCode': 0,
        'status': 'completed',
      }),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.agentChats, hasLength(2));
    final summary = find.text('查看当前目录');
    expect(summary, findsOneWidget);
    expect(find.text('pwd'), findsNothing);
    expect(find.text('/tmp/example'), findsNothing);
    await tester.tap(summary);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('pwd'), findsOneWidget);
    expect(find.text('/tmp/example'), findsOneWidget);
    await tester.tap(summary);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('/tmp/example'), findsNothing);
    final continuedMessages =
        jsonDecode(api.agentChats.last.messages) as List<dynamic>;
    expect(
      continuedMessages.any(
        (message) =>
            message['role'] == 'assistant' && message['tool_calls'] is List,
      ),
      isTrue,
    );
    final toolResult = continuedMessages.singleWhere(
      (message) => message['role'] == 'tool',
    );
    expect(toolResult['tool_call_id'], 'call_1');
    expect(jsonDecode(toolResult['content'] as String), {
      'output': '/tmp/example',
      'exitCode': 0,
      'status': 'completed',
      'tool': 'execute_terminal_command',
      'terminal': 'first',
      'terminalId': session.id,
    });
    app.dispose();
  });

  testWidgets('确认卡内显示完整原始命令，批准后执行内容与预览一致', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    final command = List.generate(
      30,
      (index) => "printf '%s\\n' 'line $index'",
    ).join('\n');
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect command',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(
      api.agentChats.single.events,
      toolArguments: {
        'command': command,
        'description': '查看当前目录',
        'effect': 'read_only',
        'shell_scope': 'current',
      },
    );
    await tester.pump(const Duration(milliseconds: 50));
    final card = find.byKey(const ValueKey('ai-tool-approval'));
    await tester.scrollUntilVisible(
      card,
      300,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pump();
    expect(card, findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.textContaining('当前 shell 中执行')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: card, matching: find.text('查看当前目录')),
      findsOneWidget,
    );
    final preview = find.descendant(
      of: card,
      matching: find.byType(SelectableText),
    );
    expect(tester.widget<SelectableText>(preview).data, command);
    expect(tester.widget<SelectableText>(preview).maxLines, isNull);
    expect(api.toolExecutions, isEmpty);
    await tester.ensureVisible(find.text('确认执行'));
    await tester.pump();
    await tester.tap(find.text('确认执行'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions.single.command, command);
    expect(api.toolExecutions.single.currentShell, isTrue);
    app.dispose();
  });

  testWidgets('auto 按模型分类执行只读命令，其他分类仍确认', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    const compoundReadOnlyCommand =
        'find . -type f -name "*.log" -print0 | xargs -0 grep -n "error"';
    final readOnlyArguments = {
      'command': compoundReadOnlyCommand,
      'description': 'Search logs',
      'effect': 'read_only',
    };
    _emitToolCall(
      api.agentChats.single.events,
      command: compoundReadOnlyCommand,
      toolArguments: readOnlyArguments,
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions.single.command, compoundReadOnlyCommand);
    expect(api.autoExecuteArgumentsJson.single, jsonEncode(readOnlyArguments));
    expect(api.agentChats, hasLength(2));
    expect(find.text('确认执行'), findsNothing);
    final confirmationCases = [
      (command: 'rm -rf example', effect: 'modify'),
      (command: 'cargo build', effect: 'build'),
      (command: 'sudo reboot', effect: 'restart'),
      (command: 'echo unclear', effect: 'unknown'),
    ];
    for (final (index, testCase) in confirmationCases.indexed) {
      _emitToolCall(
        api.agentChats.last.events,
        command: testCase.command,
        effect: testCase.effect,
      );
      await tester.pump(const Duration(milliseconds: 50));
      final approval = find.byKey(const ValueKey('ai-tool-approval'));
      await tester.scrollUntilVisible(
        approval,
        300,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pump();
      expect(find.text('确认执行'), findsOneWidget, reason: testCase.effect);
      expect(
        (jsonDecode(api.autoExecuteArgumentsJson.last) as Map)['effect'],
        testCase.effect,
      );
      await tester.ensureVisible(find.text('拒绝执行'));
      await tester.pump();
      await tester.tap(find.text('拒绝执行'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.toolExecutions, hasLength(1));
      if (index < confirmationCases.length - 1) {
        expect(api.agentChats.length, greaterThan(index + 2));
      }
    }
    app.dispose();
  });

  testWidgets('auto 收到工具调用后停止生成不会执行，迟到 done 也忽略', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final request = api.agentChats.single;
    _emitToolCall(request.events, done: false);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byTooltip('停止生成'));
    await tester.pump();
    request.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions, isEmpty);
    expect(api.agentChats, hasLength(1));
    app.dispose();
  });

  bool autoSelected(WidgetTester tester) =>
      tester
          .widget<Semantics>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('ai-mode-auto')),
                  matching: find.byType(Semantics),
                )
                .last,
          )
          .properties
          .selected ==
      true;

  testWidgets('各标签独立开关 AI 面板并保留会话模式，新对话继承模式', (tester) async {
    final first = _session('first');
    final second = _session('second');
    final app = await mountWorkspace(tester, sessions: [first, second]);
    final panel = find.byKey(const ValueKey('ai-dock-panel'));
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.pump();
    expect(autoSelected(tester), isTrue);
    app.selectTab(1);
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(autoSelected(tester), isFalse);
    app.selectTab(0);
    await tester.pumpAndSettle();
    expect(autoSelected(tester), isTrue);
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    app.selectTab(1);
    await tester.pumpAndSettle();
    expect(autoSelected(tester), isFalse);
    app.selectTab(0);
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(autoSelected(tester), isTrue);

    final newChat = find.byTooltip('新对话');
    await tester.tap(newChat);
    await tester.pumpAndSettle();
    expect(autoSelected(tester), isTrue);

    await tester.tap(find.byKey(const ValueKey('ai-mode-ask')));
    await tester.pump();
    await tester.tap(newChat);
    await tester.pumpAndSettle();
    expect(autoSelected(tester), isFalse);
    app.dispose();
  });

  testWidgets('历史会话重新加载时恢复各自的模式', (tester) async {
    final app = await mountWorkspace(tester);
    final input = find.byKey(const ValueKey('ai-input'));
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.enterText(input, 'Auto conversation');
    await tester.tap(find.byTooltip('新对话'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-mode-ask')));
    await tester.enterText(input, 'Ask conversation');
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();

    api.history = jsonEncode([
      ...jsonDecode(api.history) as List,
      {
        'id': 'legacy-no-mode',
        'messages': [],
        'draft': 'Legacy conversation',
        'updatedAt': 1,
      },
    ]);
    final reopenedApp = await mountWorkspace(tester);
    for (final (title, auto) in [
      ('Auto conversation', true),
      ('Ask conversation', false),
      ('Legacy conversation', false),
    ]) {
      await tester.tap(find.byTooltip('历史会话'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      expect(autoSelected(tester), auto, reason: title);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    reopenedApp.dispose();
  });

  testWidgets('ask 模式下模型判定为只读的命令仍需确认', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ai-mode-ask')));
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events, effect: 'read_only');
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions, isEmpty);
    expect(api.autoExecuteArgumentsJson, isEmpty);
    expect(find.text('确认执行'), findsOneWidget);
    app.dispose();
  });

  testWidgets('目标选择器可选中当前标签的全部分屏', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    app.combineTabs();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选中当前分屏'));
    await tester.pump();
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(ValueKey('ai-target-${shell.id}')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(ValueKey('ai-target-${admin.id}')),
          )
          .value,
      isTrue,
    );
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    app.dispose();
  });

  testWidgets('AI 回复期间上方 SSH 断开，保留两个窗格并显示重新连接', (tester) async {
    final app = await mountWorkspace(
      tester,
      child: Builder(
        builder: (context) {
          final tab = AppScope.of(context).activeTab;
          return tab is TerminalTab
              ? SplitView(tab: tab, visible: true)
              : const SizedBox.shrink();
        },
      ),
    );
    await app.newTab(
      profile: {
        'id': 'quick:ssh',
        'name': 'SSH',
        'type': 'ssh',
        'behaviorOnSessionEnd': 'auto',
      },
    );
    final tab = app.activeTab! as TerminalTab;
    final upper = tab.focused;
    await app.split(SplitSide.bottom);
    final lower = tab.focused;
    app.focusPane(tab, upper);
    app.toggleAi();
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const ValueKey('ai-input')), 'question');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final chat = api.agentChats.single;
    expect(chat.terminalId, upper.id);

    api._terminalEvents[upper.id]!.add(
      const terminal.TermEvent(kind: 'exit', text: '连接已断开'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final terminalViews = find.byType(TerminalView);
    expect(terminalViews, findsNWidgets(2));
    expect(
      tester.getTopLeft(terminalViews.first).dy,
      lessThan(tester.getTopLeft(terminalViews.last).dy),
    );
    expect(tab.sessions, [upper, lower]);
    expect(upper.exited, isTrue);
    expect(lower.exited, isFalse);
    expect(api.closedTerminalIds, isEmpty);
    expect(find.text('连接已断开'), findsOneWidget);
    expect(find.text('重新连接 (Enter)'), findsOneWidget);

    chat.events.add(const ai.AiChatEvent(kind: 'delta', text: 'answer'));
    chat.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    await tester.pumpAndSettle();
    expect(find.text('answer'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('切换分屏焦点保留 AI 对话和目标，显式选择才改变目标', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    app.combineTabs();
    final tab = app.activeTab! as TerminalTab;
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('ai-input'));
    await tester.enterText(input, 'inspect shell');

    app.focusPane(tab, admin);
    await tester.pumpAndSettle();
    expect(app.activeSession, same(admin));
    expect(tester.widget<TextField>(input).controller!.text, 'inspect shell');
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.agentChats.single.terminalId, shell.id);
    final originalTargets =
        jsonDecode(api.agentChats.single.targetsJson!) as List;
    expect(originalTargets, [
      allOf(containsPair('id', shell.id), containsPair('default_target', true)),
      containsPair('id', admin.id),
    ]);

    app.focusPane(tab, shell);
    await tester.pump();
    app.focusPane(tab, admin);
    api.agentChats.single.events.add(
      const ai.AiChatEvent(kind: 'delta', text: 'shell result'),
    );
    api.agentChats.single.events.add(
      const ai.AiChatEvent(kind: 'done', text: ''),
    );
    await tester.pumpAndSettle();
    expect(find.text('shell result'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    final shellCheckbox = find.byKey(ValueKey('ai-target-${shell.id}'));
    final adminCheckbox = find.byKey(ValueKey('ai-target-${admin.id}'));
    expect(tester.widget<CheckboxListTile>(shellCheckbox).value, isTrue);
    expect(tester.widget<CheckboxListTile>(adminCheckbox).value, isFalse);
    await tester.tap(adminCheckbox);
    await tester.tap(shellCheckbox);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    await tester.enterText(input, 'now inspect admin');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final followUp = api.agentChats.last;
    expect(
      (jsonDecode(followUp.targetsJson!) as List).single,
      allOf(containsPair('id', admin.id), containsPair('label', admin.title)),
    );
    expect(
      jsonDecode(followUp.messages),
      contains(equals({'role': 'assistant', 'content': 'shell result'})),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('多终端目标默认选择活动终端并把所选目标传给下一次请求', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );

    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    expect(find.text('shell'), findsWidgets);
    expect(find.text('admin'), findsWidgets);
    final shellCheckbox = find.byKey(ValueKey('ai-target-${shell.id}'));
    final adminCheckbox = find.byKey(ValueKey('ai-target-${admin.id}'));
    expect(tester.widget<CheckboxListTile>(shellCheckbox).value, isTrue);
    expect(tester.widget<CheckboxListTile>(adminCheckbox).value, isFalse);
    await tester.tap(adminCheckbox);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'inspect both',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.agentChats, hasLength(1));
    expect(jsonDecode(api.agentChats.single.targetsJson!) as List, [
      allOf(containsPair('id', shell.id), containsPair('tab', 1)),
      allOf(containsPair('id', admin.id), containsPair('tab', 2)),
    ]);
    app.dispose();
  });

  testWidgets('AI 无需聚焦即可读取另一个分屏并在确认后发送原始输入', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    final tab = app.tabs.first as TerminalTab;
    final other = app.tabs.last as TerminalTab;
    expect(app.moveTabToPane(other, tab, shell, SplitSide.bottom), isTrue);
    app.focusPane(tab, shell);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'read admin',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final targets = jsonDecode(api.agentChats.single.targetsJson!) as List;
    expect(targets, [
      allOf(containsPair('id', shell.id), containsPair('pane', [0, 0, 1, 0.5])),
      allOf(
        containsPair('id', admin.id),
        containsPair('pane', [0, 0.5, 1, 0.5]),
      ),
    ]);
    _emitToolCall(
      api.agentChats.single.events,
      name: 'read_terminal_screen',
      terminalId: admin.id,
      toolArguments: {'scrollback_offset': 0},
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.screenReads, [(terminalId: admin.id, offset: 0)]);
    expect(app.activeSession, same(shell));
    expect(api.agentChats, hasLength(2));
    expect(api.agentChats.last.messages, contains('continue? [y/n]'));

    _emitToolCall(
      api.agentChats.last.events,
      name: 'send_terminal_input',
      callId: 'call_2',
      terminalId: admin.id,
      toolArguments: {'text': 'y\r', 'description': 'confirm choice'},
    );
    await tester.pumpAndSettle();
    expect(api.terminalInputs, isEmpty);
    expect(find.text('原始输入会发给目标终端当前运行的程序，每次发送都需要确认。'), findsOneWidget);
    expect(find.textContaining('上次执行这条命令失败'), findsNothing);
    expect(find.textContaining('${admin.title} · #${admin.id}'), findsWidgets);
    await tester.ensureVisible(find.text('确认发送'));
    await tester.tap(find.text('确认发送'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.terminalInputs, [(terminalId: admin.id, text: 'y\r')]);
    expect(app.activeSession, same(shell));
    final toolResult = (jsonDecode(api.agentChats.last.messages) as List).last;
    expect(jsonDecode(toolResult['content'] as String)['status'], 'sent');
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('只读命令改用原始输入时，确认卡显示同一目标的执行失败原因', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    final tab = app.tabs.first as TerminalTab;
    final other = app.tabs.last as TerminalTab;
    expect(app.moveTabToPane(other, tab, shell, SplitSide.bottom), isTrue);
    app.focusPane(tab, shell);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-mode-auto')));
    await tester.enterText(find.byKey(const ValueKey('ai-input')), '查看主机名');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    const command = 'hostname -s';
    const error = '本地 POSIX zsh shell 当前不在可确认的 shell 提示符';
    api.nextToolExecution = Completer<String>.sync();
    _emitToolCall(
      api.agentChats.last.events,
      terminalId: admin.id,
      command: command,
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions.single.command, command);
    api.nextToolExecution!.completeError(error);
    await tester.pump();

    _emitToolCall(
      api.agentChats.last.events,
      name: 'read_terminal_screen',
      callId: 'call_2',
      terminalId: admin.id,
      toolArguments: {'scrollback_offset': 0},
    );
    await tester.pump(const Duration(milliseconds: 50));
    _emitToolCall(
      api.agentChats.last.events,
      name: 'send_terminal_input',
      callId: 'call_3',
      terminalId: admin.id,
      toolArguments: {'text': '$command\r', 'description': '查看主机名'},
    );
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('ai-tool-approval'));
    expect(
      find.descendant(of: card, matching: find.text('上次执行这条命令失败。$error')),
      findsOneWidget,
    );
    expect(api.terminalInputs, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('工具确认和结果归属指定窗格，切换活动标签不改变路由', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('ai-target-${admin.id}')));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'run on admin',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    _emitToolCall(api.agentChats.single.events, terminalId: admin.id);
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('admin'), findsWidgets);
    app.selectTab(1);
    await tester.pumpAndSettle();
    expect(find.text('确认执行'), findsNothing);
    app.selectTab(0);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认执行'));
    expect(find.textContaining('admin · #${admin.id}'), findsOneWidget);
    api.nextToolExecution = Completer<String>();
    await tester.tap(find.text('确认执行'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions.single.terminalId, admin.id);
    api.nextToolExecution!.complete(
      jsonEncode({
        'terminal': 'admin',
        'terminalId': admin.id,
        'output': 'admin output',
        'exitCode': 0,
        'status': 'completed',
      }),
    );
    await tester.pump(const Duration(milliseconds: 50));
    final continuation = api.agentChats.last;
    final toolResult = (jsonDecode(continuation.messages) as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((message) => message['role'] == 'tool');
    expect(
      jsonDecode(toolResult['content'] as String),
      containsPair('terminal', 'admin'),
    );
    expect(find.textContaining('admin output'), findsNothing);
    await tester.tap(find.text('查看当前目录'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('来源终端：admin · #${admin.id}'), findsOneWidget);
    expect(find.textContaining('admin output'), findsOneWidget);
    app.dispose();
  });

  testWidgets('已关闭或重启的所选目标不能执行待确认命令', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('ai-target-${admin.id}')));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'run on admin',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events, terminalId: admin.id);
    await tester.pump(const Duration(milliseconds: 50));

    admin.restart();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认执行'));
    await tester.tap(find.text('确认执行'));
    await tester.pumpAndSettle();
    expect(api.toolExecutions, isEmpty);
    expect(find.text('所选终端已关闭或重启，请重新选择目标终端'), findsWidgets);
    app.dispose();
  });

  testWidgets('所选目标关闭后待确认命令失效', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('ai-target-${admin.id}')));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'run on admin',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events, terminalId: admin.id);
    await tester.pump(const Duration(milliseconds: 50));

    app.closeTab(app.tabs[1]);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认执行'));
    await tester.tap(find.text('确认执行'));
    await tester.pumpAndSettle();
    expect(api.toolExecutions, isEmpty);
    expect(find.text('所选终端已关闭或重启，请重新选择目标终端'), findsWidgets);
    app.dispose();
  });

  testWidgets('工具调用指向未选择的终端时不显示确认或执行', (tester) async {
    final shell = _session('shell');
    final admin = _session('admin');
    final other = _session('other');
    final app = await mountWorkspace(
      tester,
      sessions: [shell, admin, other],
      startSessions: true,
    );
    await tester.tap(find.byKey(const ValueKey('ai-targets')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('ai-target-${admin.id}')));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'run elsewhere',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events, terminalId: other.id);
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('工具请求的终端不在所选目标中'), findsOneWidget);
    expect(find.text('确认执行'), findsNothing);
    expect(api.toolExecutions, isEmpty);
    app.dispose();
  });

  testWidgets('拒绝工具调用会回传拒绝结果且绝不执行', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'show current directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events);
    await tester.pump(const Duration(milliseconds: 50));

    await tester.tap(find.text('拒绝执行'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.toolExecutions, isEmpty);
    expect(api.agentChats, hasLength(2));
    final continuedMessages =
        jsonDecode(api.agentChats.last.messages) as List<dynamic>;
    final toolResult = continuedMessages.singleWhere(
      (message) => message['role'] == 'tool',
    );
    expect(toolResult['tool_call_id'], 'call_1');
    expect(
      jsonDecode(toolResult['content'] as String),
      containsPair('status', 'denied'),
    );
    app.dispose();
  });

  testWidgets('切换标签后批准仍绑定发起时的终端 ID', (tester) async {
    final first = _session('first');
    final second = _session('second');
    final app = await mountWorkspace(
      tester,
      sessions: [first, second],
      startSessions: true,
    );
    final originalId = first.id;
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'show current directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events, terminalId: originalId);
    await tester.pump(const Duration(milliseconds: 50));

    app.selectTab(1);
    await tester.pumpAndSettle();
    expect(find.text('确认执行'), findsNothing);
    app.selectTab(0);
    await tester.pumpAndSettle();
    expect(find.text('确认执行'), findsOneWidget);
    await tester.tap(find.text('确认执行'));
    await tester.pump(const Duration(milliseconds: 50));

    expect(api.toolExecutions, [
      (terminalId: originalId, callId: 'call_1', command: 'pwd', currentShell: false),
    ]);
    expect(api.agentChats.last.terminalId, originalId);
    app.dispose();
  });

  testWidgets('重启终端后旧工具确认消失且不能执行旧命令', (tester) async {
    final session = _session('first');
    final app = await mountWorkspace(
      tester,
      sessions: [session],
      startSessions: true,
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'show current directory',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    _emitToolCall(api.agentChats.single.events);
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('确认执行'), findsOneWidget);
    final originalId = session.id;

    session.restart();
    expect(session.id, isNot(originalId));
    // Tap before the next frame rebuilds the panel to exercise the stale-card guard.
    await tester.tap(find.text('确认执行'));
    await tester.pump();

    expect(find.text('确认执行'), findsNothing);
    expect(find.text('终端已重启，请发送新消息开始对话'), findsOneWidget);
    expect(api.toolExecutions, isEmpty);
    expect(api.agentChats, hasLength(1));
    expect(api.openedTerminalIds, contains(session.id));
    app.dispose();
  });

  testWidgets('会话独立保存预设并将所选预设发送给 bridge', (tester) async {
    final first = _session('first');
    final second = _session('second');
    final app = await mountWorkspace(tester, sessions: [first, second]);

    final presetControl = find.byTooltip('对话预设');
    expect(presetControl, findsOneWidget);
    await tester.tap(presetControl);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('简洁').last);
    await tester.pump();
    final conciseMenuItem = find.ancestor(
      of: find.text('简洁').last,
      matching: find.byWidgetPredicate(
        (widget) => widget is PopupMenuItem<String>,
      ),
    );
    await tester.tap(conciseMenuItem);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'first session',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats.single.presetId, 'concise');

    app.selectTab(1);
    app.toggleAi();
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'second session',
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(api.chats.last.presetId, 'general');
    expect(api.chats.last.requestId, isNot(api.chats.first.requestId));

    for (final chat in api.chats) {
      chat.events.add(const ai.AiChatEvent(kind: 'done', text: ''));
    }
    await tester.pump(const Duration(milliseconds: 50));
    app.dispose();
  });

  testWidgets('隐藏重开和切换面板位置后仍保留草稿', (tester) async {
    final app = await mountWorkspace(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-input')),
      'keep this draft',
    );
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-input')), findsNothing);
    app.toggleAi();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-input')))
          .controller!
          .text,
      'keep this draft',
    );

    app.config['ai']['panelPosition'] = 'bottom';
    app.notifyListeners();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-input')))
          .controller!
          .text,
      'keep this draft',
    );
    expect(find.byType(Column), findsWidgets);
    app.dispose();
  });

  testWidgets('设置页保存 API Key 时密钥不进入配置 JSON', (tester) async {
    final app = AppState(
      config: {
        ..._config(service: false),
        'ai': <String, dynamic>{
          'baseUrl': '',
          'model': '',
          'panelPosition': 'right',
          'activePreset': 'custom',
          'systemPrompt': '',
          'promptPresets': [
            {'id': 'custom', 'name': '我的预设', 'prompt': 'original'},
          ],
        },
      },
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      WindowControl.channel,
      (_) async => null,
    );
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: AppTheme(
          colors: AppColors.dark,
          child: MaterialApp(
            theme: materialTheme(AppColors.dark),
            home: const Scaffold(body: AiPage()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final timeout = find.byKey(const ValueKey('ai-stream-timeout'));
    expect(tester.widget<TextField>(timeout).controller!.text, '20');
    await tester.enterText(timeout, '35');
    expect(find.text('服务默认'), findsOneWidget);
    await tester.tap(find.text('服务默认'));
    await tester.pumpAndSettle();
    expect(find.text('超高'), findsOneWidget);
    await tester.tap(find.text('超高'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-base-url')),
      'https://api.example.com/v1',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-model')),
      'test-model',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-api-key')),
      'private-test-key',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-preset-prompt')),
      'persisted preset prompt',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-system-prompt')),
      'persisted system prompt',
    );
    await tester.ensureVisible(find.text('保存'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final json = jsonEncode(app.config);
    expect(json, isNot(contains('private-test-key')));
    expect(api.apiKeys, ['private-test-key']);
    expect(api.savedConfigs, hasLength(1));
    final savedAi = (jsonDecode(api.savedConfigs.single) as Map)['ai'] as Map;
    expect(savedAi['systemPrompt'], 'persisted system prompt');
    expect(savedAi['reasoningEffort'], 'xhigh');
    expect(savedAi['streamTimeoutMinutes'], 35);
    expect(savedAi['activePreset'], 'custom');
    expect(savedAi['promptPresets'], [
      {'id': 'custom', 'name': '我的预设', 'prompt': 'persisted preset prompt'},
    ]);
    app.dispose();
  });
}
