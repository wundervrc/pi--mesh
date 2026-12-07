import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pi_mesh_app/main.dart';
import 'package:pi_mesh_app/mesh_controller.dart';
import 'package:pi_mesh_app/models.dart';
import 'package:pi_mesh_app/widgets/dialogs.dart';
import 'package:pi_mesh_app/widgets/qr_scanner_page.dart';
import 'package:pi_mesh_app/widgets/session_pane.dart';
import 'package:shared_preferences/shared_preferences.dart';

SessionSummary _savedSession(String title, {int messageCount = 3}) {
  return SessionSummary(
    machineId: 'machine-1',
    machineHostname: 'workstation',
    id: 'session-$title',
    name: title,
    cwd: '/home/me/$title',
    source: SessionSource.saved,
    status: SessionStatus.stopped,
    messageCount: messageCount,
    updatedAt: '2026-01-01T00:00:00Z',
  );
}

Map<String, dynamic> _sessionJson({
  required String id,
  required String name,
  int messageCount = 4,
  String source = 'saved',
  String status = 'stopped',
  String? sessionFile,
  String? cwd,
  String? lastPreview,
}) {
  return <String, dynamic>{
    'id': id,
    'name': name,
    'cwd': cwd ?? '/home/me/$name',
    'source': source,
    'status': status,
    'messageCount': messageCount,
    'updatedAt': '2026-01-01T00:00:00Z',
    'sessionFile': sessionFile,
    'lastPreview': lastPreview,
  };
}

