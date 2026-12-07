import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../mesh_controller.dart';
import '../models.dart';
import 'qr_scanner_page.dart';

/// Whether this build can scan a pairing QR code with the device camera.
/// Only Android and iOS ship a camera implementation, so desktop platforms
/// (Linux, macOS, Windows) never show the scanner button.
bool get _canScanQr => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

/// Pair a new machine by pasting a `pimesh://pair?...` link or entering
/// the Tailscale URL and pairing code manually. Mobile devices can also
/// scan the pairing QR code printed by `pi-mesh-daemon pair`.
Future<PairedMachine?> showPairMachineDialog(
  BuildContext context,
  MeshController controller,
) {
  return showDialog<PairedMachine>(
    context: context,
    builder: (context) => _PairMachineDialog(controller: controller),
  );
}

class _PairMachineDialog extends StatefulWidget {
  const _PairMachineDialog({required this.controller});

  final MeshController controller;

  @override
  State<_PairMachineDialog> createState() => _PairMachineDialogState();
}

class _PairMachineDialogState extends State<_PairMachineDialog> {
  final _link = TextEditingController();
  final _url = TextEditingController();
  final _code = TextEditingController();
  final _deviceName = TextEditingController(text: 'pi-mesh-app');
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _link.dispose();
    _url.dispose();
    _code.dispose();
    _deviceName.dispose();
    super.dispose();
  }

  void _applyLink(String raw) {
    if (!raw.trim().startsWith('pimesh://')) return;
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return;
    final url = uri.queryParameters['url'];
    final code = uri.queryParameters['code'];
    setState(() {
      if (url != null && url.isNotEmpty) _url.text = url;
      if (code != null && code.isNotEmpty) _code.text = code;
    });
  }

  /// Opens the camera scanner and pairs immediately when the scanned code
  /// carries both a URL and a pairing code.
  Future<void> _scanQr() async {
    final raw = await showQrScannerPage(context);
    if (!mounted || raw == null) return;
    final payload = parsePairQrPayload(raw);
    if (!payload.isComplete) {
      setState(() {
        _error =
            'That QR code is not a pi--mesh pairing code. '
            'Scan the QR code from the pairing command output.';
      });
      return;
    }
    setState(() {
      _link.text = payload.link ?? '';
      _url.text = payload.url!;
      _code.text = payload.code!;
      _error = null;
    });
    await _submit();
  }

  Future<void> _submit() async {
    final link = _link.text.trim();
    final url = _url.text.trim();
    final code = _code.text.trim();
    final hasUrlAndCode = url.isNotEmpty && code.isNotEmpty;
    if (!hasUrlAndCode && link.isEmpty) {
      setState(() => _error = 'Paste a pairing link or enter URL + code.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final machine = await widget.controller.pairMachine(
        urlOrLink: hasUrlAndCode ? url : link,
        code: hasUrlAndCode ? code : null,
        deviceName: _deviceName.text,
      );
      if (!mounted) return;
      Navigator.of(context).pop(machine);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.devices_other, color: colors.primary),
          const SizedBox(width: 10),
          const Text('Pair a Machine'),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_canScanQr) ...[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: _busy ? null : _scanQr,
                    icon: const Icon(Icons.qr_code_scanner, size: 19),
                    label: const Text('Scan QR Code'),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              Text(
                'On the other machine, run the pairing command and share '
                'the pimesh link or the URL + code.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _link,
                onChanged: _applyLink,
                decoration: const InputDecoration(
                  labelText: 'Pairing link',
                  hintText: 'pimesh://pair?url=https://...&code=...',
                  prefixIcon: Icon(Icons.link),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              Center(
                child: Text(
                  'or',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _url,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Tailscale URL',
                  hintText: 'https://my-machine.tailnet.ts.net',
                  prefixIcon: Icon(Icons.public),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _code,
                decoration: const InputDecoration(
                  labelText: 'Pairing code',
                  hintText: 'ABC-123',
                  prefixIcon: Icon(Icons.password),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _deviceName,
                decoration: const InputDecoration(
                  labelText: 'This device name',
                  prefixIcon: Icon(Icons.badge_outlined),
                  border: OutlineInputBorder(),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: colors.errorContainer.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: colors.onErrorContainer,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: _busy ? null : _submit,
          icon:
              _busy
                  ? const SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : const Icon(Icons.link, size: 17),
          label: Text(_busy ? 'Pairing...' : 'Pair Machine'),
        ),
      ],
    );
  }
}

/// Start a new remote Pi session on any connected machine.
Future<SessionSummary?> showNewSessionDialog(
  BuildContext context,
  MeshController controller,
) {
  return showDialog<SessionSummary>(
    context: context,
    builder: (context) => _NewSessionDialog(controller: controller),
  );
}

class _NewSessionDialog extends StatefulWidget {
  const _NewSessionDialog({required this.controller});

  final MeshController controller;

  @override
  State<_NewSessionDialog> createState() => _NewSessionDialogState();
}

class _NewSessionDialogState extends State<_NewSessionDialog> {
  final _path = TextEditingController();
  final _name = TextEditingController();
  String? _machineId;
  DirListing _listing = DirListing.empty;
  String? _homePath;
  bool _loadingDirs = false;
  bool _starting = false;
  String? _error;

  List<PairedMachine> get _connectedMachines =>
      widget.controller.machines
          .where((m) => widget.controller.isMachineConnected(m.machineId))
          .toList();

  @override
  void initState() {
    super.initState();
    final machines = _connectedMachines;
    if (machines.isNotEmpty) {
      _machineId = machines.first.machineId;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _loadDirs(resolveHome: true),
      );
    }
  }

  @override
  void dispose() {
    _path.dispose();
    _name.dispose();
    super.dispose();
  }

  /// Loads subdirectories for [path].
  ///
  /// When [resolveHome] is true (dialog open / machine switch) the daemon is
  /// asked for its home directory and the Working Directory field is filled
  /// with that resolved remote path.
  Future<void> _loadDirs({String? path, bool resolveHome = false}) async {
    final machineId = _machineId;
    if (machineId == null) return;
    final target = resolveHome ? '' : (path ?? _path.text.trim());
    setState(() {
      _loadingDirs = true;
      _error = null;
    });
    try {
      final listing = await widget.controller.listDirs(
        machineId,
        path: target.isEmpty ? null : target,
      );
      if (!mounted) return;
      setState(() {
        _listing = listing;
        _loadingDirs = false;
        if (resolveHome) {
          _homePath = listing.path;
          if (listing.path.isNotEmpty) _path.text = listing.path;
        } else if (_path.text.trim().isEmpty && listing.path.isNotEmpty) {
          _path.text = listing.path;
        }
        _homePath ??= listing.path;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loadingDirs = false;
      });
    }
  }

  String? _parentOf(String path) {
    final clean = path.replaceAll(RegExp(r'[/\\]+$'), '');
    if (clean.isEmpty) return null;
    final slash = clean.lastIndexOf('/');
    final backslash = clean.lastIndexOf('\\');
    final index = slash > backslash ? slash : backslash;
    if (index < 0) return null;
    if (index == 0) return '/';
    return clean.substring(0, index);
  }

  bool get _canGoUp {
    final current = _listing.path.trim();
    if (current.isEmpty) return false;
    final home = _homePath?.trim();
    if (home != null && home.isNotEmpty && current == home) return false;
    return _parentOf(current) != null;
  }

  void _goUp() {
    final current = _listing.path.trim();
    final parent = _parentOf(current);
    if (parent == null) return;
    _path.text = parent;
    _loadDirs(path: parent);
  }

  Future<void> _start() async {
    final machineId = _machineId;
    final cwd = _path.text.trim();
    if (machineId == null) {
      setState(() => _error = 'Pick a connected machine first.');
      return;
    }
    if (cwd.isEmpty) {
      setState(() => _error = 'Choose or type a working directory.');
      return;
    }
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      final summary = await widget.controller.startSession(
        machineId: machineId,
        cwd: cwd,
        name: _name.text.trim().isEmpty ? null : _name.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(summary);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _starting = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final machines = _connectedMachines;
    final canStart = machines.isNotEmpty && !_starting;

    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.add_comment_outlined, color: colors.primary),
          const SizedBox(width: 10),
          const Text('New Remote Session'),
        ],
      ),
      content: SizedBox(
        width: 500,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (machines.isEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.errorContainer.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    'No connected machines. Pair a machine first.',
                    style: TextStyle(color: colors.onErrorContainer),
                  ),
                )
              else ...[
                DropdownButtonFormField<String>(
                  initialValue: _machineId,
                  decoration: const InputDecoration(
                    labelText: 'Machine',
                    prefixIcon: Icon(Icons.dns_outlined),
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final machine in machines)
                      DropdownMenuItem<String>(
                        value: machine.machineId,
                        child: Text(
                          '${machine.hostname}  -  ${machine.os}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setState(() {
                      _machineId = value;
                      _listing = DirListing.empty;
                      _homePath = null;
                      _path.clear();
                    });
                    _loadDirs(resolveHome: true);
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _path,
                  decoration: const InputDecoration(
                    labelText: 'Working directory',
                    hintText: '/home/you/project',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  constraints: const BoxConstraints(maxHeight: 210),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 6, 6, 2),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _listing.path.trim().isEmpty
                                    ? 'Home'
                                    : _listing.path.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall,
                              ),
                            ),
                            if (_canGoUp)
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                avatar: const Icon(
                                  Icons.arrow_upward,
                                  size: 15,
                                ),
                                label: const Text('Up'),
                                onPressed: _loadingDirs ? null : _goUp,
                              ),
                            if (_loadingDirs)
                              const Padding(
                                padding: EdgeInsets.only(left: 8),
                                child: SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      Flexible(
                        child:
                            _listing.entries.isEmpty
                                ? Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Text(
                                    _loadingDirs
                                        ? 'Loading directories...'
                                        : 'No subdirectories.',
                                    style: theme.textTheme.bodySmall,
                                  ),
                                )
                                : ListView.builder(
                                  shrinkWrap: true,
                                  itemCount: _listing.entries.length,
                                  itemBuilder: (context, index) {
                                    final dir = _listing.entries[index];
                                    final label =
                                        dir
                                            .replaceAll('\\', '/')
                                            .split('/')
                                            .where((part) => part.isNotEmpty)
                                            .lastOrNull ??
                                        dir;
                                    return Material(
                                      type: MaterialType.transparency,
                                      child: ListTile(
                                        dense: true,
                                        visualDensity: VisualDensity.compact,
                                        leading: const Icon(
                                          Icons.folder_outlined,
                                          size: 17,
                                        ),
                                        title: Text(
                                          label,
                                          style: theme.textTheme.bodySmall,
                                        ),
                                        subtitle: Text(
                                          dir,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelSmall,
                                        ),
                                        onTap: () {
                                          _path.text = dir;
                                          _loadDirs(path: dir);
                                        },
                                      ),
                                    );
                                  },
                                ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _name,
                  decoration: const InputDecoration(
                    labelText: 'Session name (optional)',
                    prefixIcon: Icon(Icons.label_outline),
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: colors.errorContainer.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: colors.onErrorContainer,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _starting ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: canStart ? _start : null,
          icon:
              _starting
                  ? const SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : const Icon(Icons.play_arrow_rounded, size: 19),
          label: Text(_starting ? 'Starting...' : 'Start Session'),
        ),
      ],
    );
  }
}

