import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'mesh_controller.dart';
import 'models.dart';
import 'widgets/dialogs.dart';
import 'widgets/session_pane.dart';

void main() {
  runApp(const PiMeshApp());
}

class PiMeshApp extends StatefulWidget {
  const PiMeshApp({super.key, this.controller});

  final MeshController? controller;

  @override
  State<PiMeshApp> createState() => _PiMeshAppState();
}

class _PiMeshAppState extends State<PiMeshApp> {
  late final bool _ownsController = widget.controller == null;
  late final MeshController _controller = widget.controller ?? MeshController();

  @override
  void initState() {
    super.initState();
    unawaited(_controller.init());
  }

  @override
  void dispose() {
    if (_ownsController) _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'pi--mesh',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: _buildMeshTheme(),
      theme: _buildMeshTheme(),
      home: MeshHome(controller: _controller),
    );
  }
}

ThemeData _buildMeshTheme() {
  const seed = Color(0xFF8C7BFF);
  final base = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: Brightness.dark,
  );
  final scheme = base.copyWith(
    primary: const Color(0xFFA99BFF),
    onPrimary: const Color(0xFF171129),
    primaryContainer: const Color(0xFF332B63),
    onPrimaryContainer: const Color(0xFFE8E2FF),
    secondary: const Color(0xFF66E0C2),
    tertiary: const Color(0xFFFFC46B),
    surface: const Color(0xFF0D1016),
    onSurface: const Color(0xFFE7E9F0),
    surfaceContainerHigh: const Color(0xFF151923),
    surfaceContainerHighest: const Color(0xFF1C2130),
    outlineVariant: const Color(0xFF2A3040),
    error: const Color(0xFFFF7A8A),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: const Color(0xFF07090D),
    dividerColor: scheme.outlineVariant,
    appBarTheme: AppBarTheme(
      backgroundColor: const Color(0xFF0A0C11),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      titleTextStyle: TextStyle(
        color: scheme.onSurface,
        fontSize: 17,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.2,
      ),
    ),
    cardTheme: CardThemeData(
      color: scheme.surfaceContainerHigh,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: scheme.surfaceContainerHighest,
      isDense: true,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: scheme.outlineVariant),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: scheme.outlineVariant),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: scheme.primary),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        side: WidgetStatePropertyAll(BorderSide(color: scheme.outlineVariant)),
      ),
    ),
    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      backgroundColor: const Color(0xFF0A0C11),
      selectedItemColor: scheme.primary,
      unselectedItemColor: scheme.onSurfaceVariant,
      type: BottomNavigationBarType.fixed,
      elevation: 0,
      selectedLabelStyle: const TextStyle(fontWeight: FontWeight.w700),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.surfaceContainerHighest,
      contentTextStyle: TextStyle(color: scheme.onSurface),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.primary,
      foregroundColor: scheme.onPrimary,
      elevation: 2,
    ),
  );
}

class MeshHome extends StatefulWidget {
  const MeshHome({super.key, required this.controller});

  final MeshController controller;

  @override
  State<MeshHome> createState() => _MeshHomeState();
}

class _MeshHomeState extends State<MeshHome> {
  int _tabIndex = 0;

  MeshController get _controller => widget.controller;

  Future<void> _pairMachine() async {
    final machine = await showPairMachineDialog(context, _controller);
    if (!mounted || machine == null) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Paired ${machine.hostname}')));
  }

  Future<void> _newSession() async {
    final summary = await showNewSessionDialog(context, _controller);
    if (!mounted || summary == null) return;
    _controller.openSessionPane(summary.machineId, summary.id);
    setState(() => _tabIndex = 1);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Started ${summary.displayTitle}')));
  }

  Future<void> _linkMachines() async {
    await showLinkMachinesDialog(context, _controller);
  }

  void _openSession(SessionSummary session) {
    _controller.openSessionPane(session.machineId, session.id);
    setState(() => _tabIndex = 1);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth >= 800) {
              return _WideLayout(
                controller: _controller,
                onPair: _pairMachine,
                onLink: _linkMachines,
                onNewSession: _newSession,
                onOpenSession: _openSession,
              );
            }
            return _CompactLayout(
              controller: _controller,
              tabIndex: _tabIndex,
              onTabChanged: (index) => setState(() => _tabIndex = index),
              onPair: _pairMachine,
              onLink: _linkMachines,
              onNewSession: _newSession,
              onOpenSession: _openSession,
            );
          },
        );
      },
    );
  }
}

