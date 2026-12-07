import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'models.dart';

class _MachineConn {
  final PairedMachine machine;
  WebSocketChannel? channel;
  StreamSubscription? sub;
  Timer? reconnectTimer;
  bool connected = false;
  String? lastError;
  String? piVersion;

  _MachineConn(this.machine);
}

class MeshController extends ChangeNotifier {
  static const _prefsKey = 'pi_mesh_paired_machines_v1';
  static const _draftsPrefsKey = 'pi_mesh_drafts_v1';

  final Map<String, _MachineConn> _conns = {};
  final Map<String, List<SessionSummary>> _sessionsByMachine = {};
  final Map<String, List<ChatMessage>> _messagesBySessionKey = {};
  final Map<String, String> _liveSnippetBySessionKey = {};
  final Map<String, Completer<Map<String, dynamic>>> _pendingRequests = {};

  /// Unsent composer text keyed by `$machineId::$sessionId`.
  final Map<String, String> _draftsBySessionKey = {};

  /// All currently open chat panes (desktop split-grid + mobile quick-switcher).
  final List<SessionPaneRef> openPanes = [];
  int activeMobilePaneIndex = 0;

  /// Desktop grid columns: 1 (focus), 2 (side-by-side) or 3 (triple).
  int desktopColumns = 2;

  /// When false (the default), saved subagent transcripts and empty saved
  /// sessions are hidden from the saved-session lists.
  bool showSubagentSessions = false;

  final Map<String, List<LinkedPeer>> _peersByMachine = {};
  final Map<String, String> _peersErrorByMachine = {};
  final Set<String> _loadingPeers = {};
  bool _disposed = false;

  List<PairedMachine> get machines =>
      _conns.values.map((c) => c.machine).toList();

  bool isMachineConnected(String machineId) =>
      _conns[machineId]?.connected ?? false;

  String? machineError(String machineId) => _conns[machineId]?.lastError;

  String? machinePiVersion(String machineId) => _conns[machineId]?.piVersion;