/// Renames a Pi session.
///
/// Returns the trimmed new name, or null when the user cancelled (or left the
/// field blank). [_RenameSessionDialog] dismisses itself with the new name,
/// so a live TUI or RPC session can be renamed from any surface.
Future<String?> showRenameSessionDialog(
  BuildContext context, {
  required String currentName,
}) {
  return showDialog<String>(
    context: context,
    builder: (context) => _RenameSessionDialog(currentName: currentName),
  );
}

class _RenameSessionDialog extends StatefulWidget {
  const _RenameSessionDialog({required this.currentName});

  final String currentName;

  @override
  State<_RenameSessionDialog> createState() => _RenameSessionDialogState();
}

class _RenameSessionDialogState extends State<_RenameSessionDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.currentName,
  );
  late final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    // Prefill and select the old name so typing replaces it outright.
    _name.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _name.text.length,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _canSave => _name.text.trim().isNotEmpty;

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop(name);
  }

  void _cancel() => Navigator.of(context).pop();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.drive_file_rename_outline, color: colors.primary),
          const SizedBox(width: 10),
          const Flexible(child: Text('Rename Session')),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: TextField(
          key: const ValueKey('rename-session-field'),
          controller: _name,
          focusNode: _focus,
          autofocus: true,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _save(),
          decoration: const InputDecoration(
            labelText: 'Session name',
            prefixIcon: Icon(Icons.label_outline),
            border: OutlineInputBorder(),
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('rename-session-cancel'),
          onPressed: _cancel,
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          key: const ValueKey('rename-session-save'),
          onPressed: _canSave ? _save : null,
          icon: const Icon(Icons.check, size: 17),
          label: const Text('Save'),
        ),
      ],
    );
  }
}

