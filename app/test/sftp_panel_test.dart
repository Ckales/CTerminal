// SFTP 面板：用假的 Rust API（flutter_rust_bridge 的 initMock）模拟远端目录，
// 验证列表、进入目录、下载进度、拖放上传这些界面行为。
import 'dart:async';

import 'package:cterminal/app_state.dart';
import 'package:cterminal/cli.dart';
import 'package:cterminal/src/rust/api/sftp.dart';
import 'package:cterminal/src/rust/api/terminal.dart';
import 'package:cterminal/src/rust/frb_generated.dart';
import 'package:cterminal/terminal/terminal_session.dart';
import 'package:cterminal/theme.dart';
import 'package:cterminal/ui/app_shell.dart';
import 'package:cterminal/ui/sftp_panel.dart';
import 'package:cterminal/window_control.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

SftpFileEntry entry(String name, {bool dir = false, int size = 0}) =>
    SftpFileEntry(name: name, isDir: dir, isLink: false, size: size, modified: 1700000000, permissions: dir ? 0x1ed : 0x1a4);

class FakeApi extends Fake implements RustLibApi {
  final listed = <String>[];
  final uploads = <(String, String)>[];
  final downloads = <(String, String)>[];
  final download = StreamController<SftpProgress>();
  final closed = <int>[];
  final removed = <(String, bool)>[];
  final initialDirectories = <int>[];
  String initialDirectory = '/home/me';
  bool finishDownloads = false;
  Completer<int>? opening;

  @override
  Future<int> crateApiSftpSftpOpen({required int termId}) => opening?.future ?? Future.value(7);

  @override
  Future<String> crateApiSftpSftpInitialDirectory({required int id, required int termId}) async {
    initialDirectories.add(termId);
    return initialDirectory;
  }

  @override
  Future<List<SftpFileEntry>> crateApiSftpSftpList({required int id, required String path}) async {
    listed.add(path);
    if (path == '/home/me') return [entry('logs', dir: true), entry('app.tar.gz', size: 2048)];
    if (path == '/srv/project') {
      return [entry('docs', dir: true), entry('alpha.txt'), entry('beta.txt'), entry('gamma.txt'), entry('notes.txt')];
    }
    return [entry('today.log', size: 10)];
  }

  @override
  String crateApiSftpDownloadsDir() => '/nonexistent-downloads';

  @override
  Stream<SftpProgress> crateApiSftpSftpDownload({required int id, required String remote, required String local}) {
    downloads.add((remote, local));
    if (finishDownloads) return Stream.value(const SftpProgress(done: 0, total: 0, finished: true, error: ''));
    return download.stream;
  }

  @override
  Stream<SftpProgress> crateApiSftpSftpUpload({required int id, required String local, required String remote}) {
    uploads.add((local, remote));
    return Stream.value(const SftpProgress(done: 5, total: 5, finished: true, error: ''));
  }

  @override
  Future<void> crateApiSftpSftpClose({required int id}) async => closed.add(id);

  @override
  Future<void> crateApiSftpSftpRemove({required int id, required String path, required bool isDir}) async {
    removed.add((path, isDir));
  }

  @override
  String crateApiSettingsColorSchemes() => '[]';

  @override
  void crateApiSettingsSetLanguage({required String code}) {}

  @override
  String crateApiAiAiHistoryLoad() => '[]';

  @override
  String crateApiAiAiPresetsDefaults() => '[{"id":"general","name":"通用","prompt":""}]';

  @override
  Future<void> crateApiSettingsStateSave({required String json}) async {}

  @override
  Stream<TermEvent> crateApiTerminalTermOpen({required int id, required String profileJson, required TermSize size}) =>
      const Stream.empty();

  @override
  void crateApiTerminalTermClose({required int id}) {}

  @override
  void crateApiTerminalTermResize({required int id, required TermSize size}) {}

  @override
  String crateApiTerminalTermCwd({required int id}) => '';

  @override
  TermFrame crateApiTerminalTermFrame({required int id}) => const TermFrame(
    cols: 80, rows: 24, lines: [], cursorCol: 0, cursorRow: 0, cursorShape: 0,
    cursorVisible: false, displayOffset: 0, historySize: 0, altScreen: false,
    mouseReporting: false, foreground: 0, background: 0, cursorColor: 0,
    suggestions: [], suggestionCol: 0, suggestionPrefix: 0,
  );
}