  List<SessionSummary> get allSessions {
    final list = <SessionSummary>[];
    for (final s in _sessionsByMachine.values) {
      list.addAll(s);
    }
    list.sort((a, b) {
      int rank(SessionSummary s) {
        if (s.status == SessionStatus.needsInput) return 0;
        if (s.status == SessionStatus.working ||
            s.status == SessionStatus.compacting) {
          return 1;
        }
        if (s.source == SessionSource.tui) return 2;
        if (s.source == SessionSource.rpc) return 3;
        return 4;
      }

      final r = rank(a).compareTo(rank(b));
      if (r != 0) return r;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    return list;
  }

  List<SessionSummary> get liveSessions =>
      allSessions.where((s) => s.isLive).toList();

  /// Every saved (non-live) session, regardless of the list filter.
  List<SessionSummary> get allSavedSessions =>
      allSessions.where((s) => !s.isLive).toList();

  /// Saved transcripts that [showSubagentSessions] hides by default.
  List<SessionSummary> get hiddenSavedSessions =>
      allSavedSessions.where(isLowSignalSavedSession).toList();

  /// Saved sessions currently shown in the UI.
  List<SessionSummary> get savedSessions =>
      showSubagentSessions
          ? allSavedSessions
          : allSavedSessions.where((s) => !isLowSignalSavedSession(s)).toList();

  bool get hasHiddenSavedSessions => hiddenSavedSessions.isNotEmpty;

  /// A transcript is low-signal when it is a subagent run or carries no
  /// messages; both are noise in the main saved-session list.
  static bool isLowSignalSavedSession(SessionSummary session) =>
      isSubagentSession(session) || session.messageCount == 0;

  static bool isSubagentSession(SessionSummary session) =>
      session.displayTitle.toLowerCase().startsWith('subagent-');

  void setShowSubagentSessions(bool value) {
    if (showSubagentSessions == value) return;
    showSubagentSessions = value;
    notifyListeners();
  }

  void toggleSavedSessionFilter() =>
      setShowSubagentSessions(!showSubagentSessions);

  /// Linked machine-to-machine peers reported for [machineId].
  List<LinkedPeer> linkedPeers(String machineId) =>
      _peersByMachine[machineId] ?? const [];

  bool peersLoaded(String machineId) => _peersByMachine.containsKey(machineId);

  bool isLoadingPeers(String machineId) => _loadingPeers.contains(machineId);

  String? peersError(String machineId) => _peersErrorByMachine[machineId];

  int get totalLinkedPeers =>
      _peersByMachine.values.fold(0, (sum, peers) => sum + peers.length);

  SessionSummary? findSession(String machineId, String sessionId) {
    final list = _sessionsByMachine[machineId];
    if (list == null) return null;
    for (final s in list) {
      if (s.id == sessionId) return s;
    }
    return null;
  }

  List<ChatMessage> messagesFor(String machineId, String sessionId) =>
      _messagesBySessionKey['$machineId::$sessionId'] ?? const [];

  String? liveSnippetFor(String machineId, String sessionId) =>
      _liveSnippetBySessionKey['$machineId::$sessionId'];

  /// Saved (unsent) composer text for a session, or an empty string.
  String draftFor(String machineId, String sessionId) =>
      _draftsBySessionKey['$machineId::$sessionId'] ?? '';

  /// Stores composer text so it survives switching chats, tabs and restarts.
  ///
  /// Every change is written straight to [SharedPreferences] (best-effort)
  /// so an app kill cannot lose the last few keystrokes. [flushDrafts] waits
  /// for that write in tests.
  void setDraft(String machineId, String sessionId, String text) {
    final key = '$machineId::$sessionId';
    final current = _draftsBySessionKey[key] ?? '';
    if (current == text) return;
    if (text.trim().isEmpty) {
      _draftsBySessionKey.remove(key);
    } else {
      _draftsBySessionKey[key] = text;
    }
    unawaited(_persistDrafts());
  }

  /// Waits for the latest draft write to reach [SharedPreferences].
  @visibleForTesting
  Future<void> flushDrafts() async {
    await _persistDrafts();
  }

  Future<void> _persistDrafts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_draftsPrefsKey, jsonEncode(_draftsBySessionKey));
    } catch (_) {
      // Local persistence is best-effort (e.g. in widget tests or sandboxes).
    }
  }

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw) as List<dynamic>;
          for (final item in decoded) {
            if (item is Map<String, dynamic>) {
              final m = PairedMachine.fromJson(item);
              _addAndConnect(m);
            }
          }
        } catch (_) {}
      }
      final rawDrafts = prefs.getString(_draftsPrefsKey);
      if (rawDrafts != null && rawDrafts.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawDrafts);
          if (decoded is Map<String, dynamic>) {
            for (final entry in decoded.entries) {
              final value = entry.value;
              if (value is String && value.trim().isNotEmpty) {
                _draftsBySessionKey[entry.key] = value;
              }
            }
          }
        } catch (_) {}
      }
    } catch (_) {
      // Local persistence is best-effort (e.g. in widget tests or sandboxes).
    }
    notifyListeners();
  }

  Future<void> _persistMachines() async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(machines.map((m) => m.toJson()).toList());
    await prefs.setString(_prefsKey, encoded);
  }

  /// Accepts either a raw `pimesh://pair?url=...&code=...` link, JSON QR payload,
  /// or explicit URL + code.
  Future<PairedMachine> pairMachine({
    required String urlOrLink,
    String? code,
    required String deviceName,
  }) async {
    var baseUrl = urlOrLink.trim();
    var pairCode = (code ?? '').trim();

    if (baseUrl.startsWith('{')) {
      final parsed = jsonDecode(baseUrl) as Map<String, dynamic>;
      baseUrl = (parsed['url'] as String? ?? '').trim();
      pairCode = (parsed['code'] as String? ?? pairCode).trim();
    } else if (baseUrl.startsWith('pimesh://')) {
      final uri = Uri.parse(baseUrl);
      baseUrl = (uri.queryParameters['url'] ?? '').trim();
      pairCode = (uri.queryParameters['code'] ?? pairCode).trim();
    }

    if (baseUrl.isEmpty || pairCode.isEmpty) {
      throw Exception('Please provide both a Tailscale URL and pairing code.');
    }
    if (!baseUrl.startsWith('http://') && !baseUrl.startsWith('https://')) {
      baseUrl = 'https://$baseUrl';
    }
    baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), '');

    final resp = await http
        .post(
          Uri.parse('$baseUrl/api/pair'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({
            'code': pairCode,
            'deviceName':
                deviceName.trim().isEmpty ? 'pi-mesh-app' : deviceName.trim(),
          }),
        )
        .timeout(const Duration(seconds: 12));

    if (resp.statusCode != 200) {
      throw Exception('Pairing failed (${resp.statusCode}): ${resp.body}');
    }
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final mJson = data['machine'] as Map<String, dynamic>;
    final machine = PairedMachine(
      machineId: mJson['machineId'] as String,
      hostname: mJson['hostname'] as String,
      url: baseUrl,
      deviceToken: data['deviceToken'] as String,
      os: (mJson['os'] as String?) ?? 'unknown',
    );
    _addAndConnect(machine);
    await _persistMachines();
    notifyListeners();
    return machine;
  }

  PairedMachine _requireMachine(String machineId) {
    final conn = _conns[machineId];
    if (conn == null) {
      throw Exception('Machine `$machineId` is not paired.');
    }
    return conn.machine;
  }

  String _baseUrl(String url) => url.trim().replaceAll(RegExp(r'/+$'), '');

  Future<Map<String, dynamic>> _postJson(
    Uri uri,
    String deviceToken,
    Map<String, dynamic> body,
  ) async {
    final resp = await http
        .post(
          uri,
          headers: {
            'content-type': 'application/json',
            'authorization': 'Bearer $deviceToken',
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 15));

    final raw = resp.body.trim();
    dynamic decoded;
    if (raw.isNotEmpty) {
      try {
        decoded = jsonDecode(raw);
      } catch (_) {
        decoded = null;
      }
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      final message =
          decoded is Map<String, dynamic>
              ? (decoded['error']?.toString() ?? raw)
              : (raw.isEmpty ? 'no response body' : raw);
      throw Exception('Request failed (${resp.statusCode}): $message');
    }
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }

  /// Brokers a mutual machine-to-machine link.
  ///
  /// 1. Asks [targetMachineId] for a fresh pairing code.
  /// 2. Links the source machine to the target using that code.
  /// 3. Asks the source for a code and links the target back to the source.
  Future<void> linkMachines(
    String sourceMachineId,
    String targetMachineId,
  ) async {
    if (sourceMachineId == targetMachineId) {
      throw Exception('Pick two different machines to link.');
    }
    final source = _requireMachine(sourceMachineId);
    final target = _requireMachine(targetMachineId);

    final targetPair = await _postJson(
      Uri.parse('${_baseUrl(target.url)}/api/pair-code'),
      target.deviceToken,
      const <String, dynamic>{},
    );
    final targetCode = (targetPair['code'] as String?)?.trim() ?? '';
    if (targetCode.isEmpty) {
      throw Exception('Target machine did not return a pairing code.');
    }
    final targetUrl =
        ((targetPair['tailscaleUrl'] as String?) ?? target.url).trim();

    await _postJson(
      Uri.parse('${_baseUrl(source.url)}/api/peers/link'),
      source.deviceToken,
      {'url': targetUrl, 'code': targetCode},
    );

    final sourcePair = await _postJson(
      Uri.parse('${_baseUrl(source.url)}/api/pair-code'),
      source.deviceToken,
      const <String, dynamic>{},
    );
    final sourceCode = (sourcePair['code'] as String?)?.trim() ?? '';
    if (sourceCode.isEmpty) {
      throw Exception('Source machine did not return a pairing code.');
    }
    final sourceUrl =
        ((sourcePair['tailscaleUrl'] as String?) ?? source.url).trim();

    await _postJson(
      Uri.parse('${_baseUrl(target.url)}/api/peers/link'),
      target.deviceToken,
      {'url': sourceUrl, 'code': sourceCode},
    );

    notifyListeners();
    await Future.wait([
      refreshPeers(sourceMachineId, silent: true),
      refreshPeers(targetMachineId, silent: true),
    ]);
  }

  /// Refreshes the linked peers of [machineId] from its daemon.
  ///
  /// Failures are surfaced through [peersError] rather than thrown so the
  /// machine list keeps rendering when a daemon is offline.
  Future<void> refreshPeers(String machineId, {bool silent = false}) async {
    if (!_conns.containsKey(machineId) || !_loadingPeers.add(machineId)) {
      return;
    }
    if (!silent) notifyListeners();
    try {
      final peers = await fetchLinkedPeers(machineId);
      if (_disposed) return;
      _peersByMachine[machineId] = peers;
      _peersErrorByMachine.remove(machineId);
    } catch (error) {
      if (_disposed) return;
      _peersErrorByMachine[machineId] = _describeError(error);
    } finally {
      _loadingPeers.remove(machineId);
      notifyListeners();
    }
  }

  /// Refreshes linked peers for every paired machine.
  Future<void> refreshAllPeers() async {
    await Future.wait(machines.map((m) => refreshPeers(m.machineId)));
  }

  /// Returns the machines already linked to [machineId] by the daemon.
  Future<List<LinkedPeer>> fetchLinkedPeers(String machineId) async {
    final machine = _requireMachine(machineId);
    final resp = await http
        .get(
          Uri.parse('${_baseUrl(machine.url)}/api/peers'),
          headers: {'authorization': 'Bearer ${machine.deviceToken}'},
        )
        .timeout(const Duration(seconds: 12));

    if (resp.statusCode != 200) {
      throw Exception(
        'Could not load linked peers (${resp.statusCode}): ${resp.body}',
      );
    }

    final decoded = resp.body.trim().isEmpty ? null : jsonDecode(resp.body);
    final dynamic raw =
        decoded is List
            ? decoded
            : decoded is Map<String, dynamic>
            ? (decoded['peers'] ?? decoded['data'] ?? const <dynamic>[])
            : const <dynamic>[];
    if (raw is! List) return const [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map(LinkedPeer.fromJson)
        .where((peer) => peer.machineId.isNotEmpty || peer.hostname.isNotEmpty)
        .toList();
  }

  String _describeError(Object error) {
    final text = error.toString();
    return text.startsWith('Exception: ')
        ? text.substring('Exception: '.length)
        : text;
  }

  Future<void> removeMachine(String machineId) async {
    final conn = _conns.remove(machineId);
    conn?.reconnectTimer?.cancel();
    await conn?.sub?.cancel();
    await conn?.channel?.sink.close();
    _sessionsByMachine.remove(machineId);
    _peersByMachine.remove(machineId);
    _peersErrorByMachine.remove(machineId);
    _loadingPeers.remove(machineId);
    openPanes.removeWhere((p) => p.machineId == machineId);
    if (activeMobilePaneIndex >= openPanes.length && openPanes.isNotEmpty) {
      activeMobilePaneIndex = openPanes.length - 1;
    }
    await _persistMachines();
    notifyListeners();
  }

  void _addAndConnect(PairedMachine machine) {
    final existing = _conns.remove(machine.machineId);
    existing?.reconnectTimer?.cancel();
    existing?.sub?.cancel();
    existing?.channel?.sink.close();

    final conn = _MachineConn(machine);
    _conns[machine.machineId] = conn;
    _connect(conn);
  }

  void _connect(_MachineConn conn) {
    if (!_conns.containsKey(conn.machine.machineId)) return;
    conn.reconnectTimer?.cancel();

    final base = conn.machine.url.replaceAll(RegExp(r'/+$'), '');
    final wsBase =
        base.startsWith('https://')
            ? 'wss://${base.substring(8)}'
            : base.startsWith('http://')
            ? 'ws://${base.substring(7)}'
            : 'wss://$base';
    final wsUri = Uri.parse(
      '$wsBase/ws?token=${Uri.encodeQueryComponent(conn.machine.deviceToken)}',
    );

    try {
      final ch = WebSocketChannel.connect(wsUri);
      conn.channel = ch;
      conn.sub = ch.stream.listen(
        (raw) {
          if (!conn.connected) {
            conn.connected = true;
            conn.lastError = null;
            notifyListeners();
          }
          _handleServerMessage(conn, raw.toString());
        },
        onError: (err) {
          conn.connected = false;
          conn.lastError = err.toString();
          notifyListeners();
          _scheduleReconnect(conn);
        },
        onDone: () {
          conn.connected = false;
          notifyListeners();
          _scheduleReconnect(conn);
        },
      );
    } catch (e) {
      conn.connected = false;
      conn.lastError = e.toString();
      notifyListeners();
      _scheduleReconnect(conn);
    }
  }

  void _scheduleReconnect(_MachineConn conn) {
    if (!_conns.containsKey(conn.machine.machineId)) return;
    conn.reconnectTimer?.cancel();
    conn.reconnectTimer = Timer(const Duration(seconds: 3), () {
      _connect(conn);
    });
  }

  /// Test hook that observes outgoing payloads even without a live socket.
  @visibleForTesting
  void Function(String machineId, Map<String, dynamic> payload)?
  debugSendObserver;

  void _send(String machineId, Map<String, dynamic> payload) {
    debugSendObserver?.call(machineId, payload);
    final conn = _conns[machineId];
    if (conn == null || conn.channel == null) return;
    conn.channel!.sink.add(jsonEncode(payload));
  }

  void openSessionPane(String machineId, String sessionId) {
    final ref = SessionPaneRef(machineId, sessionId);
    final idx = openPanes.indexOf(ref);
    if (idx == -1) {
      openPanes.add(ref);
      activeMobilePaneIndex = openPanes.length - 1;
    } else {
      activeMobilePaneIndex = idx;
    }
    fetchMessages(machineId, sessionId);
    notifyListeners();
  }

  void closeSessionPane(SessionPaneRef ref) {
    openPanes.remove(ref);
    if (activeMobilePaneIndex >= openPanes.length && openPanes.isNotEmpty) {
      activeMobilePaneIndex = openPanes.length - 1;
    }
    notifyListeners();
  }

  void setDesktopColumns(int cols) {
    desktopColumns = cols.clamp(1, 3);
    notifyListeners();
  }

  void selectMobilePane(int index) {
    if (index >= 0 && index < openPanes.length) {
      activeMobilePaneIndex = index;
      final ref = openPanes[index];
      fetchMessages(ref.machineId, ref.sessionId);
      notifyListeners();
    }
  }

  void fetchMessages(String machineId, String sessionId) {
    _send(machineId, {'type': 'get_messages', 'session_id': sessionId});
  }

  Future<SessionSummary?> startSession({
    required String machineId,
    required String cwd,
    String? sessionFile,
    String? name,
  }) async {
    final reqId = 'start-${DateTime.now().microsecondsSinceEpoch}';
    final completer = Completer<Map<String, dynamic>>();
    _pendingRequests[reqId] = completer;

    _send(machineId, {
      'type': 'start_session',
      'request_id': reqId,
      'cwd': cwd,
      if (sessionFile != null) 'session_file': sessionFile,
      if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
    });

    final resp = await completer.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () {
        _pendingRequests.remove(reqId);
        throw Exception('Timed out starting Pi session');
      },
    );
    if (resp['ok'] != true) {
      throw Exception((resp['error'] as String?) ?? 'Failed starting session');
    }
    final data = resp['data'] as Map<String, dynamic>?;
    final conn = _conns[machineId];
    if (data != null && conn != null) {
      final summary = SessionSummary.fromJson(
        data,
        machineId: machineId,
        machineHostname: conn.machine.hostname,
      );
      openSessionPane(machineId, summary.id);
      return summary;
    }
    return null;
  }

  /// Lists subdirectories and returns the resolved directory alongside them.
  ///
  /// With no [path], the daemon resolves the remote machine's home directory
  /// and reports it back in `path`, which the New Session dialog uses to
  /// prefill the Working Directory field.
  Future<DirListing> listDirs(String machineId, {String? path}) async {
    final requestedPath = path?.trim() ?? '';
    final reqId = 'dirs-${DateTime.now().microsecondsSinceEpoch}';
    final completer = Completer<Map<String, dynamic>>();
    _pendingRequests[reqId] = completer;
    _send(machineId, {
      'type': 'list_dirs',
      'request_id': reqId,
      if (requestedPath.isNotEmpty) 'path': requestedPath,
    });
    final resp = await completer.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _pendingRequests.remove(reqId);
        return <String, dynamic>{};
      },
    );
    final resolved = (resp['path'] as String?)?.trim() ?? '';
    final entries =
        (resp['entries'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .where((e) => e.trim().isNotEmpty)
            .toList() ??
        const <String>[];
    return DirListing(
      path: resolved.isNotEmpty ? resolved : requestedPath,
      entries: entries,
    );
  }

  void sendPrompt(
    String machineId,
    String sessionId,
    String message, {
    List<ImageBlock> images = const [],
    String? streamingBehavior,
  }) {
    final key = '$machineId::$sessionId';
    final msgs = _messagesBySessionKey.putIfAbsent(key, () => []);
    msgs.add(ChatMessage(role: 'user', text: message, images: images));
    notifyListeners();

    _send(machineId, {
      'type': 'send_prompt',
      'session_id': sessionId,
      'message': message,
      if (images.isNotEmpty)
        'images': [
          for (final image in images)
            {'data': image.data, 'mimeType': image.mimeType},
        ],
      if (streamingBehavior != null) 'streaming_behavior': streamingBehavior,
    });
  }

  void abortSession(String machineId, String sessionId) {
    _send(machineId, {'type': 'abort', 'session_id': sessionId});
  }

  /// Moves a live transaction to Saved.
  ///
  /// For a daemon-managed RPC session the daemon stops the child Pi process
  /// and keeps the transcript on disk; live TUI sessions simply drop back to
  /// their saved transcript once the Pi TUI detaches.
  void stopSession(String machineId, String sessionId) {
    _send(machineId, {'type': 'stop_session', 'session_id': sessionId});
  }

  void renameSession(String machineId, String sessionId, String name) {
    _send(machineId, {
      'type': 'rename_session',
      'session_id': sessionId,
      'name': name,
    });
  }

  void respondUi(
    String machineId,
    String sessionId, {
    required String dialogId,
    String? value,
    bool? confirmed,
    bool? cancelled,
  }) {
    _send(machineId, {
      'type': 'respond_ui',
      'session_id': sessionId,
      'response': {
        'id': dialogId,
        if (value != null) 'value': value,
        if (confirmed != null) 'confirmed': confirmed,
        if (cancelled != null) 'cancelled': cancelled,
      },
    });
  }

  void _handleServerMessage(_MachineConn conn, String raw) {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    final type = msg['type'] as String?;
    final mid = conn.machine.machineId;

    switch (type) {
      case 'hello':
        conn.connected = true;
        conn.lastError = null;
        final machineJson = msg['machine'] as Map<String, dynamic>?;
        conn.piVersion = machineJson?['piVersion'] as String?;
        _ingestSessions(conn, msg['sessions'] as List<dynamic>? ?? const []);
        // Re-fetch open panes on reconnect.
        for (final pane in openPanes) {
          if (pane.machineId == mid) {
            fetchMessages(mid, pane.sessionId);
          }
        }
        notifyListeners();
        unawaited(refreshPeers(mid, silent: true));
        break;

      case 'sessions_updated':
        _ingestSessions(conn, msg['sessions'] as List<dynamic>? ?? const []);
        notifyListeners();
        break;

      case 'session_messages':
        final sid = msg['session_id'] as String?;
        final rawList = msg['messages'] as List<dynamic>? ?? const [];
        if (sid != null) {
          _ingestMessages('$mid::$sid', rawList);
          notifyListeners();
        }
        break;

      case 'session_event':
        final sid = msg['session_id'] as String?;
        final ev = msg['event'] as Map<String, dynamic>?;
        if (sid != null && ev != null) {
          _applySessionEvent('$mid::$sid', ev);
          notifyListeners();
        }
        break;

      case 'command_result':
        final reqId = msg['request_id'] as String?;
        if (reqId != null) {
          final c = _pendingRequests.remove(reqId);
          c?.complete(msg);
        }
        break;

      case 'dirs_result':
        final reqId = msg['request_id'] as String?;
        if (reqId != null) {
          final c = _pendingRequests.remove(reqId);
          c?.complete(msg);
        }
        break;
    }
  }

  /// Seeds session summaries for widget tests and previews, without a
  /// daemon connection.
  @visibleForTesting
  void debugSeedSessions(
    String machineId,
    String hostname,
    List<Map<String, dynamic>> rawSessions,
  ) {
    _ingestSessions(
      _MachineConn(
        PairedMachine(
          machineId: machineId,
          hostname: hostname,
          url: '',
          deviceToken: '',
          os: 'linux',
        ),
      ),
      rawSessions,
    );
    notifyListeners();
  }

  /// Seeds a transcript for widget tests and previews, without a daemon
  /// connection.
  @visibleForTesting
  void debugSeedMessages(
    String machineId,
    String sessionId,
    List<Map<String, dynamic>> rawMessages,
  ) {
    _ingestMessages('$machineId::$sessionId', rawMessages);
    notifyListeners();
  }

  void _ingestSessions(_MachineConn conn, List<dynamic> rawList) {
    final parsed = <SessionSummary>[];
    for (final item in rawList) {
      if (item is Map<String, dynamic>) {
        parsed.add(
          SessionSummary.fromJson(
            item,
            machineId: conn.machine.machineId,
            machineHostname: conn.machine.hostname,
          ),
        );
      }
    }
    _sessionsByMachine[conn.machine.machineId] = parsed;
  }

  void _ingestMessages(String sessionKey, List<dynamic> rawList) {
    final parsed = <ChatMessage>[];
    final toolIndex = <String, ToolCallBlock>{};

    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      final role = item['role'] as String?;
      if (role == 'toolResult') {
        final callId = item['toolCallId'] as String?;
        final isErr = (item['isError'] as bool?) ?? false;
        final text = _extractText(item['content']);
        final images = _extractImages(item['content']);
        if (callId != null && toolIndex.containsKey(callId)) {
          final tool = toolIndex[callId]!;
          tool.resultText = text;
          tool.isError = isErr;
          tool.isRunning = false;
          if (images.isNotEmpty) {
            tool.images
              ..clear()
              ..addAll(images);
          }
        }
        continue;
      }
      final cm = ChatMessage.fromPiJson(item);
      if (cm != null) {
        for (final tc in cm.toolCalls) {
          if (tc.id.isNotEmpty) toolIndex[tc.id] = tc;
        }
        parsed.add(cm);
      }
    }
    _messagesBySessionKey[sessionKey] = parsed;
  }

  void _applySessionEvent(String sessionKey, Map<String, dynamic> ev) {
    final kind = ev['type'] as String?;
    final msgs = _messagesBySessionKey.putIfAbsent(sessionKey, () => []);

    switch (kind) {
      case 'message_start':
        final m = ev['message'] as Map<String, dynamic>?;
        if (m == null) return;
        final role = m['role'] as String?;
        if (role == 'assistant') {
          msgs.add(
            ChatMessage(
              role: 'assistant',
              model: m['model'] as String?,
              isStreaming: true,
            ),
          );
        } else if (role == 'user') {
          final text = _extractText(m['content']);
          final images = _extractImages(m['content']);
          // Avoid duplicate echo if we optimistically added the same user prompt,
          // but merge in any images the daemon echoed back.
          if (msgs.isNotEmpty &&
              msgs.last.role == 'user' &&
              msgs.last.text == text) {
            if (msgs.last.images.isEmpty && images.isNotEmpty) {
              msgs.last.images.addAll(images);
            }
          } else {
            msgs.add(ChatMessage(role: 'user', text: text, images: images));
          }
        }
        break;

      case 'message_update':
        final ame = ev['assistantMessageEvent'] as Map<String, dynamic>?;
        if (ame == null) return;
        final subType = ame['type'] as String?;
        if (msgs.isEmpty || msgs.last.role != 'assistant') {
          msgs.add(ChatMessage(role: 'assistant', isStreaming: true));
        }
        final target = msgs.last;
        if (subType == 'text_delta') {
          final delta = (ame['delta'] as String?) ?? '';
          target.text += delta;
          _liveSnippetBySessionKey[sessionKey] =
              target.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        } else if (subType == 'thinking_delta') {
          target.thinking += (ame['delta'] as String?) ?? '';
        } else if (subType == 'toolcall_start') {
          final id = (ame['id'] as String?) ?? '';
          final name = (ame['toolName'] as String?) ?? 'tool';
          target.toolCalls.add(
            ToolCallBlock(id: id, name: name, argsText: '', isRunning: true),
          );
          _liveSnippetBySessionKey[sessionKey] = 'Running $name...';
        }
        break;

      case 'message_end':
        final m = ev['message'] as Map<String, dynamic>?;
        if (m == null) return;
        final role = m['role'] as String?;
        if (role == 'assistant') {
          final parsed = ChatMessage.fromPiJson(m);
          if (parsed != null) {
            if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
              msgs[msgs.length - 1] = parsed;
            } else {
              msgs.add(parsed);
            }
          }
        }
        break;

      case 'tool_execution_start':
        final id = (ev['toolCallId'] as String?) ?? '';
        final name = (ev['toolName'] as String?) ?? 'tool';
        _liveSnippetBySessionKey[sessionKey] = 'Running $name...';
        final tc = _findToolCall(msgs, id);
        if (tc != null) {
          tc.isRunning = true;
        }
        break;

      case 'tool_execution_update':
        final id = (ev['toolCallId'] as String?) ?? '';
        final update = ev['partialResult'] ?? ev['result'] ?? ev['content'];
        final tc = _findToolCall(msgs, id);
        if (tc != null && update != null) {
          final content =
              update is Map ? (update['content'] ?? update) : update;
          final text = _extractText(content);
          final images = _extractImages(content);
          if (text.isNotEmpty) tc.resultText = text;
          if (images.isNotEmpty) {
            tc.images
              ..clear()
              ..addAll(images);
          }
        }
        break;

      case 'tool_execution_end':
        final id = (ev['toolCallId'] as String?) ?? '';
        final isErr = (ev['isError'] as bool?) ?? false;
        final res = ev['result'] as Map<String, dynamic>?;
        final text = _extractText(res?['content']);
        final images = _extractImages(res?['content']);
        final tc = _findToolCall(msgs, id);
        if (tc != null) {
          tc.isRunning = false;
          tc.isError = isErr;
          tc.resultText = text;
          if (images.isNotEmpty) {
            tc.images
              ..clear()
              ..addAll(images);
          }
        }
        break;

      case 'agent_settled':
        if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
          msgs.last.isStreaming = false;
        }
        _liveSnippetBySessionKey.remove(sessionKey);
        break;
    }
  }

  ToolCallBlock? _findToolCall(List<ChatMessage> msgs, String id) {
    if (id.isEmpty) return null;
    for (int i = msgs.length - 1; i >= 0; i--) {
      for (final tc in msgs[i].toolCalls) {
        if (tc.id == id) return tc;
      }
    }
    return null;
  }

  String _extractText(dynamic content) {
    if (content is String) return content;
    if (content is List) {
      final buf = StringBuffer();
      for (final b in content) {
        if (b is Map<String, dynamic> && b['type'] == 'text') {
          buf.write((b['text'] as String?) ?? '');
        }
      }
      return buf.toString();
    }
    return '';
  }

  List<ImageBlock> _extractImages(dynamic content) {
    if (content is! List) return const [];
    final images = <ImageBlock>[];
    for (final block in content) {
      if (block is Map && block['type'] == 'image') {
        final image = ImageBlock.fromJson(block);
        if (image != null) images.add(image);
      }
    }
    return images;
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final c in _conns.values) {
      c.reconnectTimer?.cancel();
      c.sub?.cancel();
      c.channel?.sink.close();
    }
    super.dispose();
  }
}