/// A transcript of [count] alternating user/assistant text messages.
List<Map<String, dynamic>> _chatMessages(int count) => [
  for (var i = 1; i <= count; i++)
    <String, dynamic>{
      'role': i.isOdd ? 'user' : 'assistant',
      'content': [
        {'type': 'text', 'text': 'Message $i'},
      ],
    },
];

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('first run shows the pairing onboarding in the wide layout', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const PiMeshApp());
    await tester.pumpAndSettle();

    expect(find.text('pi--mesh'), findsWidgets);
    expect(find.text('MACHINES'), findsOneWidget);
    expect(find.text('ACTIVE SESSIONS'), findsOneWidget);
    expect(find.text('SAVED SESSIONS'), findsOneWidget);
    expect(find.text('Pair Machine'), findsOneWidget);

    // Onboarding card with the three quick-start steps.
    expect(find.text('Welcome to pi--mesh'), findsOneWidget);
    expect(find.text('Run pi-mesh-daemon setup'), findsOneWidget);
    expect(find.text('Scan or paste the pairing link'), findsOneWidget);
    expect(find.text('Start or resume any Pi chat'), findsOneWidget);
    expect(find.text('Pair Your First Machine'), findsOneWidget);

    await tester.tap(find.text('Pair Your First Machine'));
    await tester.pumpAndSettle();
    expect(find.text('Pair a Machine'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Pair a Machine'), findsNothing);
  });

  testWidgets('PiMeshApp switches between compact bottom tabs', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const PiMeshApp());
    await tester.pumpAndSettle();

    expect(find.byType(BottomNavigationBar), findsOneWidget);
    expect(find.text('Live Wall'), findsOneWidget);
    expect(find.text('Chats'), findsOneWidget);
    expect(find.text('Machines'), findsOneWidget);
    expect(find.text('Pair Your First Machine'), findsOneWidget);

    await tester.tap(find.text('Machines'));
    await tester.pumpAndSettle();

    final navigation = tester.widget<BottomNavigationBar>(
      find.byType(BottomNavigationBar),
    );
    expect(navigation.currentIndex, 2);
    expect(find.text('PAIRED MACHINES'), findsOneWidget);
    expect(find.text('Link Machines'), findsOneWidget);
  });

  testWidgets('pair dialog hides the QR scanner on desktop platforms', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const PiMeshApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pair Your First Machine'));
    await tester.pumpAndSettle();

    expect(find.text('Pair a Machine'), findsOneWidget);
    // No camera implementation exists on Linux, macOS or Windows.
    expect(find.text('Scan QR Code'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('pairing QR payloads decode JSON, links and bare URLs', () {
    final payload = parsePairQrPayload(
      '{"url":"https://web.tailnet.ts.net","code":"ABC-123",'
      '"hostname":"workstation"}',
    );
    expect(payload.url, 'https://web.tailnet.ts.net');
    expect(payload.code, 'ABC-123');
    expect(payload.hostname, 'workstation');
    expect(payload.link, isNull);
    expect(payload.isComplete, isTrue);

    final link = parsePairQrPayload(
      'pimesh://pair?url=https%3A%2F%2Fbox.tailnet.ts.net&code=XYZ-9',
    );
    expect(link.link, startsWith('pimesh://pair?'));
    expect(link.url, 'https://box.tailnet.ts.net');
    expect(link.code, 'XYZ-9');
    expect(link.isComplete, isTrue);

    final bare = parsePairQrPayload('  https://solo.tailnet.ts.net  ');
    expect(bare.url, 'https://solo.tailnet.ts.net');
    expect(bare.code, isNull);
    expect(bare.isComplete, isFalse);

    final junk = parsePairQrPayload('hello world');
    expect(junk.url, isNull);
    expect(junk.isComplete, isFalse);
    expect(parsePairQrPayload('   '), isA<PairQrPayload>());
  });

  test(
    'saved-session filter hides subagent and empty transcripts by default',
    () {
      final subagent = _savedSession('subagent-2026-01-01', messageCount: 9);
      final empty = _savedSession('scratch', messageCount: 0);
      final normal = _savedSession('feature-work', messageCount: 12);

      expect(MeshController.isSubagentSession(subagent), isTrue);
      expect(MeshController.isSubagentSession(normal), isFalse);
      expect(
        MeshController.isSubagentSession(_savedSession('Subagent-Fix')),
        isTrue,
      );
      expect(MeshController.isLowSignalSavedSession(subagent), isTrue);
      expect(MeshController.isLowSignalSavedSession(empty), isTrue);
      expect(MeshController.isLowSignalSavedSession(normal), isFalse);

      final controller = MeshController();
      addTearDown(controller.dispose);
      expect(controller.showSubagentSessions, isFalse);
      controller.toggleSavedSessionFilter();
      expect(controller.showSubagentSessions, isTrue);
      controller.setShowSubagentSessions(false);
      expect(controller.showSubagentSessions, isFalse);
    },
  );

  testWidgets('saved sessions hide subagents until the chip is tapped', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 's1', name: 'feature-work', messageCount: 12),
      _sessionJson(id: 's2', name: 'docs-pass', messageCount: 4),
      _sessionJson(id: 's3', name: 'subagent-abc', messageCount: 6),
      _sessionJson(id: 's4', name: 'empty-run', messageCount: 0),
    ]);

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();

    expect(find.text('feature-work'), findsOneWidget);
    expect(find.text('docs-pass'), findsOneWidget);
    expect(find.text('subagent-abc'), findsNothing);
    expect(find.text('empty-run'), findsNothing);
    expect(find.text('Subagents (2)'), findsOneWidget);

    await tester.tap(find.text('Subagents (2)'));
    await tester.pumpAndSettle();

    expect(find.text('subagent-abc'), findsOneWidget);
    expect(find.text('empty-run'), findsOneWidget);
    expect(controller.showSubagentSessions, isTrue);
  });

  testWidgets('chat header keeps its actions as one compact icon row', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(
        id: 'live-1',
        name: 'refactor',
        messageCount: 3,
        source: 'rpc',
        status: 'working',
        sessionFile: '/tmp/live-1.jsonl',
      ),
    ]);
    controller.openSessionPane('machine-1', 'live-1');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('refactor'), findsWidgets);
    // Primary actions live on the row; secondary actions live in the ⋯ menu.
    expect(find.byTooltip('Abort'), findsOneWidget);
    expect(find.byTooltip('More actions'), findsOneWidget);
    expect(find.byTooltip('Close Pane'), findsOneWidget);
    expect(find.byTooltip('Copy Terminal Resume Command'), findsNothing);
    expect(find.byTooltip('Stop RPC'), findsNothing);

    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    expect(find.text('Copy Terminal Resume Command'), findsOneWidget);
    expect(find.text('Rename session'), findsOneWidget);
    expect(find.text('Move to Saved'), findsOneWidget);
    expect(find.text('Stop RPC'), findsNothing);
  });
  test('session titles fall back through name, folder and preview', () {
    SessionSummary build({
      String? name,
      String cwd = '/home/me/project',
      String? lastPreview,
    }) => SessionSummary(
      machineId: 'machine-1',
      machineHostname: 'workstation',
      id: 's-$cwd-$name',
      name: name,
      cwd: cwd,
      source: SessionSource.saved,
      status: SessionStatus.stopped,
      messageCount: 2,
      lastPreview: lastPreview,
      updatedAt: '2026-01-01T00:00:00Z',
    );

    // An explicit Pi name always wins, even over a folder basename.
    expect(
      build(name: 'refactor', cwd: '/home/me/other').displayTitle,
      'refactor',
    );
    expect(build(name: '  ').displayTitle, 'project');
    expect(build(name: 'x', cwd: '/home/me/other').hasExplicitName, isTrue);

    // Path-less sessions never render a bare `.`.
    expect(build(name: null, cwd: '.').displayTitle, isNot('.'));
    expect(build(name: null, cwd: '').displayTitle, 'Untitled session');
    expect(
      build(cwd: '.', lastPreview: '  hello   there ').displayTitle,
      'hello there',
    );

    // Windows paths and trailing separators still resolve to a basename.
    expect(
      build(name: null, cwd: r'C:\Users\me\pi--mesh\').displayTitle,
      'pi--mesh',
    );

    // Previews are collapsed to a clean one-line subtitle.
    expect(
      build(lastPreview: ' line one\n\n line   two ').subtitle,
      'line one line two',
    );
    expect(build(lastPreview: '   ').subtitle, isNull);
    expect(build().subtitle, isNull);
  });

  testWidgets(
    'compact chats tab uses one 40px header row and a slim switcher strip',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = MeshController();
      addTearDown(controller.dispose);
      controller.debugSeedSessions('machine-1', 'workstation', [
        _sessionJson(
          id: 'saved-1',
          name: 'refactor',
          sessionFile: '/tmp/saved-1.jsonl',
        ),
      ]);
      controller.openSessionPane('machine-1', 'saved-1');

      await tester.pumpWidget(PiMeshApp(controller: controller));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chats'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);

      // The pane header is a single ~46px row with roomy touch targets.
      final header = find.byKey(const ValueKey('session-pane-header'));
      expect(header, findsOneWidget);
      expect(tester.getSize(header).height, lessThanOrEqualTo(48));
      expect(
        find.descendant(of: header, matching: find.text('refactor')),
        findsOneWidget,
      );
      // The working directory is no longer a second header line.
      expect(find.text('/home/me/refactor'), findsNothing);
      // A single row keeps Close plus the ⋯ secondary-action menu; Abort is
      // only shown while the session is actually working.
      expect(find.byTooltip('Abort'), findsNothing);
      expect(find.byTooltip('More actions'), findsOneWidget);
      expect(find.byTooltip('Close Pane'), findsOneWidget);
      expect(find.byTooltip('Copy Terminal Resume Command'), findsNothing);
      expect(find.byTooltip('Stop RPC'), findsNothing);

      await tester.tap(find.byTooltip('More actions'));
      await tester.pumpAndSettle();
      expect(find.text('Copy Terminal Resume Command'), findsOneWidget);
      // Saved sessions can be renamed, but cannot be moved back to Saved.
      expect(find.text('Rename session'), findsOneWidget);
      expect(find.text('Move to Saved'), findsNothing);
      expect(find.text('Stop RPC'), findsNothing);
      await tester.tapAt(const Offset(20, 300));
      await tester.pumpAndSettle();

      // The amber resume banner is gone; the composer hint carries it.
      expect(
        find.text('Sending will resume this Pi session remotely.'),
        findsNothing,
      );
      expect(find.text('Resume with a prompt...'), findsOneWidget);

      // Chat switcher strip stays available but slim.
      final strip = find.byKey(const ValueKey('chat-switcher-strip'));
      expect(strip, findsOneWidget);
      expect(tester.getSize(strip).height, 38);
    },
  );

  testWidgets('switcher strip swaps the open chat in one tap', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 's1', name: 'alpha', source: 'rpc', status: 'idle'),
      _sessionJson(id: 's2', name: 'beta', source: 'rpc', status: 'idle'),
    ]);
    controller.openSessionPane('machine-1', 's1');
    controller.openSessionPane('machine-1', 's2');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    final header = find.byKey(const ValueKey('session-pane-header'));
    expect(
      find.descendant(of: header, matching: find.text('beta')),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('chat-switcher-strip')),
        matching: find.text('alpha'),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: header, matching: find.text('alpha')),
      findsOneWidget,
    );
  });

  testWidgets('chat opens at the newest message and keeps up with new ones', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(
        id: 'live-1',
        name: 'refactor',
        messageCount: 40,
        source: 'rpc',
        status: 'working',
        sessionFile: '/tmp/live-1.jsonl',
      ),
    ]);
    controller.debugSeedMessages('machine-1', 'live-1', _chatMessages(40));
    controller.openSessionPane('machine-1', 'live-1');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    // Opening the pane lands straight on the newest message.
    expect(find.text('Message 40'), findsOneWidget);
    expect(find.text('Message 1'), findsNothing);
    expect(find.byKey(const ValueKey('jump-to-bottom')), findsNothing);

    // A streaming / arriving message keeps the pinned view at the bottom.
    controller.debugSeedMessages('machine-1', 'live-1', _chatMessages(41));
    await tester.pumpAndSettle();
    expect(find.text('Message 41'), findsOneWidget);
    expect(find.byKey(const ValueKey('jump-to-bottom')), findsNothing);
  });

  testWidgets(
    'scrolling up pauses auto-scroll and shows the jump-to-bottom button',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = MeshController();
      addTearDown(controller.dispose);
      controller.debugSeedSessions('machine-1', 'workstation', [
        _sessionJson(
          id: 'live-1',
          name: 'refactor',
          messageCount: 40,
          source: 'rpc',
          status: 'working',
        ),
      ]);
      controller.debugSeedMessages('machine-1', 'live-1', _chatMessages(40));
      controller.openSessionPane('machine-1', 'live-1');

      await tester.pumpWidget(PiMeshApp(controller: controller));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chats'));
      await tester.pumpAndSettle();

      final transcript = find.descendant(
        of: find.byType(SessionPane),
        matching: find.byType(ListView),
      );
      expect(transcript, findsOneWidget);
      expect(find.text('Message 40'), findsOneWidget);

      // Scroll up into the history: auto-scroll pauses and the floating
      // jump button appears.
      await tester.drag(transcript, const Offset(0, 900));
      await tester.pumpAndSettle();
      final jumpButton = find.byKey(const ValueKey('jump-to-bottom'));
      expect(jumpButton, findsOneWidget);
      expect(find.byTooltip('Jump to latest'), findsOneWidget);
      expect(find.text('Message 40'), findsNothing);

      // New messages do not yank the reader back down.
      controller.debugSeedMessages('machine-1', 'live-1', _chatMessages(42));
      await tester.pumpAndSettle();
      expect(jumpButton, findsOneWidget);
      expect(find.text('Message 42'), findsNothing);

      // Tapping the button glides to the bottom and resumes auto-scroll.
      await tester.tap(jumpButton);
      await tester.pumpAndSettle();
      expect(find.text('Message 42'), findsOneWidget);
      expect(jumpButton, findsNothing);

      controller.debugSeedMessages('machine-1', 'live-1', _chatMessages(43));
      await tester.pumpAndSettle();
      expect(find.text('Message 43'), findsOneWidget);
      expect(jumpButton, findsNothing);
    },
  );

  testWidgets('no jump button while the transcript fits on screen', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 'live-1', name: 'tiny', source: 'rpc', status: 'idle'),
    ]);
    controller.debugSeedMessages('machine-1', 'live-1', _chatMessages(2));
    controller.openSessionPane('machine-1', 'live-1');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    expect(find.text('Message 2'), findsOneWidget);
    expect(find.byKey(const ValueKey('jump-to-bottom')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('drafts survive chat swaps and persist across restarts', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 's1', name: 'alpha', source: 'rpc', status: 'idle'),
      _sessionJson(id: 's2', name: 'beta', source: 'rpc', status: 'idle'),
    ]);
    controller.openSessionPane('machine-1', 's1');
    controller.openSessionPane('machine-1', 's2');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    final composerFinder = find.descendant(
      of: find.byType(SessionPane),
      matching: find.byType(TextField),
    );
    TextField composer() => tester.widget<TextField>(composerFinder);

    expect(composer().controller!.text, isEmpty);
    await tester.enterText(composerFinder, 'beta draft');
    await tester.pump();
    expect(controller.draftFor('machine-1', 's2'), 'beta draft');

    // Switching to alpha shows alpha's own (empty) draft...
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('chat-switcher-strip')),
        matching: find.text('alpha'),
      ),
    );
    await tester.pumpAndSettle();
    expect(composer().controller!.text, isEmpty);

    await tester.enterText(composerFinder, 'alpha draft');
    await tester.pump();
    expect(controller.draftFor('machine-1', 's1'), 'alpha draft');

    // ...and switching back restores beta's unsent text.
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('chat-switcher-strip')),
        matching: find.text('beta'),
      ),
    );
    await tester.pumpAndSettle();
    expect(composer().controller!.text, 'beta draft');

    // Drafts are persisted, so a fresh controller after an app restart
    // restores both chats.
    await controller.flushDrafts();
    final restored = MeshController();
    addTearDown(restored.dispose);
    await restored.init();
    expect(restored.draftFor('machine-1', 's2'), 'beta draft');
    expect(restored.draftFor('machine-1', 's1'), 'alpha draft');

    // Sending clears the draft.
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(composer().controller!.text, isEmpty);
    expect(controller.draftFor('machine-1', 's2'), isEmpty);
  });

  testWidgets('chat switcher chips no longer have a close button', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 's1', name: 'alpha', source: 'rpc', status: 'idle'),
      _sessionJson(id: 's2', name: 'beta', source: 'rpc', status: 'idle'),
    ]);
    controller.openSessionPane('machine-1', 's1');
    controller.openSessionPane('machine-1', 's2');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    final strip = find.byKey(const ValueKey('chat-switcher-strip'));
    expect(strip, findsOneWidget);
    expect(
      find.descendant(of: strip, matching: find.byIcon(Icons.close)),
      findsNothing,
    );
    expect(find.byTooltip('Close chat'), findsNothing);
    // Chat windows still carry their own close control.
    expect(find.byTooltip('Close Pane'), findsOneWidget);
  });

  testWidgets(
    'inline images render in bubbles and tool cards with a lightbox',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = MeshController();
      addTearDown(controller.dispose);
      controller.debugSeedSessions('machine-1', 'workstation', [
        _sessionJson(
          id: 'live-1',
          name: 'screens',
          source: 'rpc',
          status: 'idle',
        ),
      ]);
      controller.debugSeedMessages('machine-1', 'live-1', [
        <String, dynamic>{
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Look at this'},
            {'type': 'image', 'data': _onePixelPng, 'mimeType': 'image/png'},
          ],
        },
        <String, dynamic>{
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'Captured the simulator.'},
            {
              'type': 'toolCall',
              'id': 'tool-1',
              'name': 'screenshot',
              'arguments': {},
            },
          ],
        },
        <String, dynamic>{
          'role': 'toolResult',
          'toolCallId': 'tool-1',
          'content': [
            {'type': 'text', 'text': 'saved to /tmp/shot.png'},
            {'type': 'image', 'data': _onePixelPng, 'mimeType': 'image/png'},
          ],
        },
      ]);
      controller.openSessionPane('machine-1', 'live-1');

      await tester.pumpWidget(PiMeshApp(controller: controller));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chats'));
      await tester.pumpAndSettle();

      // One image in the user bubble, one attached to the tool card and visible
      // even though the tool output itself is collapsed.
      expect(find.byType(Image), findsNWidgets(2));

      await tester.tap(find.byType(Image).first);
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(
        find.byKey(const ValueKey('image-lightbox-close')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('image-lightbox-close')));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);

      // A photo-only prompt immediately appears in the optimistic user bubble.
      controller.sendPrompt(
        'machine-1',
        'live-1',
        '',
        images: [ImageBlock(data: _onePixelPng, mimeType: 'image/png')],
      );
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNWidgets(3));
    },
  );

  testWidgets('new session dialog autofills the remote home directory', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = _FakeMeshController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder:
                (context) => Center(
                  child: FilledButton(
                    onPressed: () => showNewSessionDialog(context, controller),
                    child: const Text('Open new session'),
                  ),
                ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open new session'));
    await tester.pumpAndSettle();

    // No path is sent for the first lookup; the daemon resolves the remote
    // home directory and the text box is filled with it.
    expect(controller.lastRequestedPath, isNull);
    TextField pathField() =>
        tester.widget<TextField>(find.byType(TextField).first);
    expect(pathField().controller!.text, '/home/remote');
    expect(find.text('projects'), findsOneWidget);

    // Tapping a directory browses into it and reveals the Up chip.
    await tester.tap(find.text('projects'));
    await tester.pumpAndSettle();
    expect(controller.lastRequestedPath, '/home/remote/projects');
    expect(pathField().controller!.text, '/home/remote/projects');
    expect(find.text('Up'), findsOneWidget);

    await tester.tap(find.byType(ActionChip));
    await tester.pumpAndSettle();
    expect(pathField().controller!.text, '/home/remote');
    expect(find.text('Up'), findsNothing);

    // There is no folder-icon "browse" button next to the text box.
    expect(find.byTooltip('Browse directories'), findsNothing);
    expect(find.byIcon(Icons.folder_open), findsNothing);
  });

  testWidgets('rename dialog prefills, saves and cancels', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    String? result = 'sentinel';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder:
                (context) => Center(
                  child: FilledButton(
                    onPressed: () async {
                      result = await showRenameSessionDialog(
                        context,
                        currentName: 'old-name',
                      );
                    },
                    child: const Text('Open rename'),
                  ),
                ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open rename'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('rename-session-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'old-name');
    expect(find.text('Cancel'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);

    // Enter submits the trimmed name.
    await tester.enterText(field, '  new-name  ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(result, 'new-name');
    expect(find.text('Rename Session'), findsNothing);

    // The Save button does the same.
    result = 'sentinel';
    await tester.tap(find.text('Open rename'));
    await tester.pumpAndSettle();
    await tester.enterText(field, 'saved-from-button');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result, 'saved-from-button');

    // Cancel discards the edit.
    result = 'sentinel';
    await tester.tap(find.text('Open rename'));
    await tester.pumpAndSettle();
    await tester.enterText(field, 'discarded');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(result, isNull);
  });

  testWidgets('RPC and TUI chat headers rename and move sessions to Saved', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 'rpc-1', name: 'alpha', source: 'rpc', status: 'idle'),
      _sessionJson(id: 'tui-1', name: 'beta', source: 'tui', status: 'idle'),
    ]);
    controller.openSessionPane('machine-1', 'rpc-1');
    controller.openSessionPane('machine-1', 'tui-1');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    final sent = <Map<String, dynamic>>[];
    controller.debugSendObserver = (machineId, payload) {
      expect(machineId, 'machine-1');
      sent.add(payload);
    };

    // The TUI session is active; its menu offers both live-only actions.
    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    expect(find.text('Rename session'), findsOneWidget);
    expect(find.text('Move to Saved'), findsOneWidget);
    await tester.tap(find.text('Move to Saved'));
    await tester.pumpAndSettle();
    expect(find.text('Moving session to Saved...'), findsOneWidget);
    expect(
      sent,
      contains(equals({'type': 'stop_session', 'session_id': 'tui-1'})),
    );

    // Switch to the RPC session: same actions, and Rename dispatches the
    // rename_session command with the typed name.
    sent.clear();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('chat-switcher-strip')),
        matching: find.text('alpha'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    expect(find.text('Rename session'), findsOneWidget);
    expect(find.text('Move to Saved'), findsOneWidget);
    await tester.tap(find.text('Rename session'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('rename-session-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'alpha');
    await tester.enterText(field, 'alpha-renamed');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Renamed session to "alpha-renamed"'), findsOneWidget);
    expect(
      sent,
      contains(
        equals({
          'type': 'rename_session',
          'session_id': 'rpc-1',
          'name': 'alpha-renamed',
        }),
      ),
    );

    sent.clear();
    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to Saved'));
    await tester.pumpAndSettle();
    expect(
      sent,
      contains(equals({'type': 'stop_session', 'session_id': 'rpc-1'})),
    );
  });

  testWidgets('Saved chat headers rename without offering Move to Saved', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(
        id: 'saved-1',
        name: 'refactor',
        sessionFile: '/tmp/saved-1.jsonl',
      ),
    ]);
    controller.openSessionPane('machine-1', 'saved-1');

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();

    final sent = <Map<String, dynamic>>[];
    controller.debugSendObserver = (_, payload) => sent.add(payload);

    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    expect(find.text('Rename session'), findsOneWidget);
    // Moving a Saved transcript to Saved is meaningless, so it stays hidden.
    expect(find.text('Move to Saved'), findsNothing);

    await tester.tap(find.text('Rename session'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('rename-session-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'refactor');
    await tester.enterText(field, 'saved-renamed');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.text('Renamed session to "saved-renamed"'), findsOneWidget);
    expect(
      sent,
      contains(
        equals({
          'type': 'rename_session',
          'session_id': 'saved-1',
          'name': 'saved-renamed',
        }),
      ),
    );
  });

  testWidgets('Saved Live Wall tiles rename without offering Move to Saved', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = _FakeMeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 'saved-1', name: 'notes'),
    ]);

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();

    final menu = find.byKey(const ValueKey('session-menu-saved-1'));
    expect(menu, findsOneWidget);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Move to Saved'), findsNothing);

    final sent = <Map<String, dynamic>>[];
    controller.debugSendObserver = (_, payload) => sent.add(payload);

    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('rename-session-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'notes');
    await tester.enterText(field, 'notes-wall');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(
      sent,
      contains(
        equals({
          'type': 'rename_session',
          'session_id': 'saved-1',
          'name': 'notes-wall',
        }),
      ),
    );
  });

  testWidgets('Live Wall cards expose Rename and Move to Saved', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // A paired machine is required for the Live Wall (unlike the sidebar,
    // tests seed sessions without opening a socket).
    final controller = _FakeMeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 'rpc-1', name: 'alpha', source: 'rpc', status: 'idle'),
      _sessionJson(id: 'tui-1', name: 'beta', source: 'tui', status: 'idle'),
    ]);

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();

    // No chat is open: both actions are reachable straight from the cards.
    expect(find.byKey(const ValueKey('session-menu-rpc-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('session-menu-tui-1')), findsOneWidget);

    final sent = <Map<String, dynamic>>[];
    controller.debugSendObserver = (_, payload) => sent.add(payload);

    await tester.tap(find.byKey(const ValueKey('session-menu-rpc-1')));
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Move to Saved'), findsOneWidget);
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('rename-session-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'alpha');
    await tester.enterText(field, 'alpha-wall');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      sent,
      contains(
        equals({
          'type': 'rename_session',
          'session_id': 'rpc-1',
          'name': 'alpha-wall',
        }),
      ),
    );

    sent.clear();
    await tester.tap(find.byKey(const ValueKey('session-menu-tui-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to Saved'));
    await tester.pumpAndSettle();
    expect(find.text('Moving session to Saved...'), findsOneWidget);
    expect(
      sent,
      contains(equals({'type': 'stop_session', 'session_id': 'tui-1'})),
    );
  });

  testWidgets('wide sidebar items expose the session action menu', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = MeshController();
    addTearDown(controller.dispose);
    controller.debugSeedSessions('machine-1', 'workstation', [
      _sessionJson(id: 'rpc-1', name: 'alpha', source: 'rpc', status: 'idle'),
      _sessionJson(id: 'saved-1', name: 'notes'),
    ]);

    await tester.pumpWidget(PiMeshApp(controller: controller));
    await tester.pumpAndSettle();

    // Both sidebar items carry the menu; Move to Saved stays live-only.
    expect(find.byTooltip('Session actions'), findsNWidgets(2));

    final sent = <Map<String, dynamic>>[];
    controller.debugSendObserver = (_, payload) => sent.add(payload);

    await tester.tap(find.byKey(const ValueKey('session-menu-saved-1')));
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Move to Saved'), findsNothing);
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('rename-session-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'notes');
    await tester.enterText(field, 'notes-renamed');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      sent,
      contains(
        equals({
          'type': 'rename_session',
          'session_id': 'saved-1',
          'name': 'notes-renamed',
        }),
      ),
    );

    // The live item keeps both actions.
    await tester.tap(find.byKey(const ValueKey('session-menu-rpc-1')));
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Move to Saved'), findsOneWidget);
  });

  test(
    'MeshController dispatches rename_session and stop_session payloads',
    () {
      final controller = MeshController();
      addTearDown(controller.dispose);
      final sent = <Map<String, dynamic>>[];
      controller.debugSendObserver = (machineId, payload) {
        expect(machineId, 'machine-1');
        sent.add(payload);
      };

      controller.renameSession('machine-1', 'session-1', 'new name');
      controller.stopSession('machine-1', 'session-2');

      expect(sent, [
        {
          'type': 'rename_session',
          'session_id': 'session-1',
          'name': 'new name',
        },
        {'type': 'stop_session', 'session_id': 'session-2'},
      ]);
    },
  );
}

const _onePixelPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
    '+A8AAwMCAO+/p9sAAAAASUVORK5CYII=';

class _FakeMeshController extends MeshController {
  String? lastRequestedPath;

  @override
  Future<void> init() async {}

  @override
  List<PairedMachine> get machines => const [
    PairedMachine(
      machineId: 'machine-1',
      hostname: 'remote',
      url: 'wss://remote.example',
      deviceToken: 'token',
      os: 'linux',
    ),
  ];

  @override
  bool isMachineConnected(String machineId) => true;

  @override
  Future<DirListing> listDirs(String machineId, {String? path}) async {
    lastRequestedPath = path;
    final target = path?.trim() ?? '';
    if (target.isEmpty || target == '/home/remote') {
      return const DirListing(
        path: '/home/remote',
        entries: ['/home/remote/projects', '/home/remote/shots'],
      );
    }
    if (target == '/home/remote/projects') {
      return const DirListing(
        path: '/home/remote/projects',
        entries: ['/home/remote/projects/app'],
      );
    }
    return DirListing(path: target, entries: const []);
  }
}