void main() {
  late FakeApi api;

  setUpAll(() {
    api = FakeApi();
    RustLib.initMock(api: api);
  });

  testWidgets('列表、进入目录、下载进度、拖放和选取上传', (tester) async {
    // 面板只用到 AppState 的拖放登记，给最小配置即可
    final app = AppState(config: {'hotkeys': <String, dynamic>{}, 'application': {'englishInputOnActivate': true}});
    final session = TerminalSession(profile: {'id': 's', 'name': 'web', 'type': 'ssh', 'options': <String, dynamic>{}});
    await tester.binding.setSurfaceSize(const Size(600, 500));
    await tester.pumpWidget(AppScope(
      state: app,
      child: AppTheme(
        colors: AppColors.dark,
        child: MaterialApp(
          theme: materialTheme(AppColors.dark),
          home: Scaffold(body: SftpPanel(session: session, onClose: () {})),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('logs'), findsOneWidget);
    expect(find.text('app.tar.gz'), findsOneWidget);
    expect(find.text('2.0 KB'), findsOneWidget);
    expect(find.text('rwxr-xr-x'), findsOneWidget);

    // 双击文件 → 下载到“下载”文件夹，进度实时显示
    await tester.tap(find.text('app.tar.gz'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('app.tar.gz'));
    await tester.pumpAndSettle();
    expect(api.downloads.single, ('/home/me/app.tar.gz', '/nonexistent-downloads/app.tar.gz'));
    api.download.add(const SftpProgress(done: 1024, total: 2048, finished: false, error: ''));
    await tester.pump();
    await tester.pump();
    final progress = tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).last);
    expect(progress.value, 0.5);
    api.download.add(const SftpProgress(done: 0, total: 0, finished: true, error: ''));
    await tester.pump();
    await tester.pump();
    expect(find.text('在访达中显示'), findsOneWidget);

    // 拖到面板上的文件上传到当前目录
    app.dropFiles(['/tmp/report.pdf'], const Offset(300, 250));
    await tester.pumpAndSettle();
    expect(api.uploads.single, ('/tmp/report.pdf', '/home/me/report.pdf'));

    // 双击目录进入，上一级返回
    await tester.tap(find.text('logs'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('logs'));
    await tester.pumpAndSettle();
    expect(find.text('today.log'), findsOneWidget);

    // 选取本地文件时，取消不传输，多选上传到当前打开的目录。
    const localPaths = ['/tmp/first.txt', '/tmp/second.txt'];
    var picked = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(WindowControl.channel, (call) async {
      return call.method == 'pickFiles' ? picked : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(WindowControl.channel, null));
    final upload = find.byTooltip('上传文件');
    await tester.tap(upload);
    await tester.pumpAndSettle();
    expect(api.uploads, hasLength(1));

    picked = localPaths;
    await tester.tap(upload);
    await tester.pumpAndSettle();
    expect(api.uploads.skip(1), [
      ('/tmp/first.txt', '/home/me/logs/first.txt'),
      ('/tmp/second.txt', '/home/me/logs/second.txt'),
    ]);
    expect(find.text('完成'), findsNWidgets(3));

    await tester.tap(find.byTooltip('上一级'));
    await tester.pumpAndSettle();
    expect(api.listed, ['/home/me', '/home/me', '/home/me/logs', '/home/me/logs', '/home/me/logs', '/home/me']);
  });

  testWidgets('拖放只上传到可见的 SFTP 面板', (tester) async {
    final app = AppState(config: {'hotkeys': <String, dynamic>{}, 'application': {'englishInputOnActivate': true}});
    final background = TerminalSession(profile: {'id': 'background', 'type': 'ssh', 'options': <String, dynamic>{}});
    final foreground = TerminalSession(profile: {'id': 'foreground', 'type': 'ssh', 'options': <String, dynamic>{}});
    await tester.pumpWidget(AppScope(
      state: app,
      child: AppTheme(
        colors: AppColors.dark,
        child: MaterialApp(
          home: Scaffold(body: Stack(fit: StackFit.expand, children: [
            Offstage(
              child: SftpPanel(session: background, visible: false, onClose: () {}),
            ),
            SftpPanel(session: foreground, onClose: () {}),
          ])),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final pathField = find.byType(TextField);
    await tester.enterText(pathField, '/home/me/logs');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    final uploadCount = api.uploads.length;
    app.dropFiles(['/tmp/report.pdf'], tester.getCenter(find.byType(SftpPanel)));
    await tester.pumpAndSettle();
    expect(api.uploads.skip(uploadCount), [('/tmp/report.pdf', '/home/me/logs/report.pdf')]);

    await tester.pumpWidget(const SizedBox());
    foreground.dispose();
    background.dispose();
    app.dispose();
  });

  testWidgets('SFTP 标题栏仅提供收起按钮，收起时会释放正在打开的文件连接', (tester) async {
    final app = AppState(config: {'hotkeys': <String, dynamic>{}, 'application': {'englishInputOnActivate': true}});
    final session = TerminalSession(profile: {'id': 's', 'name': 'web', 'type': 'ssh', 'options': <String, dynamic>{}});
    final opening = Completer<int>();
    api.opening = opening;
    addTearDown(() => api.opening = null);
    var visible = true;

    await tester.pumpWidget(AppScope(
      state: app,
      child: AppTheme(
        colors: AppColors.dark,
        child: MaterialApp(
          home: Scaffold(body: StatefulBuilder(builder: (context, setState) {
            if (!visible) return const SizedBox.shrink();
            return SftpPanel(
              session: session,
              onClose: () => setState(() => visible = false),
            );
          })),
        ),
      ),
    ));
    expect(find.byTooltip('关闭 SFTP 文件面板'), findsOneWidget);
    expect(find.byIcon(Icons.close), findsNothing);
    expect(find.byIcon(Icons.chevron_right), findsOneWidget);
    await tester.tap(find.byTooltip('关闭 SFTP 文件面板'));
    await tester.pump();
    expect(find.byType(SftpPanel), findsNothing);
    opening.complete(8);
    await tester.pumpAndSettle();
    expect(api.closed, contains(8));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
    app.dispose();
  });

  testWidgets('首次打开跟随 SSH 目录，收起再展开保留上次浏览目录', (tester) async {
    final app = AppState(config: {'hotkeys': <String, dynamic>{}, 'application': <String, dynamic>{}});
    final session = TerminalSession(profile: {'id': 's', 'type': 'ssh'});
    final start = api.listed.length;
    final initialCalls = api.initialDirectories.length;
    api.initialDirectory = '/srv/project';
    addTearDown(() => api.initialDirectory = '/home/me');
    late StateSetter render;
    var expanded = true;
    await tester.pumpWidget(AppScope(
      state: app,
      child: AppTheme(
        colors: AppColors.dark,
        child: MaterialApp(home: Scaffold(body: StatefulBuilder(builder: (context, setState) {
          render = setState;
          return expanded ? SftpPanel(session: session, onClose: () => render(() => expanded = false)) : const SizedBox();
        }))),
      ),
    ));
    await tester.pumpAndSettle();
    expect(api.listed.skip(start), ['/srv/project']);
    await tester.tap(find.text('docs'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    expect(find.text('today.log'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭 SFTP 文件面板'));
    await tester.pumpAndSettle();
    api.initialDirectory = '/another-shell-directory';
    render(() => expanded = true);
    await tester.pumpAndSettle();
    expect(api.listed.skip(start), ['/srv/project', '/srv/project/docs', '/srv/project/docs']);
    expect(api.initialDirectories.length, initialCalls + 1);
    expect(find.text('today.log'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    session.dispose();
    app.dispose();
  });

  testWidgets('Command、Ctrl、Shift 多选及右键批量操作', (tester) async {
    final app = AppState(config: {'hotkeys': <String, dynamic>{}, 'application': <String, dynamic>{}});
    final session = TerminalSession(profile: {'id': 's', 'type': 'ssh'})..sftpDirectory = '/srv/project';
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(AppScope(
      state: app,
      child: AppTheme(
        colors: AppColors.dark,
        child: MaterialApp(home: Scaffold(body: SftpPanel(session: session, onClose: () {}))),
      ),
    ));
    await tester.pumpAndSettle();

    bool selected(String name) => tester.widget<Semantics>(find.descendant(
      of: find.byKey(ValueKey(name)), matching: find.byType(Semantics),
    ).first).properties.selected!;
    Finder label(String name) => find.descendant(of: find.byKey(ValueKey(name)), matching: find.text(name));

    Future<void> click(String name, [LogicalKeyboardKey? modifier]) async {
      if (modifier != null) await tester.sendKeyDownEvent(modifier);
      await tester.tap(label(name));
      if (modifier != null) await tester.sendKeyUpEvent(modifier);
      await tester.pump(kDoubleTapTimeout);
    }

    await click('docs');
    await click('gamma.txt', LogicalKeyboardKey.metaLeft);
    expect(selected('docs'), isTrue);
    expect(selected('gamma.txt'), isTrue);
    await click('docs', LogicalKeyboardKey.controlLeft);
    expect(selected('docs'), isFalse);
    expect(selected('gamma.txt'), isTrue);
    await click('alpha.txt', LogicalKeyboardKey.shiftLeft);
    expect(selected('docs'), isTrue);
    expect(selected('alpha.txt'), isTrue);
    expect(selected('gamma.txt'), isFalse);
    await click('gamma.txt', LogicalKeyboardKey.shiftLeft);
    expect(selected('beta.txt'), isTrue);
    expect(selected('gamma.txt'), isTrue);
    expect(selected('notes.txt'), isFalse);

    await tester.tap(label('beta.txt'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('重命名'), findsNothing);
    await tester.tap(find.text('复制所选路径'));
    await tester.pumpAndSettle();
    expect(copied, [
      '/srv/project/docs', '/srv/project/alpha.txt', '/srv/project/beta.txt', '/srv/project/gamma.txt',
    ].join('\n'));

    final beforeDownloads = api.downloads.length;
    api.finishDownloads = true;
    addTearDown(() => api.finishDownloads = false);
    await tester.tap(label('beta.txt'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载所选文件'));
    await tester.pumpAndSettle();
    expect(api.downloads.skip(beforeDownloads).map((download) => download.$1), [
      '/srv/project/alpha.txt', '/srv/project/beta.txt', '/srv/project/gamma.txt',
    ]);

    final before = api.removed.length;
    await tester.tap(label('beta.txt'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除所选的 4 项？'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(api.removed.skip(before), [
      ('/srv/project/docs', true), ('/srv/project/alpha.txt', false),
      ('/srv/project/beta.txt', false), ('/srv/project/gamma.txt', false),
    ]);

    await tester.tap(find.text('notes.txt'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(selected('notes.txt'), isTrue);
    expect(selected('beta.txt'), isFalse);
    expect(find.text('重命名'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    session.dispose();
    app.dispose();
  });

  testWidgets('切换到 AI 面板状态不同的标签时保留 SFTP 实例、目录和列表', (tester) async {
    final app = AppState(config: {
      'hotkeys': <String, dynamic>{},
      'application': <String, dynamic>{'language': 'zh-CN'},
      'appearance': <String, dynamic>{},
      'terminal': <String, dynamic>{'fontSize': 13, 'font': 'Menlo', 'lineHeight': 1.2},
    });
    app.tabs.add(TerminalTab(TerminalSession(profile: {'id': 'local', 'name': 'Local', 'type': 'local'})));
    api.initialDirectory = '/srv/project';
    addTearDown(() => api.initialDirectory = '/home/me');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(WindowControl.channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(WindowControl.channel, null));
    await tester.pumpWidget(CTerminalApp(state: app, cli: QuickConnect('tester@example.com')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('打开 SFTP 文件面板'));
    await tester.pumpAndSettle();
    final panel = find.byType(SftpPanel);
    final state = tester.state(panel);
    final listCount = api.listed.length;
    final closeCount = api.closed.length;
    await tester.tap(find.text('beta.txt'));
    await tester.pump(kDoubleTapTimeout);

    app.selectTab(0);
    await tester.pumpAndSettle();
    app.toggleAi();
    await tester.pumpAndSettle();
    app.selectTab(1);
    await tester.pumpAndSettle();
    expect(tester.state(panel), same(state));
    expect(api.listed.length, listCount);
    expect(api.closed.length, closeCount);
    expect(find.text('/srv/project'), findsOneWidget);
    final row = find.descendant(of: find.byKey(const ValueKey('beta.txt')), matching: find.byType(Semantics));
    expect(tester.widget<Semantics>(row.first).properties.selected, isTrue);
    await tester.pumpWidget(const SizedBox());
    app.dispose();
  });
}
