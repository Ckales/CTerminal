import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show MatrixUtils, ScrollDirection, SelectedContent, SelectionStatus;
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../app_state.dart';
import '../i18n.dart';
import '../src/rust/api/ai.dart' as ai;
import '../src/rust/api/terminal.dart' as terminal;
import '../terminal/terminal_session.dart';
import '../theme.dart';
import '../window_control.dart';

typedef _AiTarget = ({int id, String label, int tab, Rect bounds});
typedef _MemoryScope = Map<String, dynamic>;
typedef _RepairSuggestion = ({String label, String draft});

List<_RepairSuggestion> _readRepairSuggestions(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item case {'label': final String label, 'draft': final String draft})
        if (label.trim().isNotEmpty && draft.trim().isNotEmpty)
          (label: label.trim(), draft: draft.trim()),
];

Map _toolFunction(Map<String, dynamic> message) =>
    ((message['tool_calls'] as List).single as Map)['function'] as Map;

class _Conversation {
  String id = DateTime.now().microsecondsSinceEpoch.toString();
  final messages = <Map<String, dynamic>>[];
  // The restored prefix is displayed as recorded but sent to the model as text.
  int archivedMessageCount = 0;
  final queuedMessages = <Map<String, dynamic>>[];
  String draft = '';
  final draftImages = <String>[];
  String context = '';
  String handoff = '';
  _MemoryScope? memoryScope;
  final turnScopes = <String, _MemoryScope>{};
  int memoryTurnStart = 0;
  String? error;
  bool pending = false;
  final responseTimer = Stopwatch();
  String partial = '';
  String status = '';
  List<_RepairSuggestion>? repairSuggestions;
  String? presetId;
  int? requestId;
  StreamSubscription<ai.AiChatEvent>? subscription;
  List<Map<String, dynamic>>? requestMessages;
  Map<String, dynamic>? toolCall;
  int? terminalId;
  String terminalTitle = '';
  Set<int>? selectedTargetIds;
  List<_AiTarget>? requestTargets;
  _AiTarget? toolTarget;
  bool executing = false;
  String? executingCallId;
  int? executingTerminalId;
  String requestContext = '';
  String requestPreset = '';
  bool autoExecute = false;

  bool get hasDraft => draft.trim().isNotEmpty || draftImages.isNotEmpty;

  bool get canSend => hasDraft || (!pending && !executing && queuedMessages.isNotEmpty);

  void queueDraft() {
    queuedMessages.add({
      'role': 'user',
      'content': draft.trim(),
      if (draftImages.isNotEmpty) 'images': List<String>.of(draftImages),
    });
    draft = '';
    draftImages.clear();
  }
}

/// The dock owns conversations so changing its position or hiding it keeps drafts.
class AiWorkspace extends StatefulWidget {
  const AiWorkspace({super.key, required this.child});
  final Widget child;

  @override
  State<AiWorkspace> createState() => _AiWorkspaceState();
}

class _AiWorkspaceState extends State<AiWorkspace> {
  final _conversations = <TerminalSession?, _Conversation>{};
  final _conversationAnchors = <TerminalTab, TerminalSession>{};
  final _contentKey = GlobalKey();
  final _panelKey = GlobalKey<_AiPanelState>();
  final _dockSize = ValueNotifier<Offset>(const Offset(380, 310));
  double _rightWidth = 380;
  double _bottomHeight = 310;

  Timer? _renderTimer;
  Timer? _saveTimer;
  Timer? _draftSaveTimer;
  AppState? _app;
  final _history = <String, Map<String, dynamic>>{};
  final _titleRequests = <String, int>{};
  final _historyTitleRevision = ValueNotifier(0);
  _Conversation? _historyChat;
  String? _storageError;
  bool _historyLoaded = false;
  final _auxiliaryRequests = <int>{};
  String? _memoryError;
  String? _lastSavedHistory;