class _WideLayout extends StatelessWidget {
  const _WideLayout({
    required this.controller,
    required this.onPair,
    required this.onLink,
    required this.onNewSession,
    required this.onOpenSession,
  });

  final MeshController controller;
  final VoidCallback onPair;
  final VoidCallback onLink;
  final VoidCallback onNewSession;
  final ValueChanged<SessionSummary> onOpenSession;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          SizedBox(
            width: 336,
            child: _Sidebar(
              controller: controller,
              onPair: onPair,
              onLink: onLink,
              onNewSession: onNewSession,
              onOpenSession: onOpenSession,
            ),
          ),
          VerticalDivider(
            width: 1,
            thickness: 1,
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
          Expanded(
            child: _Workspace(
              controller: controller,
              onPair: onPair,
              onNewSession: onNewSession,
            ),
          ),
        ],
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.controller,
    required this.onPair,
    required this.onLink,
    required this.onNewSession,
    required this.onOpenSession,
  });

  final MeshController controller;
  final VoidCallback onPair;
  final VoidCallback onLink;
  final VoidCallback onNewSession;
  final ValueChanged<SessionSummary> onOpenSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final machines = controller.machines;
    final live = controller.liveSessions;
    final saved = controller.savedSessions;
    final hiddenSaved = controller.hiddenSavedSessions.length;

    return Container(
      color: colors.surface,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
            child: Row(
              children: [
                const _BrandMark(),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'pi--mesh',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.2,
                        ),
                      ),
                      Text(
                        'multi-machine Pi console',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                _OnlineSummary(controller: controller),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              children: [
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: onPair,
                    icon: const Icon(Icons.add_link, size: 18),
                    label: const Text('Pair Machine'),
                  ),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: machines.length >= 2 ? onLink : null,
                    icon: const Icon(Icons.hub_outlined, size: 17),
                    label: const Text('Link Machines'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
              children: [
                _SectionHeader(
                  title: 'Machines',
                  count: machines.length,
                  trailing:
                      machines.isEmpty
                          ? null
                          : IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: 'Refresh linked peers',
                            onPressed: controller.refreshAllPeers,
                            icon: const Icon(Icons.sync, size: 17),
                          ),
                ),
                if (machines.isEmpty)
                  _EmptyHint(
                    icon: Icons.devices_other,
                    text:
                        'No machines paired yet. Tap Pair Machine to get started.',
                  )
                else
                  for (final machine in machines)
                    _MachineTile(controller: controller, machine: machine),
                const SizedBox(height: 12),
                _SectionHeader(
                  title: 'Active Sessions',
                  count: live.length,
                  trailing: IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: 'New remote session',
                    onPressed: onNewSession,
                    icon: const Icon(Icons.add, size: 19),
                  ),
                ),
                if (live.isEmpty)
                  _EmptyHint(
                    icon: Icons.bolt_outlined,
                    text: 'No live sessions. Start one with +.',
                  )
                else
                  for (final session in live)
                    _SessionTile(
                      controller: controller,
                      session: session,
                      onOpen: () => onOpenSession(session),
                      trailing: _SessionMenuButton(
                        controller: controller,
                        session: session,
                        compact: true,
                      ),
                    ),
                const SizedBox(height: 12),
                _SectionHeader(
                  title: 'Saved Sessions',
                  count: saved.length,
                  trailing:
                      hiddenSaved == 0
                          ? null
                          : _SavedFilterChip(
                            count: hiddenSaved,
                            active: controller.showSubagentSessions,
                            onTap: controller.toggleSavedSessionFilter,
                          ),
                ),
                if (saved.isEmpty)
                  _EmptyHint(
                    icon: Icons.history,
                    text:
                        hiddenSaved > 0 && !controller.showSubagentSessions
                            ? 'Saved subagent and empty sessions are hidden. Use Subagents ($hiddenSaved) to show them.'
                            : 'Saved Pi sessions will appear here.',
                  )
                else
                  for (final session in saved)
                    _SessionTile(
                      controller: controller,
                      session: session,
                      onOpen: () => onOpenSession(session),
                      trailing: _SessionMenuButton(
                        controller: controller,
                        session: session,
                        compact: true,
                      ),
                    ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Workspace extends StatelessWidget {
  const _Workspace({
    required this.controller,
    required this.onPair,
    required this.onNewSession,
  });

  final MeshController controller;
  final VoidCallback onPair;
  final VoidCallback onNewSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final panes = controller.openPanes;

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(18, 12, 14, 12),
          decoration: BoxDecoration(
            color: colors.surface.withValues(alpha: 0.55),
            border: Border(bottom: BorderSide(color: colors.outlineVariant)),
          ),
          child: Row(
            children: [
              Icon(
                Icons.dashboard_customize_outlined,
                size: 19,
                color: colors.primary,
              ),
              const SizedBox(width: 8),
              Text(
                'Workspace',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${panes.length} open',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              Text(
                'Columns',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 8),
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment<int>(
                    value: 1,
                    icon: Icon(Icons.crop_square, size: 15),
                    label: Text('1'),
                  ),
                  ButtonSegment<int>(
                    value: 2,
                    icon: Icon(Icons.view_column_outlined, size: 15),
                    label: Text('2'),
                  ),
                  ButtonSegment<int>(
                    value: 3,
                    icon: Icon(Icons.view_week_outlined, size: 15),
                    label: Text('3'),
                  ),
                ],
                selected: {controller.desktopColumns},
                onSelectionChanged: (selection) {
                  controller.setDesktopColumns(selection.first);
                },
              ),
            ],
          ),
        ),
        Expanded(
          child:
              panes.isEmpty
                  ? (controller.machines.isEmpty
                      ? _OnboardingCard(onPair: onPair)
                      : _WorkspaceEmpty(onNewSession: onNewSession))
                  : LayoutBuilder(
                    builder: (context, constraints) {
                      final columns = controller.desktopColumns;
                      final rows = (panes.length / columns).ceil();
                      final gap = 12.0;
                      final cellHeight =
                          rows == 1 ? constraints.maxHeight : 430.0;
                      return GridView.builder(
                        padding: const EdgeInsets.all(14),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: columns,
                          crossAxisSpacing: gap,
                          mainAxisSpacing: gap,
                          mainAxisExtent: cellHeight,
                        ),
                        itemCount: panes.length,
                        itemBuilder: (context, index) {
                          final ref = panes[index];
                          return SessionPane(
                            key: ValueKey(ref.key),
                            controller: controller,
                            machineId: ref.machineId,
                            sessionId: ref.sessionId,
                          );
                        },
                      );
                    },
                  ),
        ),
      ],
    );
  }
}