/// Broker a mutual link between two already paired machines.
Future<void> showLinkMachinesDialog(
  BuildContext context,
  MeshController controller,
) async {
  final machines = controller.machines;
  if (machines.length < 2) {
    await showDialog<void>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Link Machines'),
            content: const Text(
              'Pair at least two machines before linking them together.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
    );
    return;
  }
  await showDialog<void>(
    context: context,
    builder:
        (context) =>
            _LinkMachinesDialog(controller: controller, machines: machines),
  );
}

class _LinkMachinesDialog extends StatefulWidget {
  const _LinkMachinesDialog({required this.controller, required this.machines});

  final MeshController controller;
  final List<PairedMachine> machines;

  @override
  State<_LinkMachinesDialog> createState() => _LinkMachinesDialogState();
}

class _LinkMachinesDialogState extends State<_LinkMachinesDialog> {
  late String _sourceId = widget.machines.first.machineId;
  late String _targetId = widget.machines[1].machineId;
  bool _busy = false;
  String? _error;
  String? _success;

  PairedMachine _machineById(String id) =>
      widget.machines.firstWhere((m) => m.machineId == id);

  Future<void> _link() async {
    if (_sourceId == _targetId) {
      setState(() => _error = 'Pick two different machines.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _success = null;
    });
    try {
      await widget.controller.linkMachines(_sourceId, _targetId);
      if (!mounted) return;
      final source = _machineById(_sourceId).hostname;
      final target = _machineById(_targetId).hostname;
      setState(() {
        _busy = false;
        _success = 'Linked $source  <->  $target';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.hub_outlined, color: colors.primary),
          const SizedBox(width: 10),
          const Text('Link Machines'),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Create a mutual machine-to-machine link so both machines can '
              'discover and route sessions to each other.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              initialValue: _sourceId,
              decoration: const InputDecoration(
                labelText: 'Machine A',
                prefixIcon: Icon(Icons.arrow_outward),
                border: OutlineInputBorder(),
              ),
              items: [
                for (final machine in widget.machines)
                  DropdownMenuItem<String>(
                    value: machine.machineId,
                    child: Text(
                      machine.hostname,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged:
                  _busy
                      ? null
                      : (value) {
                        if (value == null) return;
                        setState(() => _sourceId = value);
                      },
            ),
            const SizedBox(height: 10),
            Center(
              child: Icon(
                Icons.swap_vert,
                size: 20,
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<String>(
              initialValue: _targetId,
              decoration: const InputDecoration(
                labelText: 'Machine B',
                prefixIcon: Icon(Icons.call_received),
                border: OutlineInputBorder(),
              ),
              items: [
                for (final machine in widget.machines)
                  DropdownMenuItem<String>(
                    value: machine.machineId,
                    child: Text(
                      machine.hostname,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged:
                  _busy
                      ? null
                      : (value) {
                        if (value == null) return;
                        setState(() => _targetId = value);
                      },
            ),
            if (_success != null) ...[
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.tertiaryContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(Icons.check_circle, size: 17, color: colors.tertiary),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        _success!,
                        style: TextStyle(color: colors.onTertiaryContainer),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.errorContainer.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _error!,
                  style: TextStyle(
                    color: colors.onErrorContainer,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        FilledButton.icon(
          onPressed: _busy ? null : _link,
          icon:
              _busy
                  ? const SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : const Icon(Icons.link, size: 17),
          label: Text(_busy ? 'Linking...' : 'Link Machine-to-Machine'),
        ),
      ],
    );
  }
}