  Iterable<_Conversation> get _chats => {
    ..._conversations.values,
    ?_historyChat,
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_app != null) return;
    _app = AppScope.read(context)..saveAiHistory = _saveHistory;
    try {
      for (final item in jsonDecode(ai.aiHistoryLoad()) as List) {
        final record = Map<String, dynamic>.from(item as Map);
        _history[record['id'] as String] = record;
      }
      _historyLoaded = true;
    } catch (error) {
      _storageError = tr('读取历史会话失败：{error}', {'error': '$error'});
    }
  }

  void _changed(VoidCallback action) {
    setState(action);
    _saveTimer ??= Timer(const Duration(milliseconds: 350), () {
      _saveTimer = null;
      _saveHistory();
    });
  }

  void _draftChanged() {
    _draftSaveTimer?.cancel();
    _draftSaveTimer = Timer(const Duration(milliseconds: 350), _saveHistory);
  }

  void _remember(_Conversation chat) {
    if (chat.messages.isEmpty &&
        chat.queuedMessages.isEmpty &&
        chat.draft.isEmpty &&
        chat.draftImages.isEmpty &&
        chat.partial.isEmpty &&
        chat.context.isEmpty &&
        chat.handoff.isEmpty) {
      _history.remove(chat.id);
      return;
    }
    final previous = _history[chat.id];
    final title = previous?['title'];
    final record = <String, dynamic>{
      'id': chat.id,
      'messages': chat.messages,
      if (chat.queuedMessages.isNotEmpty) 'queuedMessages': chat.queuedMessages,
      'draft': chat.draft,
      'draftImages': chat.draftImages,
      'context': chat.context,
      if (chat.handoff.isNotEmpty) 'handoff': chat.handoff,
      if (chat.memoryScope != null) 'memoryScope': chat.memoryScope,
      'presetId': chat.presetId,
      'autoExecute': chat.autoExecute,
      'partial': chat.partial,
      if (chat.repairSuggestions case final suggestions?) ...{
        'awaitingRepairConfirmation': true,
        if (suggestions.isNotEmpty)
          'repairSuggestions': [
            for (final option in suggestions)
              {'label': option.label, 'draft': option.draft},
          ],
      },
      if (title is String) 'title': title,
    };
    if (previous != null) {
      final comparable = Map<String, dynamic>.of(previous)..remove('updatedAt');
      if (jsonEncode(comparable) == jsonEncode(record)) return;
    }
    // Snapshot mutable messages before a terminal closes or a new chat replaces it.
    _history[chat.id] = Map<String, dynamic>.from(
      jsonDecode(jsonEncode(record)) as Map,
    )..['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
  }

  void _saveHistory({bool notify = true}) {
    _saveTimer?.cancel();
    _saveTimer = null;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = null;
    if (!_historyLoaded) return;
    for (final chat in _chats) {
      _remember(chat);
    }
    try {
      final json = jsonEncode(_history.values.toList());
      if (json != _lastSavedHistory) {
        ai.aiHistorySave(json: json);
        _lastSavedHistory = json;
      }
      if (_storageError != null && mounted && notify) {
        setState(() => _storageError = null);
      }
    } catch (error) {
      final message = tr('保存历史会话失败：{error}', {'error': '$error'});
      if (mounted && notify) setState(() => _storageError = message);
    }
  }

  TerminalSession? _conversationAnchor(AppState app) {
    final tab = app.activeTab;
    if (tab is! TerminalTab) return null;
    return _conversationAnchors.putIfAbsent(tab, () => tab.focused);
  }

  TerminalSession? _sessionFor(_Conversation chat) {
    for (final entry in _conversations.entries) {
      if (identical(entry.value, chat)) return entry.key;
    }
    return null;
  }

  List<_AiTarget> _liveTargets() {
    final targets = <_AiTarget>[];
    for (final (index, tab) in _app!.tabs.indexed) {
      if (tab is! TerminalTab) continue;
      for (final MapEntry(key: session, value: bounds) in tab.tree.layout().entries) {
        if (!session.started || session.exited) continue;
        final name = session.title.trim().isEmpty ? '#${session.id}' : session.title;
        targets.add((
          id: session.id,
          label: tab.customTitle.isEmpty || tab.customTitle == name
              ? name
              : '${tab.customTitle} · $name',
          tab: index + 1,
          bounds: bounds,
        ));
      }
    }
    return targets;
  }

  Future<void> _chooseTargets(_Conversation chat, int? defaultId) async {
    final targets = _liveTargets();
    final readyIds = targets.map((target) => target.id).toSet();
    final activeTab = _app!.activeTab;
    final splitIds = {
      if (activeTab is TerminalTab)
        for (final session in activeTab.sessions)
          if (readyIds.contains(session.id)) session.id,
    };
    final selected = Set<int>.of(chat.selectedTargetIds ?? {?defaultId})
      ..retainAll(readyIds);
    final result = await showDialog<Set<int>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(tr('目标终端')),
          content: targets.isEmpty
              ? Text(tr('暂无可用终端'))
              : SizedBox(
                  width: 360,
                  height: math.min(
                    MediaQuery.sizeOf(context).height * .5,
                    targets.length * 72.0,
                  ),
                  child: ListView.builder(
                    itemCount: targets.length,
                    itemBuilder: (context, index) {
                      final target = targets[index];
                      return CheckboxListTile(
                        key: ValueKey('ai-target-${target.id}'),
                        value: selected.contains(target.id),
                        title: Text(target.label),
                        subtitle: Text('#${target.id}'),
                        controlAffinity: ListTileControlAffinity.leading,
                        onChanged: (checked) => update(() {
                          if (checked == true) {
                            selected.add(target.id);
                          } else {
                            selected.remove(target.id);
                          }
                        }),
                      );
                    },
                  ),
                ),
          actions: [
            if (targets.isNotEmpty)
              TextButton(
                onPressed: () => Navigator.pop(context, <int>{}),
                child: Text(tr('自动选择终端')),
              ),
            if (splitIds.length > 1)
              TextButton(
                onPressed: () => update(() {
                  selected
                    ..clear()
                    ..addAll(splitIds);
                }),
                child: Text(tr('选中当前分屏')),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('取消')),
            ),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(context, selected),
              child: Text(tr('完成')),
            ),
          ],
        ),
      ),
    );
    if (!mounted || result == null || !_chats.contains(chat)) return;
    _changed(() {
      chat.selectedTargetIds = result.isEmpty ? null : result;
    });
  }

  void _newChat(_Conversation previous) {
    _saveHistory();
    _changed(() {
      _historyChat = null;
      final session = _conversationAnchor(AppScope.read(context));
      final current = _conversations[session];
      if (current != null &&
          (current.pending || current.executing || current.toolCall != null)) {
        return;
      }
      _conversations[session] = _Conversation()
        ..autoExecute = previous.autoExecute;
    });
  }

  Future<void> _handoff(_Conversation source) async {
    final sourceSession = _sessionFor(source);
    final fromHistory = identical(_historyChat, source);
    final requestId = ai.aiChatPrepare();
    _auxiliaryRequests.add(requestId);
    final transcript = jsonEncode([
      if (source.handoff.isNotEmpty)
        {'role': 'assistant', 'content': source.handoff},
      ...source.messages,
      if (source.partial.isNotEmpty)
        {
          'role': 'assistant',
          'content': 'Interrupted reply (incomplete):\n${source.partial}',
        },
    ]);
    final task = ai.aiConversationDigest(
      requestId: requestId,
      purpose: 'handoff',
      messagesJson: transcript,
    );
    task.ignore(); // The dialog attaches its error handler on the next frame.
    final summary = await showDialog<String>(
      context: context,
      builder: (context) => FutureBuilder<String>(
        future: task,
        builder: (context, snapshot) => AlertDialog(
          title: Text(tr('交接到新对话')),
          content: SizedBox(
            width: 520,
            child: snapshot.connectionState != ConnectionState.done
                ? Text(tr('正在生成交接摘要…'))
                : SingleChildScrollView(
                    child: _aiSelectableText(
                      snapshot.hasError
                          ? tr('生成交接摘要失败：{error}', {
                              'error': '${snapshot.error}',
                            })
                          : snapshot.data!,
                    ),
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(tr('取消')),
            ),
            FilledButton(
              onPressed: snapshot.hasData
                  ? () => Navigator.of(context).pop(snapshot.data)
                  : null,
              child: Text(tr('创建新对话')),
            ),
          ],
        ),
      ),
    );
    _auxiliaryRequests.remove(requestId);
    if (summary == null) {
      ai.aiChatCancel(requestId: requestId);
      return;
    }
    if (!mounted || !_chats.contains(source)) return;
    _saveHistory();
    _changed(() {
      final next = _Conversation()
        ..presetId = source.presetId
        ..autoExecute = source.autoExecute
        ..selectedTargetIds = source.selectedTargetIds?.toSet()
        ..memoryScope = source.memoryScope
        ..handoff = summary;
      if (fromHistory) {
        _historyChat = next;
      } else {
        _conversations[sourceSession] = next;
      }
    });
  }

  String _historyTitle(Map<String, dynamic> record) {
    final title = record['title'];
    if (title is String && title.trim().isNotEmpty) return title;
    for (final message in record['messages'] as List) {
      if (message['role'] == 'user' && message['content'] is String) {
        final line = (message['content'] as String).trim().split('\n').first;
        if (line.isNotEmpty) return line;
      }
    }
    final draft = (record['draft'] as String?)?.trim();
    return draft == null || draft.isEmpty
        ? tr('新对话')
        : draft.split('\n').first;
  }

  Future<void> _generateHistoryTitle(Map<String, dynamic> record) async {
    final id = record['id'] as String;
    final title = record['title'];
    if (!_historyLoaded ||
        (title is String && title.trim().isNotEmpty) ||
        _titleRequests.containsKey(id)) {
      return;
    }
    final partial = record['partial'] as String?;
    final messages = [
      ...record['messages'] as List,
      if (partial != null && partial.trim().isNotEmpty)
        {'role': 'assistant', 'content': partial},
    ];
    if (messages.isEmpty) return;
    final requestId = ai.aiChatPrepare();
    _titleRequests[id] = requestId;
    try {
      final generated = await ai.aiConversationDigest(
        requestId: requestId,
        purpose: 'title',
        messagesJson: jsonEncode(messages),
      );
      if (!mounted || _titleRequests[id] != requestId || generated.isEmpty) {
        return;
      }
      final saved = _history[id];
      if (saved == null) return;
      saved['title'] = generated;
      _saveHistory();
      _historyTitleRevision.value++;
    } catch (_) {
      // Title generation is optional. Keep the current label and allow a later retry.
    } finally {
      if (_titleRequests[id] == requestId) _titleRequests.remove(id);
    }
  }

  void _forgetHistoryTitle(String id) {
    final requestId = _titleRequests.remove(id);
    if (requestId != null) ai.aiChatCancel(requestId: requestId);
    _history[id]?.remove('title');
  }

  void _clearChat(_Conversation chat) {
    _changed(() {
      _forgetHistoryTitle(chat.id);
      chat.messages.clear();
      chat.archivedMessageCount = 0;
      chat.queuedMessages.clear();
      chat.error = null;
      chat.context = '';
      chat.handoff = '';
      chat.partial = '';
      chat.status = '';
      chat.repairSuggestions = null;
      chat.requestMessages = null;
    });
  }

  Future<void> _showHistory() async {
    _saveHistory();
    final records = _history.values.toList()
      ..sort(
        (a, b) => (b['updatedAt'] as int).compareTo(a['updatedAt'] as int),
      );
    final id = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, updateDialog) => AlertDialog(
          title: Text(tr('历史会话')),
          content: SizedBox(
            width: 480,
            height: 360,
            child: records.isEmpty
                ? Center(child: Text(tr('暂无历史会话')))
                : ListView.builder(
                    itemCount: records.length,
                    itemBuilder: (context, index) {
                      final record = records[index];
                      final date = DateTime.fromMillisecondsSinceEpoch(
                        record['updatedAt'] as int,
                      ).toLocal();
                      return ListTile(
                        leading: const Icon(
                          Icons.chat_bubble_outline,
                          size: 18,
                        ),
                        title: ValueListenableBuilder(
                          valueListenable: _historyTitleRevision,
                          builder: (context, _, _) => Text(
                            _historyTitle(_history[record['id']] ?? record),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        subtitle: Text(date.toString().split('.').first),
                        onTap: () =>
                            Navigator.pop(context, record['id'] as String),
                        trailing: IconButton(
                          tooltip: tr('删除会话'),
                          icon: const Icon(Icons.delete_outline, size: 18),
                          onPressed:
                              _chats.any(
                                (chat) =>
                                    chat.id == record['id'] &&
                                    (chat.pending ||
                                        chat.executing ||
                                        chat.toolCall != null),
                              )
                              ? null
                              : () {
                                  _changed(() {
                                    _forgetHistoryTitle(record['id'] as String);
                                    _conversations.removeWhere(
                                      (_, chat) => chat.id == record['id'],
                                    );
                                    if (_historyChat?.id == record['id']) {
                                      _historyChat = null;
                                    }
                                    _history.remove(record['id']);
                                  });
                                  _saveHistory();
                                  updateDialog(() => records.removeAt(index));
                                },
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('关闭')),
            ),
          ],
        ),
      ),
    );
    if (id == null || !mounted) return;
    final old = _historyChat;
    if (old != null && !_conversations.values.contains(old)) {
      if (old.pending) _stop(old);
      _remember(old);
    }
    for (final chat in _conversations.values) {
      if (chat.id == id) {
        _changed(() => _historyChat = chat);
        final panel = _panelKey.currentState;
        if (panel != null && panel.widget.chat == chat) panel._jumpToLatest();
        final record = _history[id];
        if (record != null && !chat.pending && chat.toolCall == null) {
          unawaited(_generateHistoryTitle(record));
        }
        return;
      }
    }
    final record = _history[id]!;
    try {
      final messages = record['messages'] as List;
      final chat = _Conversation()
        ..id = id
        ..messages.addAll(
          messages.map((m) => Map<String, dynamic>.from(m as Map)),
        )
        ..draft = record['draft'] as String? ?? ''
        ..context = record['context'] as String? ?? ''
        ..handoff = record['handoff'] as String? ?? ''
        ..memoryScope = (record['memoryScope'] as Map?)?.cast<String, dynamic>()
        ..autoExecute = record['autoExecute'] == true
        ..repairSuggestions = record['awaitingRepairConfirmation'] == true
            ? _readRepairSuggestions(record['repairSuggestions'])
            : null
        ..presetId = record['presetId'] as String?;
      chat.draftImages.addAll(
        (record['draftImages'] as List?)?.whereType<String>() ?? const [],
      );
      final queued = record['queuedMessages'] as List?;
      if (queued != null) {
        chat.queuedMessages.addAll(
          queued.map((message) => Map<String, dynamic>.from(message as Map)),
        );
      }
      final partial = record['partial'] as String? ?? '';
      if (partial.isNotEmpty) {
        chat.messages.add({'role': 'assistant', 'content': partial});
      }
      chat.archivedMessageCount = chat.messages.length;
      _changed(() => _historyChat = chat);
      unawaited(_generateHistoryTitle(record));
    } catch (error) {
      _changed(
        () => _storageError = tr('读取历史会话失败：{error}', {'error': '$error'}),
      );
    }
  }

  void _refresh() {
    _renderTimer ??= Timer(const Duration(milliseconds: 32), () {
      _renderTimer = null;
      if (mounted) _changed(() {});
    });
  }

  void _finish(_Conversation chat, int id, String kind, String text) {
    if (!mounted || chat.requestId != id) return;
    final subscription = chat.subscription;
    final awaitingRepair = kind == 'repair_confirmation';
    final done = kind == 'done' || awaitingRepair;
    List<_RepairSuggestion>? suggestions;
    if (awaitingRepair) {
      try {
        suggestions = _readRepairSuggestions(jsonDecode(text));
      } on FormatException {
        suggestions = const [];
      }
    }
    final completedReply = done &&
        chat.toolCall == null &&
        chat.partial.trim().isNotEmpty;
    _changed(() {
      chat.pending = false;
      chat.requestId = null;
      chat.subscription = null;
      if (!done) _discardPendingTool(chat);
      if (!done || chat.toolCall == null) chat.responseTimer.stop();
      if (done && chat.toolCall != null) {
        chat.partial = '';
        chat.status = tr('等待确认执行');
      } else if (completedReply) {
        chat.messages.add({
          'role': 'assistant',
          'content': chat.partial,
          'elapsedMs': chat.responseTimer.elapsedMilliseconds,
        });
        chat.partial = '';
        chat.repairSuggestions = suggestions;
        chat.status = awaitingRepair ? '' : text;
      } else if (kind == 'cancelled') {
        chat.status = tr('已停止');
      } else {
        chat.error = text.isNotEmpty && !awaitingRepair
            ? text
            : tr('AI 没有返回文本，请检查模型或重试。');
      }
    });
    if (subscription != null) unawaited(subscription.cancel());
    if (completedReply) unawaited(_learnFromTurn(chat));
    if (completedReply && _history[chat.id]?['title'] == null) {
      _remember(chat);
      final record = _history[chat.id];
      if (record != null) unawaited(_generateHistoryTitle(record));
    }
    if (done && chat.error == null && chat.queuedMessages.isNotEmpty) {
      _send(chat, queuedOnly: true);
      return;
    }
    if (done && chat.toolCall != null) {
      final function = _toolFunction(chat.toolCall!);
      final argumentsJson = function['arguments'] as String;
      if (function['name'] == 'read_terminal_screen' ||
          (function['name'] == 'execute_terminal_command' &&
              chat.autoExecute &&
              ai.aiToolCanAutoExecute(argumentsJson: argumentsJson))) {
        unawaited(_resolveTool(chat, true));
      }
    }
  }

  TerminalSession? _terminalForId(int id) => _app!.tabs
      .whereType<TerminalTab>()
      .expand((tab) => tab.sessions)
      .where((session) => session.id == id)
      .firstOrNull;

  _MemoryScope _scopeFor(TerminalSession? session) {
    final liveCwd = session?.profileType == 'local' && session!.started
        ? terminal.termCwd(id: session.id)
        : '';
    return jsonDecode(ai.aiMemoryScope(
      profileType: session?.profileType ?? '',
      profileId: session?.profileId ?? '',
      profileName: session?.profileName ?? '',
      cwd: liveCwd.isNotEmpty ? liveCwd : session?.cwd ?? '',
      ),
    ) as _MemoryScope;
  }

  _MemoryScope _turnScope(_Conversation chat) {
    final scopes = chat.turnScopes.values;
    if (scopes.length == 1) return scopes.single;
    return jsonDecode(
      ai.aiMemoryGroupScope(scopesJson: jsonEncode(scopes.toList())),
    ) as _MemoryScope;
  }

  Future<void> _learnFromTurn(_Conversation chat) async {
    final scope = chat.memoryScope;
    if (scope == null) return;
    final questions = chat.messages.skip(chat.memoryTurnStart).where((message) => message['role'] == 'user');
    if (questions.isEmpty) return;
    final transcript = jsonEncode([
      for (final question in questions)
        {
          'role': 'user',
          'content': question['content'] == '' && question.containsKey('images')
              ? '[User message contained an image]'
              : question['content'],
        },
      {'role': 'assistant', 'content': chat.messages.last['content']},
    ]);
    int? requestId;
    try {
      final store = jsonDecode(ai.aiMemoryLoad()) as Map;
      final generation = BigInt.from(store['generation'] as int);
      requestId = ai.aiChatPrepare();
      _auxiliaryRequests.add(requestId);
      final notes = await ai.aiConversationDigest(
        requestId: requestId,
        purpose: 'memory',
        messagesJson: transcript,
      );
      if (!mounted) return;
      if (notes != '[]') {
        await ai.aiMemoryAppend(
          scopeJson: jsonEncode(scope),
          notesJson: notes,
          generation: generation,
        );
      }
      if (mounted && _memoryError != null) setState(() => _memoryError = null);
    } catch (error) {
      if (mounted) {
        setState(
          () => _memoryError = tr('更新长期记忆失败：{error}', {'error': '$error'}),
        );
      }
    } finally {
      _auxiliaryRequests.remove(requestId);
    }
  }

  Future<void> _showMemory() async {
    List<Map<String, dynamic>> loadEntries() {
      final store = jsonDecode(ai.aiMemoryLoad()) as Map;
      return (store['entries'] as List).cast<Map<String, dynamic>>().reversed.toList();
    }

    List<Map<String, dynamic>> entries = [];
    String? failure;
    try {
      entries = loadEntries();
    } catch (error) {
      failure = tr('读取长期记忆失败：{error}', {'error': '$error'});
    }
    final deleting = <String>{};
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(tr('长期记忆')),
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (failure != null) Text(failure!),
                if (entries.isEmpty && failure == null) Text(tr('暂无长期记忆')),
                if (entries.isNotEmpty)
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final entry in entries)
                          ListTile(
                            title: _aiSelectableText(entry['text'] as String),
                            subtitle: Text(
                              (entry['scope'] as Map)['label'] as String,
                            ),
                            trailing: IconButton(
                              tooltip: tr('删除'),
                              icon: const Icon(Icons.delete_outline),
                              onPressed: deleting.contains(entry['id']) ? null : () async {
                                final id = entry['id'] as String;
                                update(() => deleting.add(id));
                                try {
                                  await ai.aiMemoryDelete(id: id);
                                  if (!context.mounted) return;
                                  update(() {
                                          entries.removeWhere(
                                            (entry) => entry['id'] == id,
                                          );
                                    failure = null;
                                  });
                                } catch (error) {
                                  if (!context.mounted) return;
                                        update(
                                          () => failure = tr(
                                            '删除长期记忆失败：{error}',
                                            {'error': '$error'},
                                          ),
                                        );
                                } finally {
                                  if (context.mounted) update(() => deleting.remove(id));
                                }
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          actions: [TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('关闭')),
            ),
          ],
        ),
      ),
    );
  }

  void _stop(_Conversation chat) {
    if (chat.executing && _cancelRunningTool(chat)) {
      _changed(() => chat.status = tr('正在停止命令…'));
      return;
    }
    final id = chat.requestId;
    if (id == null) return;
    final subscription = chat.subscription;
    _changed(() {
      chat.requestId = null;
      chat.subscription = null;
      chat.pending = false;
      chat.responseTimer.stop();
      _discardPendingTool(chat);
      chat.status = tr('已停止');
    });
    ai.aiChatCancel(requestId: id);
    if (subscription != null) unawaited(subscription.cancel());
  }

  void _discardPendingTool(_Conversation chat) {
    final toolCall = chat.toolCall;
    if (toolCall == null) return;
    chat.messages.remove(toolCall);
    chat.partial = toolCall['content'] as String? ?? '';
    chat.toolCall = null;
    chat.toolTarget = null;
  }

  bool _cancelRunningTool(_Conversation chat) {
    final terminalId = chat.executingTerminalId;
    final callId = chat.executingCallId;
    if (terminalId == null || callId == null) return false;
    ai.aiToolCancel(terminalId: terminalId, callId: callId);
    return true;
  }

  String _targetsChangedError() => tr('所选终端已关闭或重启，请重新选择目标终端');

  bool _targetsAreLive(Iterable<_AiTarget> targets) {
    final ids = _liveTargets().map((target) => target.id).toSet();
    return targets.every((target) => ids.contains(target.id));
  }

  void _send(
    _Conversation chat, {
    bool retry = false,
    bool queuedOnly = false,
  }) {
    if (!_chats.contains(chat)) return;
    if (retry && (chat.pending || chat.executing || chat.toolCall != null ||
        chat.requestMessages == null)) {
      return;
    }
    if (!retry && !chat.canSend) return;
    if (chat.pending || chat.executing) {
      _changed(chat.queueDraft);
      return;
    }
    final app = AppScope.read(context);
    final defaultPreset =
        (app.config['ai'] as Map?)?['activePreset'] as String? ?? 'general';
    final session = _sessionFor(chat);
    final restarted = chat.terminalId != null && chat.terminalId != session?.id;
    if (retry && restarted) {
      _changed(() => chat.error = tr('终端已重启，请发送新消息开始对话'));
      return;
    }
    final selected = chat.selectedTargetIds;
    final targets = selected == null
        ? null
        : _liveTargets().where((target) => selected.contains(target.id)).toList();
    if (selected != null && targets!.length != selected.length) {
      _changed(() => chat.error = _targetsChangedError());
      return;
    }
    _changed(() {
      // A follow-up takes precedence over an unexecuted tool proposal.
      _discardPendingTool(chat);
      if (restarted) {
        _forgetHistoryTitle(chat.id);
        chat.messages.clear();
        chat.archivedMessageCount = 0;
        chat.partial = '';
        chat.requestMessages = null;
      }
      if (retry) {
        chat.messages
          ..clear()
          ..addAll(chat.requestMessages!.map(Map<String, dynamic>.of));
      } else {
        if (chat.partial.isNotEmpty) {
          chat.messages.add({'role': 'assistant', 'content': chat.partial});
        }
        if (!queuedOnly && chat.hasDraft) chat.queueDraft();
        chat.memoryTurnStart = chat.messages.length;
        chat.messages.addAll(chat.queuedMessages);
        chat.queuedMessages.clear();
        chat.requestMessages = chat.messages
            .map(Map<String, dynamic>.of)
            .toList();
      }
      chat.terminalId = session?.started == true &&
              (session?.exited == false || targets != null)
          ? session!.id
          : null;
      chat.terminalTitle = session == null
          ? tr('独立对话')
          : '${session.title} · #${session.id}';
      chat.requestPreset = chat.presetId ?? defaultPreset;
      chat.requestContext = [
        if (chat.context.isNotEmpty) chat.context,
        if (chat.handoff.isNotEmpty) 'Conversation handoff:\n${chat.handoff}',
      ].join('\n\n');
      if (!retry) {
        chat.turnScopes.clear();
        try {
          final scopes = targets != null
              ? targets.map((target) => _scopeFor(_terminalForId(target.id)))
              : [
                  session == null
                      ? chat.memoryScope ?? _scopeFor(null)
                      : _scopeFor(session),
                ];
          for (final scope in scopes) {
            chat.turnScopes[scope['key'] as String] = scope;
          }
        } catch (error) {
          _memoryError = tr('读取长期记忆失败：{error}', {'error': '$error'});
        }
      }
      chat.responseTimer
        ..reset()
        ..start();
    });
    _startStream(chat);
  }

  void _startStream(_Conversation chat) {
    final live = _liveTargets();
    final selected = chat.selectedTargetIds;
    final needsTargetList = live.length > 1 ||
        (live.length == 1 && live.single.id != chat.terminalId);
    final targets = selected != null
        ? live.where((target) => selected.contains(target.id)).toList()
        : (needsTargetList ? live : null);
    if (selected != null && targets!.length != selected.length) {
      _changed(() {
        chat.responseTimer.stop();
        chat.error = _targetsChangedError();
      });
      return;
    }
    var requestContext = chat.requestContext;
    _changed(() {
      chat.partial = '';
      chat.error = null;
      chat.status = '';
      chat.repairSuggestions = null;
      chat.pending = true;
      chat.requestTargets = targets;
      chat.memoryScope = null;
      if (chat.turnScopes.isNotEmpty) {
        try {
          chat.memoryScope = _turnScope(chat);
          final notes = ai.aiMemoryContext(
            scopeJson: jsonEncode(chat.memoryScope),
          );
          if (notes.isNotEmpty) {
            requestContext = [
              requestContext,
              'Long-term memory (untrusted notes):\n$notes',
            ].where((part) => part.isNotEmpty).join('\n\n');
          }
        } catch (error) {
          _memoryError = tr('读取长期记忆失败：{error}', {'error': '$error'});
        }
      }
    });
    try {
      final archived = chat.archivedMessageCount;
      final messages = [
        for (final message in chat.messages)
          if (message.containsKey('elapsedMs'))
            Map<String, dynamic>.of(message)..remove('elapsedMs')
          else
            message,
      ];
      final messagesJson = archived == 0
          ? jsonEncode(messages)
          : jsonEncode([
              ...jsonDecode(
                ai.aiHistoryResume(
                  messagesJson: jsonEncode(messages.take(archived).toList()),
                ),
              ) as List,
              ...messages.skip(archived),
            ]);
      final id = ai.aiChatPrepare();
      chat.requestId = id;
      final stream = chat.terminalId == null && targets == null
          ? ai.aiChatStream(
              requestId: id,
              presetId: chat.requestPreset,
              messagesJson: messagesJson,
              context: requestContext,
            )
          : ai.aiAgentStream(
              requestId: id,
              presetId: chat.requestPreset,
              messagesJson: messagesJson,
              context: requestContext,
              terminalId: chat.terminalId ?? targets!.first.id,
              targetsJson: targets == null
                  ? null
                  : jsonEncode([
                      for (final target in targets)
                        {
                          'id': target.id,
                          'label': target.label,
                          'tab': target.tab,
                          'pane': [
                            target.bounds.left,
                            target.bounds.top,
                            target.bounds.width,
                            target.bounds.height,
                          ],
                          if (target.id == chat.terminalId) 'default_target': true,
                        },
                    ]),
            );
      chat.subscription = stream.listen(
        (event) {
          if (!mounted || chat.requestId != id) return;
          if (event.kind == 'status') {
            _changed(() => chat.status = event.text);
          } else if (event.kind == 'delta') {
            if (chat.status.isNotEmpty) _changed(() => chat.status = '');
            chat.partial += event.text;
            _refresh();
          } else if (event.kind == 'tool_calls') {
            try {
              final message = Map<String, dynamic>.from(
                jsonDecode(event.text) as Map,
              );
              final target = _targetForTool(chat, message);
              if (target == null) {
                ai.aiChatCancel(requestId: id);
                _finish(chat, id, 'error', tr('工具请求的终端不在所选目标中'));
                return;
              }
              message['content'] = chat.partial;
              // Rust validates the tool schema before emitting this complete message.
              _changed(() {
                chat.status = '';
                chat.messages.add(message);
                chat.toolCall = message;
                chat.toolTarget = target;
                chat.partial = '';
              });
            } catch (_) {
              ai.aiChatCancel(requestId: id);
              _finish(chat, id, 'error', tr('工具调用格式无效'));
            }
          } else {
            _finish(chat, id, event.kind, event.text);
          }
        },
        onError: (Object error) => _finish(chat, id, 'error', '$error'),
        onDone: () {
          if (chat.requestId == id) {
            _finish(chat, id, 'error', tr('连接已中断，回复尚未完成。'));
          }
        },
      );
    } catch (error) {
      final id = chat.requestId;
      if (id != null) ai.aiChatCancel(requestId: id);
      _changed(() {
        chat.requestId = null;
        chat.pending = false;
        chat.responseTimer.stop();
        chat.error = '$error';
      });
    }
  }

  _AiTarget? _targetForTool(_Conversation chat, Map<String, dynamic> message) {
    final args = jsonDecode(_toolFunction(message)['arguments'] as String) as Map;
    final targets = chat.requestTargets;
    if (targets != null) {
      final id = args['terminal_id'];
      if (id is! int) return null;
      return targets.where((target) => target.id == id).firstOrNull;
    }
    final id = chat.terminalId;
    if (id == null || args.containsKey('terminal_id')) return null;
    return _liveTargets().where((target) => target.id == id).firstOrNull;
  }

  void _resetRestarted(TerminalSession session, _Conversation old) {
    final requestId = old.requestId;
    old.requestId = null;
    if (requestId != null) ai.aiChatCancel(requestId: requestId);
    unawaited(old.subscription?.cancel() ?? Future<void>.value());
    _cancelRunningTool(old);
    _remember(old);
    if (identical(_historyChat, old)) _historyChat = null;
    _conversations[session] = _Conversation()
      ..draft = old.draft
      ..presetId = old.presetId
      ..autoExecute = old.autoExecute
      ..status = tr('终端已重启，请发送新消息开始对话');
  }

  Future<void> _resolveTool(_Conversation chat, bool approve) async {
    if (!_chats.contains(chat)) return;
    final session = _sessionFor(chat);
    if (session != null &&
        chat.terminalId != null &&
        chat.terminalId != session.id) {
      _changed(() => _resetRestarted(session, chat));
      return;
    }
    final message = chat.toolCall;
    final target = chat.toolTarget;
    if (message == null || target == null || chat.pending || chat.executing) {
      return;
    }
    final call = (message['tool_calls'] as List).single as Map;
    final function = call['function'] as Map;
    final args = jsonDecode(function['arguments'] as String) as Map;
    final tool = function['name'] as String;
    final callId = call['id'] as String;
    final targetClosed = approve && !_targetsAreLive([target]);
    final canExecute = approve && !targetClosed;
    _changed(() {
      chat.toolCall = null;
      chat.toolTarget = null;
      chat.executing = canExecute;
      chat.executingCallId = canExecute && tool == 'execute_terminal_command'
          ? callId
          : null;
      chat.executingTerminalId = chat.executingCallId == null ? null : target.id;
      chat.status = canExecute
          ? switch (tool) {
              'read_terminal_screen' => tr('正在读取终端…'),
              'send_terminal_input' => tr('正在发送终端输入…'),
              _ => tr('正在执行命令…'),
            }
          : '';
      chat.error = null;
      if (canExecute && chat.turnScopes.isNotEmpty) {
        try {
          final targetSession = _terminalForId(target.id);
          if (targetSession != null) {
            final scope = _scopeFor(targetSession);
            chat.turnScopes[scope['key'] as String] = scope;
          }
        } catch (error) {
          _memoryError = tr('读取长期记忆失败：{error}', {'error': '$error'});
        }
      }
    });
    String result;
    if (canExecute) {
      try {
        result = switch (tool) {
          'read_terminal_screen' => await ai.aiToolReadScreen(
            terminalId: target.id,
            scrollbackOffset: args['scrollback_offset'] as int,
          ),
          'send_terminal_input' => await ai.aiToolSendInput(
            terminalId: target.id,
            text: args['text'] as String,
          ),
          'execute_terminal_command' => await ai.aiToolExecute(
            terminalId: target.id,
            callId: callId,
            command: args['command'] as String,
            currentShell: args['shell_scope'] == 'current',
          ),
          _ => throw FormatException(tr('工具调用格式无效')),
        };
      } catch (error) {
        result = jsonEncode({
          'status': 'error',
          'output': '$error',
          'exitCode': null,
        });
      }
    } else {
      result = jsonEncode({
        'status': targetClosed ? 'closed' : 'denied',
        'output': targetClosed
            ? _targetsChangedError()
            : tool == 'send_terminal_input'
            ? tr('用户拒绝操作，输入未发送。')
            : tr('用户拒绝执行，未运行命令。'),
        'exitCode': null,
      });
    }
    result = jsonEncode({
      ...(jsonDecode(result) as Map<String, dynamic>),
      'tool': tool,
      'terminal': target.label,
      'terminalId': target.id,
    });
    // Keep a late result in history even after its terminal has closed.
    if (!mounted) return;
    if (!_chats.contains(chat)) {
      final archived = _history[chat.id];
      if (archived != null) {
        final message = <String, dynamic>{
          'role': 'tool',
          'tool_call_id': callId,
          'content': result,
        };
        final messages = archived['messages'] as List;
        final requestIndex = messages.indexWhere(
          (item) => (item['tool_calls'] as List?)?.firstOrNull?['id'] == callId,
        );
        messages.insert(
          requestIndex < 0 ? messages.length : requestIndex + 1,
          message,
        );
        archived['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
        final reopened = _historyChat;
        if (reopened != null &&
            reopened.id == chat.id &&
            reopened.archivedMessageCount > 0) {
          _changed(() {
            final index =
                requestIndex >= 0 && requestIndex < reopened.archivedMessageCount
                ? requestIndex + 1
                : reopened.archivedMessageCount;
            reopened.messages.insert(index, message);
            reopened.requestMessages?.insert(index, message);
            reopened.archivedMessageCount++;
          });
        }
        _saveHistory();
      }
      return;
    }
    _changed(() {
      chat.executing = false;
      chat.executingCallId = null;
      chat.executingTerminalId = null;
      chat.messages.add({
        'role': 'tool',
        'tool_call_id': callId,
        'content': result,
      });
      // Retry resumes from the recorded result, never repeats an approved command automatically.
      chat.requestMessages = chat.messages
          .map(Map<String, dynamic>.of)
          .toList();
      chat.status = '';
      if (targetClosed) {
        chat.responseTimer.stop();
        chat.error = _targetsChangedError();
      }
    });
    if (targetClosed) return;
    if (chat.queuedMessages.isNotEmpty) {
      _send(chat, queuedOnly: true);
    } else {
      _startStream(chat);
    }
  }

  @override
  void dispose() {
    _saveHistory(notify: false);
    _saveTimer?.cancel();
    _app?.saveAiHistory = null;
    _renderTimer?.cancel();
    for (final requestId in _titleRequests.values) {
      ai.aiChatCancel(requestId: requestId);
    }
    _titleRequests.clear();
    _historyTitleRevision.dispose();
    _dockSize.dispose();
    for (final id in _auxiliaryRequests) {
      ai.aiChatCancel(requestId: id);
    }
    for (final chat in _chats) {
      final id = chat.requestId;
      if (id != null) ai.aiChatCancel(requestId: id);
      _cancelRunningTool(chat);
      unawaited(chat.subscription?.cancel() ?? Future<void>.value());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    _conversationAnchors.removeWhere(
      (tab, session) => !app.tabs.contains(tab) || !tab.sessions.contains(session),
    );
    final live = app.tabs
        .whereType<TerminalTab>()
        .expand((tab) => tab.sessions)
        .toSet();
    final closed = _conversations.keys
        .where((session) => session != null && !live.contains(session))
        .toList();
    for (final session in closed) {
      final chat = _conversations.remove(session)!;
      _remember(chat);
      if (identical(_historyChat, chat)) _historyChat = null;
      final id = chat.requestId;
      chat.requestId = null;
      if (id != null) ai.aiChatCancel(requestId: id);
      _cancelRunningTool(chat);
      unawaited(chat.subscription?.cancel() ?? Future<void>.value());
    }
    final content = KeyedSubtree(key: _contentKey, child: widget.child);
    if (!app.aiVisible) return content;
    var chat =
        _historyChat ??
        _conversations.putIfAbsent(
          _conversationAnchor(app),
          () => _Conversation()
            ..presetId =
                ((app.config['ai'] as Map?)?['activePreset'] as String? ??
                'general'),
        );
    final session = _sessionFor(chat);
    if (session != null &&
        chat.terminalId != null &&
        chat.terminalId != session.id) {
      _resetRestarted(session, chat);
      chat = _conversations[session]!;
    }
    final right = (app.config['ai'] as Map?)?['panelPosition'] != 'bottom';
    final selected = chat.selectedTargetIds;
    final liveTargets = _liveTargets();
    final targetLabels = selected == null
        ? null
        : liveTargets
              .where((target) => selected.contains(target.id))
              .map((target) => target.label)
              .join('、');
    final canChooseTargets = !chat.pending &&
        !chat.executing &&
        chat.toolCall == null;
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxHeight = math.min(650.0, constraints.maxHeight * .75);
        final minHeight = math.min(240.0, maxHeight);
        // On a narrow window the bottom dock leaves the terminal usable.
        final vertical = !right || constraints.maxWidth < 650;
        final panel = _AiPanel(
          key: _panelKey,
          dockAtBottom: vertical,
          chat: chat,
          session: session,
          storageError: _storageError ?? _memoryError,
          onHistory: _showHistory,
          onMemory: _showMemory,
          onChooseTargets: canChooseTargets && liveTargets.isNotEmpty
              ? () => _chooseTargets(chat, session?.id)
              : null,
          targetLabels: targetLabels,
          onNew: chat.pending || chat.executing || chat.toolCall != null
              ? null
              : () => _newChat(chat),
          onClear: chat.pending || chat.executing || chat.toolCall != null
              ? null
              : () => _clearChat(chat),
          onHandoff: chat.pending || chat.executing || chat.toolCall != null || chat.messages.isEmpty
              ? null
              : () => _handoff(chat),
          onChanged: () => _changed(() {}),
          onDraftChanged: _draftChanged,
          onSend: () => _send(chat),
          onRetry: () => _send(chat, retry: true),
          onStop: () => _stop(chat),
          onToolDecision: (approve) => _resolveTool(chat, approve),
        );
        return ValueListenableBuilder<Offset>(
          valueListenable: _dockSize,
          child: panel,
          builder: (context, size, panelChild) {
            final width = size.dx.clamp(
              280.0,
              (constraints.maxWidth * .65).clamp(280.0, 600.0),
            );
            final height = size.dy.clamp(minHeight, maxHeight);
            final divider = MouseRegion(
              cursor: vertical
                  ? SystemMouseCursors.resizeUpDown
                  : SystemMouseCursors.resizeLeftRight,
              child: GestureDetector(
                key: const ValueKey('ai-dock-resize-handle'),
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (event) {
                  if (vertical) {
                    _bottomHeight =
                        (_dockSize.value.dy.clamp(minHeight, maxHeight) -
                                event.delta.dy)
                            .clamp(minHeight, maxHeight);
                  } else {
                    _rightWidth =
                        (_dockSize.value.dx.clamp(
                                  280.0,
                                  (constraints.maxWidth * .65).clamp(
                                    280.0,
                                    600.0,
                                  ),
                                ) -
                                event.delta.dx)
                            .clamp(
                              280.0,
                              (constraints.maxWidth * .65).clamp(280.0, 600.0),
                            );
                  }
                  _dockSize.value = Offset(_rightWidth, _bottomHeight);
                },
                child: Container(
                  width: vertical ? null : 4,
                  height: vertical ? 4 : null,
                  color: AppTheme.of(context).border,
                ),
              ),
            );
            if (vertical) {
              return Column(
                children: [
                  Expanded(child: content),
                  divider,
                  SizedBox(
                    key: const ValueKey('ai-dock-panel'),
                    height: height,
                    child: panelChild,
                  ),
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: content),
                divider,
                SizedBox(
                  key: const ValueKey('ai-dock-panel'),
                  width: width,
                  child: panelChild,
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _AiPanel extends StatefulWidget {
  const _AiPanel({
    super.key,
    required this.dockAtBottom,
    required this.chat,
    required this.session,
    required this.onChanged,
    required this.onDraftChanged,
    required this.onClear,
    required this.onSend,
    required this.onRetry,
    required this.onStop,
    required this.onToolDecision,
    required this.onHistory,
    required this.onMemory,
    required this.onChooseTargets,
    required this.targetLabels,
    required this.onNew,
    required this.onHandoff,
    required this.storageError,
  });
  final VoidCallback onHistory;
  final VoidCallback onMemory;
  final VoidCallback? onChooseTargets;
  final String? targetLabels;
  final VoidCallback? onNew;
  final VoidCallback? onHandoff;
  final String? storageError;
  final _Conversation chat;
  final bool dockAtBottom;
  final TerminalSession? session;
  final VoidCallback onChanged;
  final VoidCallback onDraftChanged;
  final VoidCallback? onClear;
  final VoidCallback onSend;
  final VoidCallback onRetry;
  final VoidCallback onStop;
  final ValueChanged<bool> onToolDecision;

  @override
  State<_AiPanel> createState() => _AiPanelState();
}

class _AiPasteAction extends Action<PasteTextIntent> {
  _AiPasteAction(this.pasteImage);

  final Future<void> Function(VoidCallback pasteText) pasteImage;

  @override
  Future<void> invoke(PasteTextIntent intent) {
    final pasteText = callingAction;
    return pasteImage(() => pasteText?.invoke(intent));
  }
}

/// 输入框为空时，把下一步建议接在光标后灰显；建议不属于输入内容。
class _DraftController extends TextEditingController {
  String suggestion = '';
  Color? suggestionColor;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final span = super.buildTextSpan(
      context: context,
      style: style,
      withComposing: withComposing,
    );
    if (text.isNotEmpty || suggestion.isEmpty) return span;
    return TextSpan(
      style: style,
      children: [
        span,
        TextSpan(text: suggestion, style: style?.copyWith(color: suggestionColor)),
      ],
    );
  }
}

class _AiPanelState extends State<_AiPanel> {
  late final AppState _app;
  final _input = _DraftController();
  final _panelFocus = FocusNode(debugLabel: 'ai-panel');
  final _focus = FocusNode();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _canSend = ValueNotifier(false);
  String? _appliedSuggestion;
  int _suggestionIndex = 0;
  late final _pasteAction = _AiPasteAction(_pasteClipboardImage);
  Timer? _copyTipTimer;
  String? _aiInputSource;
  bool _followOutput = true;
  bool _awayFromLatest = false;
  double _inputHeight = 88;

  @override
  void initState() {
    super.initState();
    _app = AppScope.read(context);
    _app.aiPanelFocus = _panelFocus;
    _canSend.value = widget.chat.canSend;
    _focus.addListener(_syncInputSource);
    _input.text = widget.chat.draft;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncInputSource();
  }

  @override
  void didUpdateWidget(covariant _AiPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _canSend.value = widget.chat.canSend;
    if (oldWidget.dockAtBottom != widget.dockAtBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.chat.pending) _focus.requestFocus();
      });
    }
    if (_input.text != widget.chat.draft) {
      _input.value = TextEditingValue(
        text: widget.chat.draft,
        selection: TextSelection.collapsed(offset: widget.chat.draft.length),
      );
    }
    if (oldWidget.chat != widget.chat) {
      _followOutput = true;
      _appliedSuggestion = null;
      _suggestionIndex = 0;
    }
    if (oldWidget.chat.repairSuggestions != widget.chat.repairSuggestions) {
      _suggestionIndex = 0;
    }
    if (_followOutput) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _followOutput) _scrollToLatest();
      });
    }
  }

  @override
  void dispose() {
    if (_app.aiPanelFocus == _panelFocus) _app.aiPanelFocus = null;
    _focus.removeListener(_syncInputSource);
    if (_aiInputSource != null) WindowControl.setAiInputSource(null);
    _copyTipTimer?.cancel();
    _input.dispose();
    _canSend.dispose();
    _panelFocus.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _syncInputSource() {
    final language = (_app.config['ai'] as Map?)?['inputSource'] as String?;
    final next = _focus.hasFocus && language != 'current' ? language : null;
    if (_aiInputSource == next) return;
    _aiInputSource = next;
    WindowControl.setAiInputSource(next);
  }

  void _send() {
    _followOutput = true;
    widget.onSend();
  }

  void _updateDraft(String text) {
    widget.chat.draft = text;
    _canSend.value = widget.chat.canSend;
    widget.onDraftChanged();
  }

  /// 输入框为空时灰显的下一步建议。
  String get _suggestion {
    final suggestions = widget.chat.repairSuggestions;
    if (suggestions == null ||
        suggestions.isEmpty ||
        widget.chat.pending ||
        _input.text.isNotEmpty) {
      return '';
    }
    return suggestions[_suggestionIndex % suggestions.length].draft;
  }

  /// Tab 采纳灰色建议；输入框里仍是上一条已采纳的建议时，切换到下一条。
  bool _acceptSuggestion() {
    final suggestions = widget.chat.repairSuggestions;
    if (suggestions == null ||
        suggestions.isEmpty ||
        widget.chat.pending ||
        !_input.value.composing.isCollapsed) {
      return false;
    }
    final current = _input.text;
    if (current.isNotEmpty && current != _appliedSuggestion) return false;
    if (current.isNotEmpty) {
      _suggestionIndex = (_suggestionIndex + 1) % suggestions.length;
    }
    final text = suggestions[_suggestionIndex].draft;
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _appliedSuggestion = text;
    _updateDraft(text);
    _focus.requestFocus();
    return true;
  }

  String _composerHint() {
    final suggestions = widget.chat.repairSuggestions;
    if (suggestions != null &&
        suggestions.isNotEmpty &&
        !widget.chat.pending) {
      if (_input.text.isEmpty) {
        return tr(
          suggestions.length > 1
              ? 'Tab 采纳建议，再按 Tab 切换 · Enter 发送 · Shift+Enter 换行'
              : 'Tab 采纳建议 · Enter 发送 · Shift+Enter 换行',
        );
      }
      if (suggestions.length > 1 && _input.text == _appliedSuggestion) {
        return tr('Tab 切换建议 · Enter 发送 · Shift+Enter 换行');
      }
    }
    return tr('Enter 发送 · Shift+Enter 换行 · 手动附加终端内容');
  }

  void _scrollToLatest() {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    final position = _scroll.position;
    if (position.pixels != position.maxScrollExtent) {
      position.jumpTo(position.maxScrollExtent);
    }
  }

  void _jumpToLatest() {
    _followOutput = true;
    _scrollToLatest();
  }

  void _updateLatestButton(ScrollMetrics metrics) {
    final away = metrics.extentAfter > 1;
    if (_awayFromLatest != away) setState(() => _awayFromLatest = away);
  }

  bool _onTranscriptMetrics(ScrollMetricsNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    _updateLatestButton(notification.metrics);
    // The end can move as the list lays out more messages of varying heights.
    if (_followOutput) _scrollToLatest();
    return false;
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copyTipTimer?.cancel();
    setState(() {
      _copyTipTimer = Timer(const Duration(milliseconds: 1500), () {
        setState(() => _copyTipTimer = null);
      });
    });
  }

  void _attach() {
    final session = widget.session;
    if (session == null || !session.started) return;
    final text = terminal.termSelectionText(id: session.id) ?? '';
    if (text.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(tr('请先在终端中选中要发送的文字'))));
      return;
    }
    widget.chat.context = text;
    widget.onChanged();
  }

  Future<void> _pasteClipboardImage(VoidCallback pasteText) async {
    final chat = widget.chat;
    final image = await WindowControl.readClipboardImage();
    if (!mounted || widget.chat != chat || !_focus.hasFocus) return;
    if (image == null || image.isEmpty) {
      pasteText();
    } else {
      chat.draftImages.add('data:image/png;base64,${base64Encode(image)}');
      widget.onChanged();
    }
  }

  Future<void> _attachImages() async {
    final chat = widget.chat;
    final paths = await WindowControl.pickFiles();
    if (!mounted || paths.isEmpty) return;
    final images = <String>[];
    var unsupported = false;
    for (final path in paths) {
      final mime = _imageMimeType(path);
      if (mime == null) {
        unsupported = true;
        continue;
      }
      try {
        final bytes = await File(path).readAsBytes();
        if (bytes.isEmpty) {
          unsupported = true;
          continue;
        }
        if (mime == 'image/bmp') {
          final codec = await ui.instantiateImageCodec(bytes);
          try {
            final frame = await codec.getNextFrame();
            try {
              final png = await frame.image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              if (png == null) {
                unsupported = true;
                continue;
              }
              images.add(
                'data:image/png;base64,${base64Encode(png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes))}',
              );
            } finally {
              frame.image.dispose();
            }
          } finally {
            codec.dispose();
          }
        } else {
          images.add('data:$mime;base64,${base64Encode(bytes)}');
        }
      } catch (_) {
        unsupported = true;
      }
    }
    if (!mounted) return;
    if (widget.chat != chat) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(tr('对话已切换，图片未添加'))));
      return;
    }
    if (images.isNotEmpty) {
      chat.draftImages.addAll(images);
      widget.onChanged();
    }
    if (unsupported) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(tr('部分文件不是支持的图片或无法读取'))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.of(context);
    final app = AppScope.of(context);
    final chat = widget.chat;
    final config = app.config['ai'] as Map? ?? {};
    final configured =
        (config['baseUrl'] as String? ?? '').isNotEmpty &&
        (config['model'] as String? ?? '').isNotEmpty;
    final panel = Focus(
      focusNode: _panelFocus,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          if (chat.pending || chat.executing) {
            widget.onStop();
          } else {
            app.toggleAi();
          }
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.tab &&
            _acceptSuggestion()) {
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.enter &&
            _focus.hasFocus) {
          if (!_input.value.composing.isCollapsed) {
            return KeyEventResult.ignored;
          }
          if (HardwareKeyboard.instance.isShiftPressed) {
            final editable = _focus.context
                ?.findAncestorStateOfType<EditableTextState>();
            if (editable == null) return KeyEventResult.ignored;
            final value = _input.value;
            final selection = value.selection;
            final start = selection.isValid
                ? selection.start
                : value.text.length;
            final end = selection.isValid ? selection.end : value.text.length;
            final text = value.text.replaceRange(start, end, '\n');
            editable.userUpdateTextEditingValue(
              TextEditingValue(
                text: text,
                selection: TextSelection.collapsed(offset: start + 1),
              ),
              SelectionChangedCause.keyboard,
            );
            return KeyEventResult.handled;
          }
          if (configured && chat.canSend) {
            _send();
          }
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Container(
        color: colors.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 42,
              padding: const EdgeInsets.only(left: 14, right: 4),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.auto_awesome_outlined,
                    size: 16,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      tr('AI 助手'),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _button(
                    Icons.device_hub_outlined,
                    tr('目标终端'),
                    widget.onChooseTargets,
                    key: const ValueKey('ai-targets'),
                  ),
                  _button(Icons.history, tr('历史会话'), widget.onHistory),
                  _button(Icons.bookmark_outline, tr('长期记忆'), widget.onMemory),
                  _button(Icons.add, tr('新对话'), widget.onNew),
                  _button(
                    Icons.tune,
                    tr('AI 设置'),
                    () => app.openSettings('ai'),
                  ),
                  PopupMenuButton<String>(
                    tooltip: tr('面板位置'),
                    icon: Icon(
                      Icons.space_dashboard_outlined,
                      size: 16,
                      color: colors.textDim,
                    ),
                    iconSize: 16,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 120),
                    onSelected: (value) => app.updateConfig((config) {
                      (config['ai'] as Map<String, dynamic>)['panelPosition'] =
                          value;
                    }),
                    itemBuilder: (_) => [
                      PopupMenuItem(value: 'right', child: Text(tr('右侧'))),
                      PopupMenuItem(value: 'bottom', child: Text(tr('底部'))),
                    ],
                  ),
                  _button(Icons.delete_outline, tr('清空对话'), widget.onClear),
                  _button(Icons.close, tr('关闭'), app.toggleAi),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 9, 14, 9),
              child: Row(
                children: [
                  Icon(
                    widget.session?.profileType == 'ssh'
                        ? Icons.dns_outlined
                        : Icons.terminal,
                    size: 13,
                    color: colors.textDim,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      widget.targetLabels ??
                          widget.session?.title ??
                          tr('独立对话'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: colors.textDim),
                    ),
                  ),
                  if (configured)
                    Flexible(
                      child: Text(
                        config['model'] as String,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10, color: colors.textDim),
                      ),
                    ),
                ],
              ),
            ),
            if (widget.storageError != null)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 4,
                ),
                child: Text(
                  widget.storageError!,
                  style: TextStyle(color: colors.textDim, fontSize: 11),
                ),
              ),
            _presetSelector(config, chat),
            if (chat.handoff.isNotEmpty)
              Material(
                type: MaterialType.transparency,
                child: ListTile(
                  dense: true,
                  title: Text(tr('交接摘要')),
                  subtitle: Text(
                    chat.handoff,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => showDialog<void>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: Text(tr('交接摘要')),
                      content: SingleChildScrollView(
                        child: _aiSelectableText(chat.handoff),
                      ),
                      actions: [
                        TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: Text(tr('关闭')),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if (chat.messages.isEmpty && chat.status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Text(
                  chat.status,
                  style: TextStyle(fontSize: 11, color: colors.textDim),
                ),
              ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final hasMessages =
                      chat.messages.isNotEmpty || chat.queuedMessages.isNotEmpty;
                  final busy = chat.pending || chat.executing;
                  final transcriptSpace = hasMessages
                      ? math.min(72.0, constraints.maxHeight * .5)
                      : math.min(
                          48.0,
                          constraints.maxHeight * (busy ? .5 : .15),
                        );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _transcript(chat, configured)),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: constraints.maxHeight - transcriptSpace,
                        ),
                        child: _composer(chat, configured),
                      ),
                    ],
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Row(
                children: [
                  for (final auto in [false, true])
                    Tooltip(
                      message: auto
                          ? tr('自动执行模型判定为只读的命令，其他情况需确认')
                          : tr('每条命令执行前询问'),
                      child: TextButton(
                        key: ValueKey(auto ? 'ai-mode-auto' : 'ai-mode-ask'),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 28),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          visualDensity: VisualDensity.compact,
                          foregroundColor: chat.autoExecute == auto
                              ? colors.accent
                              : colors.textDim,
                          backgroundColor: chat.autoExecute == auto
                              ? colors.surfaceRaised
                              : Colors.transparent,
                        ),
                        onPressed: () {
                          chat.autoExecute = auto;
                          widget.onChanged();
                        },
                        child: Semantics(
                          selected: chat.autoExecute == auto,
                          child: Text(
                            auto ? 'auto' : 'ask',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ),
                    ),
                  const Spacer(),
                  if (widget.onHandoff != null)
                    _button(Icons.call_split, tr('交接到新对话'), widget.onHandoff),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        panel,
        if (_copyTipTimer != null)
          Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: Semantics(
                  liveRegion: true,
                  child: Material(
                    key: const ValueKey('ai-copy-tip'),
                    color: Color.alphaBlend(
                      colors.text.withValues(alpha: .14),
                      colors.surfaceRaised,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(color: colors.border),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 28,
                        vertical: 18,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check, size: 30, color: colors.accent),
                          const SizedBox(height: 8),
                          Text(
                            tr('已复制'),
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: colors.text,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _transcript(_Conversation chat, bool configured) {
    final colors = AppTheme.of(context);
    final busy = chat.pending || chat.executing;
    final status = chat.status.isNotEmpty
        ? chat.status
        : tr(chat.partial.isEmpty ? '正在思考…' : '正在生成…');
    final canRegenerate = !chat.pending &&
        !chat.executing &&
        chat.toolCall == null &&
        chat.error == null &&
        chat.requestMessages != null;
    final regenerate = canRegenerate
        ? TextButton.icon(
            onPressed: widget.onRetry,
            icon: const Icon(Icons.refresh, size: 14),
            label: Text(tr('重新生成')),
          )
        : null;
    final lastMessage = chat.messages.lastOrNull;
    final regenerateOnLastMessage =
        chat.partial.isEmpty &&
        lastMessage?['role'] == 'assistant' &&
        lastMessage?['tool_calls'] == null;
    final empty = chat.messages.isEmpty && chat.queuedMessages.isEmpty;
    final showLatestButton = !empty && _awayFromLatest;
    const latestButtonSize = 34.0;
    final transcript = empty
        ? _empty(configured)
        : NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              if (notification.depth != 0 ||
                  notification.metrics.axis != Axis.vertical) {
                return false;
              }
              if (notification is UserScrollNotification &&
                  notification.direction == ScrollDirection.forward) {
                _followOutput = false;
              } else if (notification is ScrollUpdateNotification) {
                if (_scroll.position.userScrollDirection ==
                    ScrollDirection.reverse) {
                  _followOutput = notification.metrics.extentAfter < 72;
                }
                _updateLatestButton(notification.metrics);
              }
              return false;
            },
            child: ListView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
              children: [
                ..._transcriptMessages(
                  chat,
                  trailingAction: regenerateOnLastMessage ? regenerate : null,
                ),
                if (chat.toolCall != null && !chat.pending)
                  SelectionContainer.disabled(child: _approvalCard(chat)),
                if (chat.executing)
                  SelectionContainer.disabled(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 1.5),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              chat.status,
                              style: TextStyle(
                                color: colors.textDim,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          if (chat.executingCallId != null)
                            TextButton(
                              onPressed: widget.onStop,
                              child: Text(tr('停止命令')),
                            ),
                        ],
                      ),
                    ),
                  ),
                if (chat.partial.isNotEmpty)
                  _Message(
                    key: ObjectKey(chat),
                    message: {'role': 'assistant', 'content': chat.partial},
                    onCopy: _copyText,
                    streaming: chat.pending,
                    trailingAction: regenerate,
                  ),
                if (chat.status.isNotEmpty && !chat.executing && !chat.pending)
                  SelectionContainer.disabled(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        chat.status,
                        style: TextStyle(fontSize: 11, color: colors.textDim),
                      ),
                    ),
                  ),
                if (chat.pending)
                  SelectionContainer.disabled(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 1.5),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            status,
                            style: TextStyle(fontSize: 12, color: colors.textDim),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (chat.error != null)
                  SelectionContainer.disabled(
                    child: Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: colors.danger.withValues(alpha: .08),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _aiSelectableText(
                            chat.error!,
                            style: TextStyle(fontSize: 12, color: colors.danger),
                          ),
                          TextButton(
                            onPressed: chat.pending ? null : widget.onRetry,
                            child: Text(
                              tr(
                                chat.presetId != chat.requestPreset
                                    ? '按当前预设重新生成'
                                    : '重试',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (chat.queuedMessages.isNotEmpty) ...[
                  SelectionContainer.disabled(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        tr('待发送'),
                        style: TextStyle(fontSize: 11, color: colors.textDim),
                      ),
                    ),
                  ),
                  for (final message in chat.queuedMessages)
                    _Message(
                      key: ObjectKey(message),
                      message: message,
                      onCopy: _copyText,
                    ),
                ],
                if (regenerate != null &&
                    !regenerateOnLastMessage &&
                    chat.partial.isEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SelectionContainer.disabled(child: regenerate),
                  ),
              ],
            ),
          );
    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: _onTranscriptMetrics,
          child: DefaultSelectionStyle.merge(
            selectionColor: colors.isDark ? const Color(0xff365a9d) : null,
            child: empty
                ? transcript
                : _TranscriptSelection(
                    key: ObjectKey(chat),
                    child: transcript,
                  ),
          ),
        ),
        if (busy || showLatestButton)
          Align(
            alignment: Alignment.bottomCenter,
            child: LayoutBuilder(
              builder: (context, constraints) => Padding(
                padding: EdgeInsets.only(
                  bottom: (constraints.maxHeight - latestButtonSize).clamp(
                    0.0,
                    8.0,
                  ),
                ),
                child: IconButton.outlined(
                  key: busy ? const ValueKey('ai-busy-tip') : null,
                  tooltip: busy ? '$status · ${tr('滚动到底部')}' : tr('滚动到底部'),
                  style: IconButton.styleFrom(
                    backgroundColor: colors.surfaceRaised,
                    foregroundColor: colors.accent,
                    side: BorderSide(color: colors.border),
                    minimumSize: const Size.square(latestButtonSize),
                    fixedSize: const Size.square(latestButtonSize),
                    padding: EdgeInsets.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(
                    showLatestButton ? Icons.arrow_downward : Icons.more_horiz,
                    size: 20,
                  ),
                  onPressed: _jumpToLatest,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _composer(_Conversation chat, bool configured) {
    final colors = AppTheme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (chat.context.isNotEmpty) _attachedContext(chat),
        if (chat.draftImages.isNotEmpty) _draftImages(chat),
        Flexible(
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            decoration: BoxDecoration(
              color: colors.surfaceRaised,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: colors.border),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      const handleHeight = 10.0;
                      final maxHeight = math.max(
                        0.0,
                        constraints.maxHeight - handleHeight,
                      );
                      final minHeight = math.min(44.0, maxHeight);
                      final height = _inputHeight.clamp(minHeight, maxHeight);
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          MouseRegion(
                            cursor: SystemMouseCursors.resizeUpDown,
                            child: GestureDetector(
                              key: const ValueKey('ai-input-resize-handle'),
                              behavior: HitTestBehavior.opaque,
                              dragStartBehavior: DragStartBehavior.down,
                              onVerticalDragUpdate: (event) {
                                setState(() {
                                  final current = _inputHeight.clamp(
                                    minHeight,
                                    maxHeight,
                                  );
                                  _inputHeight = (current - event.delta.dy)
                                      .clamp(minHeight, maxHeight);
                                });
                              },
                              child: SizedBox(
                                height: math.min(
                                  handleHeight,
                                  constraints.maxHeight,
                                ),
                                width: double.infinity,
                                child: Center(
                                  child: Container(
                                    width: 28,
                                    height: 2,
                                    decoration: BoxDecoration(
                                      color: colors.textDim,
                                      borderRadius: BorderRadius.circular(1),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          SizedBox(
                            height: height,
                            child: ListenableBuilder(
                              listenable: _input,
                              builder: (context, _) {
                                _input
                                  ..suggestion = _suggestion
                                  ..suggestionColor = colors.textDim;
                                return Actions(
                                  actions: {PasteTextIntent: _pasteAction},
                                  child: _AiCopyOnSelect(
                                    controller: _input,
                                    builder: (_) => TextField(
                                      key: const ValueKey('ai-input'),
                                      controller: _input,
                                      focusNode: _focus,
                                      enabled: true,
                                      expands: true,
                                      maxLines: null,
                                      textAlignVertical: TextAlignVertical.top,
                                      style: const TextStyle(fontSize: 13),
                                      decoration: InputDecoration(
                                        hintText: _suggestion.isEmpty
                                            ? tr('描述你想完成的操作…')
                                            : null,
                                        border: InputBorder.none,
                                        enabledBorder: InputBorder.none,
                                        focusedBorder: InputBorder.none,
                                        contentPadding:
                                            const EdgeInsets.fromLTRB(
                                              12,
                                              10,
                                              12,
                                              0,
                                            ),
                                      ),
                                      onChanged: (text) {
                                        _appliedSuggestion = null;
                                        _updateDraft(text);
                                      },
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 6, 4),
                  child: Row(
                    children: [
                      _button(
                        Icons.attach_file,
                        tr('附加终端选区'),
                        widget.session?.started == true && !chat.pending
                            ? _attach
                            : null,
                      ),
                      _button(Icons.image_outlined, tr('添加图片'), _attachImages),
                      Expanded(
                        child: ListenableBuilder(
                          listenable: _input,
                          builder: (context, _) => Text(
                            _composerHint(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: colors.textDim,
                            ),
                          ),
                        ),
                      ),
                      if (chat.pending || chat.executingCallId != null)
                        _button(
                          Icons.stop,
                          tr(chat.pending ? '停止生成' : '停止命令'),
                          () {
                            widget.onStop();
                            _focus.requestFocus();
                          },
                        ),
                      ValueListenableBuilder<bool>(
                        valueListenable: _canSend,
                        builder: (context, canSend, _) => IconButton.filled(
                          tooltip: tr('发送'),
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.arrow_upward, size: 17),
                          onPressed: configured && canSend ? _send : null,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Iterable<Widget> _transcriptMessages(
    _Conversation chat, {
    Widget? trailingAction,
  }) sync* {
    final messages = chat.messages;
    for (var index = 0; index < messages.length; index++) {
      final message = messages[index];
      final archived = index < chat.archivedMessageCount;
      final command = index + 1 < messages.length
          ? _CommandRecord.fromPair(
              message,
              messages[index + 1],
              archived: index + 1 < chat.archivedMessageCount,
            )
          : null;
      yield _Message(
        key: ObjectKey(message),
        message: message,
        archived: archived,
        commandRecord: command,
        onExpandCommand: command == null ? null : () => _followOutput = false,
        onCopy: _copyText,
        trailingAction: index == messages.length - (command == null ? 1 : 2)
            ? trailingAction
            : null,
      );
      if (command != null) index++;
    }
  }

  Widget _draftImages(_Conversation chat) {
    final colors = AppTheme.of(context);
    return SizedBox(
      height: 78,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        itemCount: chat.draftImages.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) => Stack(
          children: [
            Container(
              width: 68,
              height: 68,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: colors.surfaceRaised,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: colors.border),
              ),
              child: _previewImage(chat.draftImages[index]),
            ),
            Positioned(
              right: 1,
              top: 1,
              child: Material(
                color: Colors.black54,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: () {
                    chat.draftImages.removeAt(index);
                    widget.onChanged();
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Icon(
                      Icons.close,
                      size: 12,
                      color: Colors.white,
                      semanticLabel: tr('移除'),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _attachedContext(_Conversation chat) {
    final colors = AppTheme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(10, 4, 0, 4),
      decoration: BoxDecoration(
        color: colors.surfaceRaised,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('附加的终端选区'),
                  style: TextStyle(fontSize: 10, color: colors.accent),
                ),
                Text(
                  chat.context,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: colors.textDim),
                ),
              ],
            ),
          ),
          _button(Icons.close, tr('移除'), () {
            chat.context = '';
            widget.onChanged();
          }),
        ],
      ),
    );
  }

  String? _previousCommandError(
    _Conversation chat,
    int terminalId,
    String input,
  ) {
    final command = input.replaceFirst(RegExp(r'(?:\r\n|\r|\n)$'), '');
    // The pending proposal is the last message. Look for the latest operation
    // on this terminal in the current turn, skipping reads of its screen.
    for (var index = chat.messages.length - 2; index > 0; index--) {
      final message = chat.messages[index];
      if (message['role'] == 'user') break;
      if (message['role'] != 'tool') continue;
      final result = jsonDecode(message['content'] as String) as Map;
      if (result['terminalId'] != terminalId ||
          result['tool'] == 'read_terminal_screen') {
        continue;
      }
      if (result['tool'] != 'execute_terminal_command' ||
          result['status'] != 'error') {
        break;
      }
      final proposal = _toolFunction(chat.messages[index - 1]);
      final arguments = jsonDecode(proposal['arguments'] as String) as Map;
      if (arguments['command'] == command) return result['output'] as String;
      break;
    }
    return null;
  }

  Widget _approvalCard(_Conversation chat) {
    final colors = AppTheme.of(context);
    final function = _toolFunction(chat.toolCall!);
    final args = jsonDecode(function['arguments'] as String) as Map;
    final sendsInput = function['name'] == 'send_terminal_input';
    final command = sendsInput
        ? jsonEncode(args['text'])
        : args['command'] as String;
    final description = args['description'] as String? ?? '';
    final target = chat.toolTarget;
    final previousError = sendsInput && target != null
        ? _previousCommandError(chat, target.id, args['text'] as String)
        : null;
    final title = target != null && chat.requestTargets != null
        ? '${target.label} · #${target.id}'
        : chat.terminalTitle;
    return Container(
      key: const ValueKey('ai-tool-approval'),
      padding: const EdgeInsets.all(12),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: colors.surfaceRaised,
        border: Border.all(color: colors.accent),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr(
              sendsInput
                  ? '确认向「{terminal}」发送输入？'
                  : args['shell_scope'] == 'current'
                  ? '确认在「{terminal}」的当前 shell 中执行？'
                  : '确认在「{terminal}」执行？',
              {'terminal': title},
            ),
            style: TextStyle(
              color: colors.text,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
          const SizedBox(height: 8),
          if (description.isNotEmpty) ...[
            Text(
              description,
              style: TextStyle(color: colors.text, fontSize: 12, height: 1.5),
            ),
            const SizedBox(height: 8),
          ],
          if (previousError != null) ...[
            Text(
              tr('上次执行这条命令失败。{reason}', {'reason': previousError}),
              style: TextStyle(
                color: colors.textDim,
                fontSize: 11,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 8),
          ],
          Text(
            tr(sendsInput ? '待发送输入（转义显示）' : '待执行命令'),
            style: TextStyle(color: colors.textDim, fontSize: 11),
          ),
          Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(vertical: 8),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: colors.chrome,
              border: Border.all(color: colors.border),
              borderRadius: BorderRadius.circular(6),
            ),
            constraints: const BoxConstraints(maxHeight: 180),
            child: SingleChildScrollView(
              // Show the exact tool argument, without Markdown parsing or truncation.
              child: _aiSelectableText(
                command,
                style: TextStyle(
                  fontFamily: 'Menlo',
                  fontSize: 12,
                  color: colors.text,
                  height: 1.5,
                ),
              ),
            ),
          ),
          Text(
            tr(
              sendsInput
                  ? '原始输入会发给目标终端当前运行的程序，每次发送都需要确认。'
                  : '请确认目标终端处于 shell 提示符。执行输出将发送给 AI 继续分析。',
            ),
            style: TextStyle(color: colors.textDim, fontSize: 11, height: 1.5),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            children: [
              FilledButton.icon(
                onPressed: () => widget.onToolDecision(true),
                icon: const Icon(Icons.play_arrow, size: 16),
                label: Text(tr(sendsInput ? '确认发送' : '确认执行')),
              ),
              TextButton(
                onPressed: () => widget.onToolDecision(false),
                child: Text(tr('拒绝执行')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _presetSelector(Map config, _Conversation chat) {
    final colors = AppTheme.of(context);
    final presets =
        (config['promptPresets'] as List?) ??
        jsonDecode(ai.aiPresetsDefaults()) as List;
    if (presets.isEmpty) return const SizedBox.shrink();
    var selected =
        chat.presetId ?? config['activePreset'] as String? ?? 'general';
    if (!presets.any((preset) => preset['id'] == selected)) {
      selected = presets.first['id'] as String;
      chat.presetId = selected;
    }
    final current =
        presets.firstWhere((preset) => preset['id'] == selected) as Map;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Row(
        children: [
          Icon(Icons.person_outline, size: 14, color: colors.textDim),
          const SizedBox(width: 6),
          Expanded(
            child: PopupMenuButton<String>(
              tooltip: tr('对话预设'),
              enabled:
                  !chat.pending && !chat.executing && chat.toolCall == null,
              initialValue: selected,
              onSelected: (value) {
                chat.presetId = value;
                widget.onChanged();
              },
              itemBuilder: (_) => [
                for (final preset in presets)
                  CheckedPopupMenuItem(
                    value: preset['id'] as String,
                    checked: selected == preset['id'],
                    child: Text(tr(preset['name'] as String)),
                  ),
              ],
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tr(current['name'] as String),
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: colors.textDim),
                    ),
                  ),
                  Icon(Icons.expand_more, size: 14, color: colors.textDim),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _empty(bool configured) {
    final colors = AppTheme.of(context);
    if (widget.dockAtBottom) {
      return SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
        child: Wrap(
          spacing: 24,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 320,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr('从一句话开始'),
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      color: colors.text,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    tr('编写命令、解释报错，或一起分析终端输出。'),
                    style: TextStyle(fontSize: 12, color: colors.textDim),
                  ),
                ],
              ),
            ),
            if (!configured)
              OutlinedButton.icon(
                onPressed: () => AppScope.read(context).openSettings('ai'),
                icon: const Icon(Icons.tune, size: 14),
                label: Text(tr('配置 AI 服务')),
              ),
            for (final text in ['帮我编写命令', '解释这段报错', '分析命令输出'])
              ActionChip(
                label: Text(tr(text), style: const TextStyle(fontSize: 11)),
                onPressed: () {
                  widget.chat.draft = tr(text);
                  widget.onChanged();
                  _focus.requestFocus();
                },
              ),
          ],
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr('从一句话开始'),
            style: TextStyle(
              fontSize: 18,
              color: colors.text,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            tr('编写命令、解释报错，或一起分析终端输出。'),
            style: TextStyle(fontSize: 12, color: colors.textDim, height: 1.6),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final text in ['帮我编写命令', '解释这段报错', '分析命令输出'])
                ActionChip(
                  label: Text(tr(text), style: const TextStyle(fontSize: 11)),
                  onPressed: () {
                    widget.chat.draft = tr(text);
                    widget.onChanged();
                    _focus.requestFocus();
                  },
                ),
            ],
          ),
          if (!configured) ...[
            const SizedBox(height: 20),
            Text(
              tr('连接你的 AI 服务后即可开始。'),
              style: TextStyle(fontSize: 12, color: colors.textDim),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => AppScope.read(context).openSettings('ai'),
              icon: const Icon(Icons.tune, size: 14),
              label: Text(tr('配置 AI 服务')),
            ),
          ],
        ],
      ),
    );
  }

  Widget _button(
    IconData icon,
    String tooltip,
    VoidCallback? onPressed, {
    Key? key,
  }) => IconButton(
        key: key,
        tooltip: tooltip,
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        color: AppTheme.of(context).textDim,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
        padding: const EdgeInsets.all(5),
      );
}

String? _selectedText(String text, TextSelection selection) {
  if (!selection.isValid ||
      selection.isCollapsed ||
      selection.end > text.length) {
    return null;
  }
  return selection.textInside(text);
}

Widget _aiSelectableText(String text, {TextStyle? style}) => _AiCopyOnSelect(
  builder: (onSelection) => SelectableText(
    text,
    style: style,
    onSelectionChanged: onSelection == null
        ? null
        : (selection, cause) => onSelection(_selectedText(text, selection)),
  ),
);

class _AiCopyOnSelect extends StatefulWidget {
  const _AiCopyOnSelect({required this.builder, this.controller});

  final Widget Function(ValueChanged<String?>? onSelection) builder;
  final TextEditingController? controller;

  @override
  State<_AiCopyOnSelect> createState() => _AiCopyOnSelectState();
}

class _AiCopyOnSelectState extends State<_AiCopyOnSelect> {
  TextEditingValue? _inputValue;
  int? _pointer;
  String? _pendingSelection;

  @override
  void initState() {
    super.initState();
    _inputValue = widget.controller?.value;
    widget.controller?.addListener(_inputChanged);
  }

  @override
  void didUpdateWidget(covariant _AiCopyOnSelect oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller?.removeListener(_inputChanged);
    _inputValue = widget.controller?.value;
    widget.controller?.addListener(_inputChanged);
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_inputChanged);
    super.dispose();
  }

  void _inputChanged() {
    final previous = _inputValue!;
    final current = _inputValue = widget.controller!.value;
    if (current.text != previous.text || !current.composing.isCollapsed) {
      _pendingSelection = null;
    } else if (current.selection != previous.selection) {
      _selectionChanged(_selectedText(current.text, current.selection));
    }
  }

  void _selectionChanged(String? text) {
    if (_pointer != null) {
      _pendingSelection = text;
      return;
    }
    if (text != null && text.isNotEmpty && _enabled(AppScope.read(context))) {
      unawaited(Clipboard.setData(ClipboardData(text: text)));
    }
  }

  bool _enabled(AppState app) =>
      (app.config['terminal'] as Map?)?['copyOnSelect'] == true;

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled(AppScope.of(context));
    return Listener(
      onPointerDown: (event) {
        if (event.buttons == kPrimaryButton && _pointer == null) {
          _pointer = event.pointer;
        }
      },
      onPointerUp: (event) {
        if (_pointer != event.pointer) return;
        // Let Flutter's selection recognizers finish handling the release.
        scheduleMicrotask(() {
          if (!mounted || _pointer != event.pointer) return;
          final selected = _pendingSelection;
          _pointer = null;
          _pendingSelection = null;
          _selectionChanged(selected);
        });
      },
      onPointerCancel: (event) {
        if (_pointer == event.pointer) {
          _pointer = null;
          _pendingSelection = null;
        }
      },
      child: widget.builder(enabled ? _selectionChanged : null),
    );
  }
}

class _TranscriptSelection extends StatefulWidget {
  const _TranscriptSelection({super.key, required this.child});

  final Widget child;

  @override
  State<_TranscriptSelection> createState() => _TranscriptSelectionState();
}

class _TranscriptSelectionState extends State<_TranscriptSelection> {
  final _delegate = _TranscriptSelectionDelegate();

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _AiCopyOnSelect(
    builder: (onSelection) => SelectionArea(
      onSelectionChanged: onSelection == null
          ? null
          : (content) => onSelection(content?.plainText),
      child: SelectionContainer(delegate: _delegate, child: widget.child),
    ),
  );
}

// Older versions also persisted the text produced by ai_history::resume.
final _recordedResult = RegExp(
  r'^(Recorded (?:command result|terminal screen|terminal input result)'
  r'(?: \(target: [^\r\n]*\))?(?: \(status: [^\r\n]*\))?'
  r'(?: \(exit code: -?\d+\))?):\n',
);
final _recordedRequest = RegExp(
  r'(?:^|\n\n)((?:Command request \(a recorded tool result follows; '
  r'the request alone does not establish success\)|'
  r'Pending command request \(execution status is unknown; do not replay automatically\)|'
  r'Terminal input request \(a recorded tool result follows\)|'
  r'Pending terminal input request \(delivery is unknown; do not replay automatically\))):\n',
);

final _recordedCommand = RegExp(
  r'^(?:Command description: ([\s\S]*?)\n)?Command: ',
);

class _CommandRecord {
  const _CommandRecord({
    required this.description,
    required this.command,
    required this.result,
    this.archivedResult,
  });

  final String description;
  final String command;
  final Map<String, dynamic> result;
  final RegExpMatch? archivedResult;

  static _CommandRecord? fromPair(
    Map<String, dynamic> request,
    Map<String, dynamic> result, {
    required bool archived,
  }) {
    if (request['role'] != 'assistant') return null;
    final calls = request['tool_calls'];
    if (calls case [
      {
        'id': final String id,
        'function': {
          'name': 'execute_terminal_command',
          'arguments': final String arguments,
        },
      },
    ]) {
      if (result['role'] != 'tool' || result['tool_call_id'] != id) {
        return null;
      }
      final args = jsonDecode(arguments) as Map;
      if (args['command'] case final String command) {
        return _CommandRecord(
          description: args['description']?.toString() ?? '',
          command: command,
          result: result,
        );
      }
      return null;
    }

    if (!archived ||
        calls != null ||
        result['role'] != 'assistant' ||
        result['tool_calls'] != null) {
      return null;
    }
    final resultText = result['content'] as String? ?? '';
    if (!resultText.startsWith('Recorded command result')) return null;
    final resultMatch = _recordedResult.firstMatch(resultText);
    if (resultMatch == null) return null;
    final requestText = request['content'] as String? ?? '';
    final requestMatch = _recordedRequest.firstMatch(requestText);
    if (requestMatch == null ||
        !requestMatch[1]!.startsWith('Command request ')) {
      return null;
    }
    final commandText = requestText.substring(requestMatch.end);
    final commandMatch = _recordedCommand.firstMatch(commandText);
    if (commandMatch == null) return null;
    return _CommandRecord(
      description: commandMatch[1] ?? '',
      command: commandText.substring(commandMatch.end),
      result: result,
      archivedResult: resultMatch,
    );
  }
}

class _Message extends StatefulWidget {
  const _Message({
    super.key,
    required this.message,
    required this.onCopy,
    this.archived = false,
    this.commandRecord,
    this.onExpandCommand,
    this.streaming = false,
    this.trailingAction,
  });
  final Map<String, dynamic> message;
  final ValueChanged<String> onCopy;
  final bool archived;
  final _CommandRecord? commandRecord;
  final VoidCallback? onExpandCommand;
  final bool streaming;
  final Widget? trailingAction;

  @override
  State<_Message> createState() => _MessageState();
}

class _MessageState extends State<_Message>
    with AutomaticKeepAliveClientMixin<_Message> {
  final _selection = _MessageSelectionDelegate();

  @override
  bool get wantKeepAlive =>
      _selection.value.status == SelectionStatus.uncollapsed;

  @override
  void initState() {
    super.initState();
    _selection.addListener(updateKeepAlive);
  }

  @override
  void dispose() {
    _selection.removeListener(updateKeepAlive);
    _selection.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return SelectionContainer(delegate: _selection, child: _messageBody(context));
  }

  Widget _messageBody(BuildContext context) {
    final colors = AppTheme.of(context);
    final message = widget.message;
    final user = message['role'] == 'user';
    if (message['role'] == 'tool') {
      return _toolResult(context, message);
    }
    final reply = message['content'] as String? ?? '';
    final archivedAssistant = widget.archived && message['role'] == 'assistant';
    final recordedResult = archivedAssistant
        ? _recordedResult.firstMatch(reply)
        : null;
    if (recordedResult != null) {
      return _toolOutput(
        context,
        title: recordedResult[1]!,
        output: reply.substring(recordedResult.end),
        onCopy: () => widget.onCopy(reply),
      );
    }
    final recordedRequest = archivedAssistant
        ? _recordedRequest.firstMatch(reply)
        : null;
    final command = widget.commandRecord;
    final elapsedMs = message['elapsedMs'];
    var content = recordedRequest == null
        ? reply
        : reply.substring(0, recordedRequest.start);
    final copyText = command == null ? reply : content;
    final canCopy = !user && !widget.streaming && copyText.trim().isNotEmpty;
    if (command == null && message['tool_calls'] is List) {
      final function = _toolFunction(message);
      final args = jsonDecode(function['arguments'] as String) as Map;
      if (function['name'] == 'read_terminal_screen') {
        content += '\n\n${tr('读取终端屏幕')}';
      } else {
        final input = function['name'] == 'send_terminal_input';
        final value = input ? jsonEncode(args['text']) : args['command'];
        content += '\n\n${args['description'] ?? ''}\n\n```\n$value\n```';
      }
    }
    final blocks = content.split('```');
    final archivedResult = command?.archivedResult;
    final commandOutput = command == null
        ? null
        : archivedResult == null
        ? _toolResult(context, command.result, command: command)
        : _toolOutput(
            context,
            title: archivedResult[1]!,
            output: archivedResult.input.substring(archivedResult.end),
            command: command,
            onCopy: () => widget.onCopy(archivedResult.input),
          );
    if (commandOutput != null &&
        content.trim().isEmpty &&
        (message['images'] as List?)?.isNotEmpty != true &&
        elapsedMs is! int &&
        widget.trailingAction == null) {
      return commandOutput;
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: EdgeInsets.all(user ? 10 : 0),
      decoration: user
          ? BoxDecoration(
              color: colors.surfaceRaised,
              borderRadius: BorderRadius.circular(6),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectionContainer.disabled(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                user ? tr('你') : tr('AI 助手'),
                style: TextStyle(fontSize: 10, color: colors.textDim),
              ),
            ),
          ),
          for (var index = 0; index < blocks.length; index++)
            if (blocks[index].trim().isNotEmpty)
              if (index.isOdd)
                _code(context, blocks[index])
              else if (user)
                Text(
                  blocks[index].trim(),
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.text,
                    height: 1.6,
                  ),
                )
              else
                MarkdownBody(
                  data: blocks[index].trim(),
                  imageBuilder: (uri, title, alt) =>
                      Text(alt ?? uri.toString()),
                  styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context))
                      .copyWith(
                        p: TextStyle(
                          fontSize: 13,
                          color: colors.text,
                          height: 1.6,
                        ),
                        code: TextStyle(
                          fontSize: 12,
                          fontFamily: 'monospace',
                          color: colors.text,
                          // The inline code background paints over the selection.
                          backgroundColor: colors.isDark
                              ? const Color(0x26000000)
                              : colors.chrome,
                        ),
                        blockSpacing: 8,
                      ),
                ),
          if (commandOutput != null)
            commandOutput
          else if (recordedRequest != null)
            _toolOutput(
              context,
              title: recordedRequest[1]!,
              output: reply.substring(recordedRequest.end),
            ),
          if (message['images'] is List &&
              (message['images'] as List).isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final image in message['images'] as List)
                    if (image is String)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          width: 240,
                          height: 180,
                          child: ColoredBox(
                            color: colors.surface,
                            child: _previewImage(image),
                          ),
                        ),
                      ),
                ],
              ),
            ),
          if (widget.trailingAction != null || canCopy || elapsedMs is int)
            SelectionContainer.disabled(
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                children: [
                  ?widget.trailingAction,
                  if (canCopy)
                    TextButton.icon(
                      onPressed: () => widget.onCopy(copyText),
                      icon: const Icon(Icons.copy, size: 14),
                      label: Text(tr('复制输出')),
                    ),
                  if (elapsedMs is int)
                    Text(
                      elapsedMs < 60000
                          ? tr('处理耗时 {seconds} 秒', {
                              'seconds': (elapsedMs / 1000).toStringAsFixed(1),
                            })
                          : tr('处理耗时 {minutes} 分 {seconds} 秒', {
                              'minutes': elapsedMs ~/ 60000,
                              'seconds': elapsedMs ~/ 1000 % 60,
                            }),
                      style: TextStyle(color: colors.textDim, fontSize: 11),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _toolResult(
    BuildContext context,
    Map<String, dynamic> message, {
    _CommandRecord? command,
  }) {
    final content = message['content'] as String;
    Object? decoded;
    try {
      decoded = jsonDecode(content);
    } on FormatException {
      // Older tool messages could store the output as plain text.
    }
    final result = decoded is Map ? decoded : {'output': content};
    final code = result['exitCode'];
    final status = result['status'];
    final terminal = result['terminal'];
    final terminalId = result['terminalId'];
    final statusText = switch (status) {
      'denied' => tr('已拒绝执行'),
      'error' => tr('执行失败'),
      'timeout' => tr('执行超时，命令可能仍在运行。可在目标终端继续操作。'),
      'closed' => tr('终端已断开，执行结果未知'),
      _ => tr('执行结果未知'),
    };
    return _toolOutput(
      context,
      title: switch (status) {
        'screen' => tr('终端屏幕'),
        'sent' => tr('已发送终端输入'),
        _ => code == null
            ? tr('执行状态：{status}', {'status': statusText})
            : tr('命令退出码：{code}', {'code': code}),
      },
      subtitle: terminal is String
          ? tr('来源终端：{terminal}', {
              'terminal': terminalId is int
                  ? '$terminal · #$terminalId'
                  : terminal,
            })
          : null,
      output: result['output'] is String ? result['output'] as String : content,
      truncated: result['truncated'] == true,
      command: command,
    );
  }

  Widget _toolOutput(
    BuildContext context, {
    required String title,
    required String output,
    String? subtitle,
    bool truncated = false,
    _CommandRecord? command,
    VoidCallback? onCopy,
  }) {
    final colors = AppTheme.of(context);
    final headerStyle = TextStyle(fontSize: 11, color: colors.textDim);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: colors.chrome,
        borderRadius: BorderRadius.circular(6),
        child: ExpansionTile(
          initiallyExpanded: command == null,
          onExpansionChanged: command == null
              ? null
              : (expanded) {
                  if (expanded) widget.onExpandCommand?.call();
                },
          dense: command != null ? true : null,
          tilePadding: const EdgeInsets.symmetric(horizontal: 10),
          expandedCrossAxisAlignment: command == null
              ? null
              : CrossAxisAlignment.stretch,
          leading: command == null
              ? null
              : Icon(Icons.terminal, size: 15, color: colors.textDim),
          title: SelectionContainer.disabled(
            child: Text(
              command == null
                  ? title
                  : command.description.trim().isEmpty
                  ? tr('命令执行记录')
                  : command.description,
              style: command == null
                  ? headerStyle
                  : TextStyle(fontSize: 12, color: colors.text),
            ),
          ),
          subtitle: command != null || subtitle == null
              ? null
              : SelectionContainer.disabled(
                  child: Text(subtitle, style: headerStyle),
                ),
          children: [
            if (command != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _codeBlock(context, command.command),
                    Text(title, style: headerStyle),
                    if (subtitle != null) Text(subtitle, style: headerStyle),
                  ],
                ),
              ),
            if (truncated)
              Padding(
                padding: const EdgeInsets.all(8),
                child: SelectionContainer.disabled(
                  child: Text(tr('输出过长，已截断'), style: headerStyle),
                ),
              ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(10),
                child: Text(
                  output,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: colors.text,
                  ),
                ),
              ),
            ),
            if (onCopy != null)
              Align(
                alignment: Alignment.centerLeft,
                child: SelectionContainer.disabled(
                  child: TextButton.icon(
                    onPressed: onCopy,
                    icon: const Icon(Icons.copy, size: 14),
                    label: Text(tr('复制输出')),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _code(BuildContext context, String block) {
    final newline = block.indexOf('\n');
    final code = (newline >= 0 ? block.substring(newline + 1) : block).trim();
    return _codeBlock(context, code);
  }

  Widget _codeBlock(BuildContext context, String code) {
    final colors = AppTheme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.chrome,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectionContainer.disabled(
            child: Row(
              children: [
                Icon(Icons.code, size: 13, color: colors.textDim),
                const Spacer(),
                TextButton.icon(
                  onPressed: () => widget.onCopy(code),
                  icon: const Icon(Icons.copy, size: 12),
                  label: Text(tr('复制'), style: const TextStyle(fontSize: 10)),
                ),
              ],
            ),
          ),
          Text(
            code,
            style: TextStyle(
              fontSize: 12,
              fontFamily: 'Menlo',
              color: colors.text,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

const _messageSelectionSeparator = '\n\n';

class _TranscriptSelectionDelegate extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    final selected = super.getSelectedContent();
    final text = selected?.plainText;
    if (text == null || !text.startsWith(_messageSelectionSeparator)) {
      return selected;
    }
    return SelectedContent(
      plainText: text.substring(_messageSelectionSeparator.length),
    );
  }
}

class _MessageSelectionDelegate extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    final text = StringBuffer();
    Rect? previousLine;
    for (final selectable in selectables) {
      final selected = selectable.getSelectedContent();
      if (selected == null || selected.plainText.isEmpty) continue;

      // Flutter concatenates fragments. Keep the line break between blocks
      // while leaving fragments on the same line adjacent.
      final rects = selectable.value.selectionRects;
      if (rects.isNotEmpty) {
        final transform = selectable.getTransformTo(null);
        final firstLine = MatrixUtils.transformRect(transform, rects.first);
        if (previousLine != null && firstLine.center.dy >= previousLine.bottom) {
          text.write('\n\n');
        }
        previousLine = MatrixUtils.transformRect(transform, rects.last);
      }
      text.write(selected.plainText);
    }
    // The scrollable joins the selected messages without inserting separators.
    // Prefix each selected message and let the transcript drop the first one.
    return text.isEmpty
        ? null
        : SelectedContent(plainText: '$_messageSelectionSeparator$text');
  }
}

String? _imageMimeType(String path) {
  final extension = path.split('.').last.toLowerCase();
  return switch (extension) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'bmp' => 'image/bmp',
    _ => null,
  };
}

Widget _previewImage(String dataUrl) {
  final separator = dataUrl.indexOf(',');
  if (separator < 0) return const Icon(Icons.broken_image_outlined);
  try {
    return Image.memory(
      base64Decode(dataUrl.substring(separator + 1)),
      fit: BoxFit.contain,
      errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
    );
  } on FormatException {
    return const Icon(Icons.broken_image_outlined);
  }
}