class _WorkspaceEmpty extends StatelessWidget {
  const _WorkspaceEmpty({required this.onNewSession});

  final VoidCallback onNewSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: colors.primaryContainer.withValues(alpha: 0.4),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.space_dashboard_outlined,
                size: 34,
                color: colors.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Your workspace is empty',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Open a live or saved session from the sidebar, or start a new remote Pi session.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onNewSession,
              icon: const Icon(Icons.add_comment_outlined, size: 18),
              label: const Text('New Remote Session'),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactLayout extends StatelessWidget {
  const _CompactLayout({
    required this.controller,
    required this.tabIndex,
    required this.onTabChanged,
    required this.onPair,
    required this.onLink,
    required this.onNewSession,
    required this.onOpenSession,
  });

  final MeshController controller;
  final int tabIndex;
  final ValueChanged<int> onTabChanged;
  final VoidCallback onPair;
  final VoidCallback onLink;
  final VoidCallback onNewSession;
  final ValueChanged<SessionSummary> onOpenSession;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Row(
          children: [
            _BrandMark(size: 28),
            SizedBox(width: 9),
            Text('pi--mesh'),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Pair machine',
            onPressed: onPair,
            icon: const Icon(Icons.add_link),
          ),
          IconButton(
            tooltip: 'Link machines',
            onPressed: controller.machines.length >= 2 ? onLink : null,
            icon: const Icon(Icons.hub_outlined),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: IndexedStack(
        index: tabIndex,
        children: [
          _LiveWallTab(
            controller: controller,
            onPair: onPair,
            onOpenSession: onOpenSession,
          ),
          _ChatsTab(
            controller: controller,
            onPair: onPair,
            onNewSession: onNewSession,
          ),
          _MachinesTab(controller: controller, onPair: onPair, onLink: onLink),
        ],
      ),
      floatingActionButton:
          tabIndex == 0
              ? FloatingActionButton.extended(
                onPressed: onNewSession,
                icon: const Icon(Icons.add_comment_outlined),
                label: const Text('New Session'),
              )
              : null,
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: colors.outlineVariant)),
        ),
        child: BottomNavigationBar(
          currentIndex: tabIndex,
          onTap: onTabChanged,
          items: const [
            BottomNavigationBarItem(
              icon: Icon(Icons.dynamic_feed_outlined),
              activeIcon: Icon(Icons.dynamic_feed),
              label: 'Live Wall',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.forum_outlined),
              activeIcon: Icon(Icons.forum),
              label: 'Chats',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.devices_other_outlined),
              activeIcon: Icon(Icons.devices_other),
              label: 'Machines',
            ),
          ],
        ),
      ),
    );
  }
}

