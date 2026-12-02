import 'package:cterminal/app_state.dart';
import 'package:cterminal/pane_tree.dart';
import 'package:cterminal/src/rust/frb_generated.dart';
import 'package:cterminal/terminal/terminal_session.dart';
import 'package:cterminal/window_control.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApi extends Fake implements RustLibApi {
  @override
  String crateApiSettingsColorSchemes() => '[]';

  @override
  Future<void> crateApiSettingsStateSave({required String json}) async {}
}

const _profile = {
  'id': 'test:shell',
  'name': 'Test shell',
  'type': 'local',
  'options': <String, dynamic>{},
};

TerminalSession _session(String name) => TerminalSession(
  profile: {..._profile, 'id': name, 'name': name},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => RustLib.initMock(api: _FakeApi()));

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WindowControl.channel, (_) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WindowControl.channel, null);
  });

  AppState appState() => AppState(
    config: {
      'hotkeys': <String, dynamic>{},
      'application': <String, dynamic>{},
      'appearance': <String, dynamic>{},
    },
  );

  test('moves source tree into anchor, preserves ratios and focuses source pane', () {
    final app = appState();
    final targetA = _session('target-a');
    final targetB = _session('target-b');
    final target = TerminalTab(targetA)
      ..customTitle = 'target title'
      ..color = 'blue'
      ..pinned = true
      ..broadcast = true;
    target.tree.split(targetA, targetB, SplitSide.right);
    target.tree.resize(targetA, vertical: false, delta: 0.2);
    target.maximized = targetA;

    final sourceA = _session('source-a');
    final sourceB = _session('source-b');
    final source = TerminalTab(sourceA)
      ..customTitle = 'source title'
      ..color = 'red'
      ..broadcast = false;
    source.tree.split(sourceA, sourceB, SplitSide.bottom);
    source.tree.resize(sourceB, vertical: true, delta: -0.1);
    source.focused = sourceB;
    source.maximized = sourceA;

    app.tabs.addAll([source, target]);
    app.activeIndex = 0;
    final targetRatios = List<double>.of((target.tree.root as SplitNode<TerminalSession>).ratios);
    final sourceRoot = source.tree.root as SplitNode<TerminalSession>;
    final sourceRatios = List<double>.of(sourceRoot.ratios);
    sourceA.addListener(() {});

    expect(app.moveTabToPane(source, target, targetA, SplitSide.left), isTrue);

    expect(app.tabs, [target]);
    expect(app.activeTab, same(target));
    expect(target.focused, same(sourceB));
    expect(target.sessions, [sourceA, sourceB, targetA, targetB]);
    expect(target.tree.root, isA<SplitNode<TerminalSession>>());
    expect((target.tree.root as SplitNode<TerminalSession>).ratios, targetRatios);
    expect(sourceRoot.ratios, sourceRatios);
    expect(target.maximized, isNull);
    expect(target.customTitle, 'target title');
    expect(target.color, 'blue');
    expect(target.pinned, isTrue);
    expect(target.broadcast, isTrue);

    // ChangeNotifier.addListener throws after dispose; all source sessions stay alive.
    var sourceSessionNotDisposed = false;
    sourceB.addListener(() => sourceSessionNotDisposed = true);
    sourceB.notifyListeners();
    expect(sourceSessionNotDisposed, isTrue);

    app.dispose();
  });

  test('rejects self and stale references but accepts an exited pane still in target', () {
    final app = appState();
    final sourceSession = _session('source');
    final source = TerminalTab(sourceSession);
    final targetSession = _session('target');
    final target = TerminalTab(targetSession);
    final otherSession = _session('other');
    final other = TerminalTab(otherSession);
    app.tabs.addAll([source, target]);
    app.activeIndex = 0;

    expect(app.moveTabToPane(source, source, sourceSession, SplitSide.right), isFalse);
    expect(app.moveTabToPane(other, target, targetSession, SplitSide.right), isFalse);
    expect(app.moveTabToPane(source, other, targetSession, SplitSide.right), isFalse);
    expect(app.moveTabToPane(source, target, sourceSession, SplitSide.right), isFalse);
    targetSession.exited = true;
    expect(app.moveTabToPane(source, target, targetSession, SplitSide.right), isTrue);
    expect(app.tabs, [target]);
    expect(target.sessions, [targetSession, sourceSession]);
    expect(app.activeIndex, 0);

    app.dispose();
    otherSession.dispose();
  });
}