class _LiveWallTab extends StatelessWidget {
  const _LiveWallTab({
    required this.controller,
    required this.onPair,
    required this.onOpenSession,
  });

  final MeshController controller;
  final VoidCallback onPair;
  final ValueChanged<SessionSummary> onOpenSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final live = controller.liveSessions;
    final saved = controller.savedSessions;
    final hiddenSaved = controller.hiddenSavedSessions.length;
    final online =
        controller.machines
            .where((m) => controller.isMachineConnected(m.machineId))
            .length;

    if (controller.machines.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 100),
        children: [_OnboardingCard(onPair: onPair)],
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 100),
      children: [
        Row(
          children: [
            Expanded(
              child: _StatCard(
                label: 'Live sessions',
                value: '${live.length}',
                icon: Icons.bolt,
                color: colors.primary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _StatCard(
                label: 'Machines online',
                value: '$online/${controller.machines.length}',
                icon: Icons.dns_outlined,
                color: colors.secondary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _StatCard(
                label: 'Needs input',
                value:
                    '${live.where((s) => s.status == SessionStatus.needsInput).length}',
                icon: Icons.front_hand_outlined,
                color: colors.tertiary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        _SectionHeader(title: 'Live Wall', count: live.length),
        const SizedBox(height: 4),
        if (live.isEmpty)
          _EmptyHint(
            icon: Icons.waves,
            text:
                'No live sessions right now. Start one from the + button or resume a saved session below.',
          )
        else
          for (final session in live)
            Padding(
              padding: const EdgeInsets.only(bottom: 9),
              child: _LiveSessionCard(
                controller: controller,
                session: session,
                onTap: () => onOpenSession(session),
              ),
            ),
        const SizedBox(height: 16),
        _SectionHeader(
          title: 'Saved Sessions',
          count: saved.length,
          trailing:
              hiddenSaved == 0
                  ? null
                  : _SavedFilterChip(
                    count: hiddenSaved,
                    active: controller.showSubagentSessions,
                    onTap: controller.toggleSavedSessionFilter,
                  ),
        ),
        const SizedBox(height: 4),
        if (saved.isEmpty)
          _EmptyHint(
            icon: Icons.history,
            text:
                hiddenSaved > 0 && !controller.showSubagentSessions
                    ? 'Saved subagent and empty sessions are hidden. Tap Subagents ($hiddenSaved) to reveal them.'
                    : 'No saved sessions yet. Resumed Pi chats will appear here.',
          )
        else
          for (final session in saved)
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: _SessionTile(
                controller: controller,
                session: session,
                onOpen: () => onOpenSession(session),
                trailing: _SessionMenuButton(
                  controller: controller,
                  session: session,
                  compact: true,
                ),
              ),
            ),
      ],
    );
  }
}

class _ChatsTab extends StatelessWidget {
  const _ChatsTab({
    required this.controller,
    required this.onPair,
    required this.onNewSession,
  });

  final MeshController controller;
  final VoidCallback onPair;
  final VoidCallback onNewSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final panes = controller.openPanes;
    final needsPairing = controller.machines.isEmpty;

    if (panes.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                needsPairing ? Icons.link : Icons.forum_outlined,
                size: 46,
                color: colors.onSurfaceVariant.withValues(alpha: 0.6),
              ),
              const SizedBox(height: 12),
              Text(
                needsPairing ? 'No machines paired yet' : 'No open chats',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 5),
              Text(
                needsPairing
                    ? 'Pair a machine to start chatting with Pi from this device.'
                    : 'Open a session from the Live Wall or start a new remote session.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: needsPairing ? onPair : onNewSession,
                icon: Icon(
                  needsPairing ? Icons.qr_code_2 : Icons.add_comment_outlined,
                ),
                label: Text(
                  needsPairing
                      ? 'Pair Your First Machine'
                      : 'New Remote Session',
                ),
              ),
            ],
          ),
        ),
      );
    }

    final activeIndex = controller.activeMobilePaneIndex.clamp(
      0,
      panes.length - 1,
    );
    final active = panes[activeIndex];

    return Column(
      children: [
        // Slim one-tap chat switcher: swapping chats never costs a tab trip.
        Container(
          key: const ValueKey('chat-switcher-strip'),
          height: 38,
          decoration: BoxDecoration(
            color: colors.surface.withValues(alpha: 0.55),
            border: Border(bottom: BorderSide(color: colors.outlineVariant)),
          ),
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            itemCount: panes.length,
            separatorBuilder: (context, index) => const SizedBox(width: 5),
            itemBuilder: (context, index) {
              final ref = panes[index];
              final session = controller.findSession(
                ref.machineId,
                ref.sessionId,
              );
              return _ChatSwitcherChip(
                title: session?.displayTitle ?? ref.sessionId,
                statusColor:
                    session == null
                        ? colors.onSurfaceVariant
                        : _statusColor(session, colors),
                selected: index == activeIndex,
                onSelect: () => controller.selectMobilePane(index),
              );
            },
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
            child: SessionPane(
              key: ValueKey(active.key),
              controller: controller,
              machineId: active.machineId,
              sessionId: active.sessionId,
              compact: true,
            ),
          ),
        ),
      ],
    );
  }
}

/// Slim single-tap chat switcher used by the mobile `Chats` tab.
class _ChatSwitcherChip extends StatelessWidget {
  const _ChatSwitcherChip({
    required this.title,
    required this.statusColor,
    required this.selected,
    required this.onSelect,
  });

  final String title;
  final Color statusColor;
  final bool selected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onSelect,
        borderRadius: BorderRadius.circular(15),
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color:
                selected
                    ? colors.primary.withValues(alpha: 0.18)
                    : colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color:
                  selected
                      ? colors.primary.withValues(alpha: 0.55)
                      : colors.outlineVariant.withValues(alpha: 0.6),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 132),
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color:
                        selected ? colors.onSurface : colors.onSurfaceVariant,
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MachinesTab extends StatelessWidget {
  const _MachinesTab({
    required this.controller,
    required this.onPair,
    required this.onLink,
  });

  final MeshController controller;
  final VoidCallback onPair;
  final VoidCallback onLink;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final machines = controller.machines;

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: onPair,
                icon: const Icon(Icons.add_link, size: 18),
                label: const Text('Pair Machine'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: machines.length >= 2 ? onLink : null,
                icon: const Icon(Icons.hub_outlined, size: 17),
                label: const Text('Link Machines'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        _SectionHeader(
          title: 'Paired Machines',
          count: machines.length,
          trailing: IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Refresh linked peers',
            onPressed: machines.isEmpty ? null : controller.refreshAllPeers,
            icon: const Icon(Icons.sync, size: 17),
          ),
        ),
        const SizedBox(height: 4),
        if (machines.isEmpty)
          _EmptyHint(
            icon: Icons.devices_other,
            text:
                'No machines paired. Tap Pair Machine and paste a pimesh:// link.',
          )
        else
          for (final machine in machines)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _MachineTile(
                controller: controller,
                machine: machine,
                large: true,
              ),
            ),
        const SizedBox(height: 18),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.tips_and_updates_outlined,
                size: 17,
                color: colors.tertiary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Machine-to-machine linking lets Pi sessions on both machines route messages to each other over Tailscale.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MachineTile extends StatelessWidget {
  const _MachineTile({
    required this.controller,
    required this.machine,
    this.large = false,
  });

  final MeshController controller;
  final PairedMachine machine;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final online = controller.isMachineConnected(machine.machineId);
    final piVersion = controller.machinePiVersion(machine.machineId);
    final error = controller.machineError(machine.machineId);
    final dotColor = online ? colors.secondary : colors.outline;
    final peers = controller.linkedPeers(machine.machineId);
    final loadingPeers = controller.isLoadingPeers(machine.machineId);
    final peerError = controller.peersError(machine.machineId);
    final showPeers = large || peers.isNotEmpty || loadingPeers;

    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: EdgeInsets.all(large ? 13 : 10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color:
              online
                  ? colors.secondary.withValues(alpha: 0.28)
                  : colors.outlineVariant,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: large ? 38 : 32,
            height: large ? 38 : 32,
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(
              _osIcon(machine.os),
              size: large ? 20 : 17,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        machine.hostname,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    machine.os,
                    piVersion == null ? 'Pi version unknown' : 'Pi $piVersion',
                    online ? 'online' : 'offline',
                  ].join('  -  '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
                if (showPeers) ...[
                  const SizedBox(height: 5),
                  _PeerBadges(
                    peers: peers,
                    loading: loadingPeers,
                    error: peerError,
                    maxVisible: large ? 4 : 3,
                    showEmptyHint: large,
                  ),
                ],
                if (large && error != null) ...[
                  const SizedBox(height: 3),
                  Text(
                    error,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colors.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Forget machine',
            onPressed: () => _confirmForget(context),
            icon: Icon(
              Icons.delete_outline,
              size: 17,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmForget(BuildContext context) async {
    final forget = await showDialog<bool>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Forget machine?'),
            content: Text(
              '${machine.hostname} will be removed from this device. You can pair it again later.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Forget'),
              ),
            ],
          ),
    );
    if (forget == true) {
      await controller.removeMachine(machine.machineId);
    }
  }
}

class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.session,
    required this.onOpen,
    this.controller,
    this.trailing,
  });

  final SessionSummary session;
  final VoidCallback onOpen;

  /// Owns the session actions offered by [trailing].
  final MeshController? controller;

  /// Extra control rendered before the chevron (e.g. the ⋯ session menu).
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final color = _statusColor(session, colors);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onOpen,
          borderRadius: BorderRadius.circular(10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            decoration: BoxDecoration(
              color:
                  session.isLive
                      ? colors.surfaceContainerHigh
                      : colors.surfaceContainerHigh.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.6),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        session.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (session.subtitle != null) ...[
                        const SizedBox(height: 1),
                        Text(
                          session.subtitle!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                            fontSize: 11.5,
                            height: 1.25,
                          ),
                        ),
                      ],
                      const SizedBox(height: 1),
                      Text(
                        '${session.machineHostname}  -  ${_sourceLabel(session.source)}  -  ${session.messageCount} msgs',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant.withValues(alpha: 0.8),
                          fontSize: 9.5,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                if (trailing != null) trailing!,
                Icon(
                  Icons.chevron_right,
                  size: 17,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LiveSessionCard extends StatelessWidget {
  const _LiveSessionCard({
    required this.controller,
    required this.session,
    required this.onTap,
  });

  final MeshController controller;
  final SessionSummary session;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final color = _statusColor(session, colors);
    final snippet =
        controller.liveSnippetFor(session.machineId, session.id) ??
        session.subtitle ??
        'Waiting for output...';

    return Material(
      key: ValueKey('live-session-card-${session.id}'),
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.fromLTRB(13, 11, 12, 12),
          decoration: BoxDecoration(
            color: colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withValues(alpha: 0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.dns_outlined,
                          size: 11,
                          color: colors.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          session.machineHostname,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  _StatusChip(label: _statusLabel(session), color: color),
                  const Spacer(),
                  _SessionMenuButton(controller: controller, session: session),
                  const SizedBox(width: 2),
                  Text(
                    _sourceLabel(session.source),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.arrow_forward_ios,
                    size: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                session.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                session.cwd,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontFamily: 'monospace',
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                decoration: BoxDecoration(
                  color: colors.surface.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    if (session.status == SessionStatus.working)
                      Padding(
                        padding: const EdgeInsets.only(right: 7),
                        child: SizedBox(
                          width: 11,
                          height: 11,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.7,
                            color: colors.primary,
                          ),
                        ),
                      ),
                    Expanded(
                      child: Text(
                        snippet,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _SessionMenuAction { rename, moveToSaved }

/// Compact `⋯` overflow menu for a session card or tile.
///
/// Lets a reader rename a chat straight from a list, without opening it first.
/// Rename works for Saved transcripts as well as live RPC/TUI sessions, while
/// Move to Saved is only offered for live ones.
class _SessionMenuButton extends StatelessWidget {
  const _SessionMenuButton({
    required this.controller,
    required this.session,
    this.compact = false,
  });

  final MeshController controller;
  final SessionSummary session;

  /// Tight 32px target for the dense sidebar tiles.
  final bool compact;

  Future<void> _rename(BuildContext context) async {
    final name = await showRenameSessionDialog(
      context,
      currentName: session.displayTitle,
    );
    if (name == null || !context.mounted) return;
    if (name == session.name?.trim()) return;
    controller.renameSession(session.machineId, session.id, name);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Renamed session to "$name"'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _moveToSaved(BuildContext context) {
    if (!session.isLive) return;
    controller.stopSession(session.machineId, session.id);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          key: const ValueKey('move-to-saved-snackbar'),
          content: const Text('Moving session to Saved...'),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final side = compact ? 32.0 : 34.0;
    return PopupMenuButton<_SessionMenuAction>(
      key: ValueKey('session-menu-${session.id}'),
      tooltip: 'Session actions',
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 240, maxWidth: 320),
      onSelected: (action) {
        switch (action) {
          case _SessionMenuAction.rename:
            _rename(context);
            break;
          case _SessionMenuAction.moveToSaved:
            _moveToSaved(context);
            break;
        }
      },
      itemBuilder:
          (context) => [
            PopupMenuItem<_SessionMenuAction>(
              value: _SessionMenuAction.rename,
              child: const Row(
                children: [
                  Icon(Icons.drive_file_rename_outline, size: 18),
                  SizedBox(width: 10),
                  Flexible(child: Text('Rename')),
                ],
              ),
            ),
            if (session.isLive)
              PopupMenuItem<_SessionMenuAction>(
                value: _SessionMenuAction.moveToSaved,
                child: const Row(
                  children: [
                    Icon(Icons.bedtime_outlined, size: 18),
                    SizedBox(width: 10),
                    Flexible(child: Text('Move to Saved')),
                  ],
                ),
              ),
          ],
      child: SizedBox(
        width: side,
        height: side,
        child: Icon(
          Icons.more_horiz,
          size: compact ? 18 : 20,
          color: colors.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.label,
    required this.value,
    required this.icon,
    required this.color,
  });

  final String label;
  final String value;
  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(height: 5),
          Text(
            value,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w800,
            ),
          ),
          Text(
            label,
            maxLines: 2,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.count, this.trailing});

  final String title;
  final int? count;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    title.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.8,
                    ),
                  ),
                ),
                if (count != null) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$count',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 6), trailing!],
        ],
      ),
    );
  }
}

class _OnboardingCard extends StatelessWidget {
  const _OnboardingCard({required this.onPair});

  final VoidCallback onPair;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Container(
            padding: const EdgeInsets.fromLTRB(22, 22, 22, 20),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  colors.surfaceContainerHigh,
                  colors.surface.withValues(alpha: 0.9),
                ],
              ),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: colors.primary.withValues(alpha: 0.25)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.32),
                  blurRadius: 28,
                  offset: const Offset(0, 12),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _BrandMark(size: 44),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Welcome to pi--mesh',
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.1,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            'Pair a machine and its live Pi sessions show up here, wherever you are.',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 22),
                const _OnboardingStep(
                  index: 1,
                  title: 'Run pi-mesh-daemon setup',
                  detail:
                      'Installs and starts the daemon on the machine you want to control.',
                ),
                const _OnboardingStep(
                  index: 2,
                  title: 'Scan or paste the pairing link',
                  detail:
                      'Run pi-mesh-daemon pair on that machine, then scan the QR code or paste the pimesh:// link.',
                ),
                const _OnboardingStep(
                  index: 3,
                  title: 'Start or resume any Pi chat',
                  detail:
                      'Open a live or saved session from the Live Wall and keep working from here.',
                  last: true,
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: onPair,
                    icon: const Icon(Icons.qr_code_2, size: 19),
                    label: const Text('Pair Your First Machine'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      textStyle: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.lock_outline,
                      size: 12,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        'Traffic stays on your private Tailscale network.',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _OnboardingStep extends StatelessWidget {
  const _OnboardingStep({
    required this.index,
    required this.title,
    required this.detail,
    this.last = false,
  });

  final int index;
  final String title;
  final String detail;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: 0.14),
              shape: BoxShape.circle,
              border: Border.all(color: colors.primary.withValues(alpha: 0.3)),
            ),
            child: Text(
              '$index',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: colors.primary,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One-tap toggle that reveals saved subagent / empty sessions.
class _SavedFilterChip extends StatelessWidget {
  const _SavedFilterChip({
    required this.count,
    required this.active,
    required this.onTap,
  });

  final int count;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = active ? colors.primary : colors.onSurfaceVariant;
    return Tooltip(
      message:
          active
              ? 'Hide subagent and empty saved sessions'
              : 'Show subagent and empty saved sessions',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(20),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color:
                  active
                      ? colors.primary.withValues(alpha: 0.16)
                      : colors.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color:
                    active
                        ? colors.primary.withValues(alpha: 0.5)
                        : colors.outlineVariant.withValues(alpha: 0.6),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  active
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                  size: 12,
                  color: foreground,
                ),
                const SizedBox(width: 4),
                Text(
                  'Subagents ($count)',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: foreground,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact machine-to-machine peer badges for a paired machine tile.
class _PeerBadges extends StatelessWidget {
  const _PeerBadges({
    required this.peers,
    required this.loading,
    required this.error,
    this.maxVisible = 3,
    this.showEmptyHint = false,
  });

  final List<LinkedPeer> peers;
  final bool loading;
  final String? error;
  final int maxVisible;
  final bool showEmptyHint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final labelStyle = theme.textTheme.labelSmall?.copyWith(
      fontSize: 9.5,
      color: colors.onSurfaceVariant,
    );

    if (loading && peers.isEmpty) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 10,
            height: 10,
            child: CircularProgressIndicator(
              strokeWidth: 1.5,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          Text('Checking linked peers...', style: labelStyle),
        ],
      );
    }

    if (peers.isEmpty) {
      if (error != null) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.link_off, size: 11, color: colors.error),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                'Linked peers unavailable',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: labelStyle?.copyWith(color: colors.error),
              ),
            ),
          ],
        );
      }
      if (!showEmptyHint) return const SizedBox.shrink();
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.hub_outlined, size: 11, color: colors.onSurfaceVariant),
          const SizedBox(width: 4),
          Text('No linked machines yet', style: labelStyle),
        ],
      );
    }

    final visible = peers.take(maxVisible).toList();
    final hidden = peers.length - visible.length;
    return Wrap(
      spacing: 5,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final peer in visible)
          _PeerBadge(
            label: peer.label,
            tooltip: 'Linked machine: ${peer.label}',
          ),
        if (hidden > 0)
          _PeerBadge(
            label: '+$hidden',
            tooltip:
                'Also linked: ${peers.skip(maxVisible).map((p) => p.label).join()}',
          ),
      ],
    );
  }
}

class _PeerBadge extends StatelessWidget {
  const _PeerBadge({required this.label, required this.tooltip});

  final String label;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: colors.secondary.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: colors.secondary.withValues(alpha: 0.3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.hub_outlined, size: 10, color: colors.secondary),
            const SizedBox(width: 4),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 120),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w600,
                  color: colors.secondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 17, color: colors.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.labelSmall?.copyWith(
                color: colors.onSurfaceVariant,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _OnlineSummary extends StatelessWidget {
  const _OnlineSummary({required this.controller});

  final MeshController controller;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final online =
        controller.machines
            .where((m) => controller.isMachineConnected(m.machineId))
            .length;
    return Tooltip(
      message: '$online of ${controller.machines.length} machines online',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: online > 0 ? colors.secondary : colors.outline,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              '$online/${controller.machines.length}',
              style: TextStyle(
                fontSize: 10,
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark({this.size = 34});

  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [colors.primary, colors.tertiary],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(size * 0.28),
        boxShadow: [
          BoxShadow(
            color: colors.primary.withValues(alpha: 0.3),
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Icon(Icons.hub, size: size * 0.55, color: colors.onPrimary),
    );
  }
}

Color _statusColor(SessionSummary session, ColorScheme colors) {
  if (session.source == SessionSource.saved) return colors.onSurfaceVariant;
  return switch (session.status) {
    SessionStatus.working || SessionStatus.compacting => colors.primary,
    SessionStatus.needsInput => colors.tertiary,
    SessionStatus.error => colors.error,
    _ => colors.secondary,
  };
}

String _statusLabel(SessionSummary session) {
  if (session.source == SessionSource.saved) return 'Saved';
  return switch (session.status) {
    SessionStatus.working || SessionStatus.compacting => 'Working',
    SessionStatus.needsInput => 'Needs Input',
    SessionStatus.error => 'Error',
    _ => 'Idle',
  };
}

String _sourceLabel(SessionSource source) => switch (source) {
  SessionSource.tui => 'TUI',
  SessionSource.rpc => 'RPC',
  SessionSource.saved => 'Saved',
};

IconData _osIcon(String os) {
  final value = os.toLowerCase();
  if (value.contains('mac') || value.contains('darwin')) {
    return Icons.laptop_mac;
  }
  if (value.contains('win')) return Icons.desktop_windows;
  if (value.contains('android')) return Icons.phone_android;
  if (value.contains('ios')) return Icons.phone_iphone;
  return Icons.terminal;
}
