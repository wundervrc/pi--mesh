import 'dart:convert';
import 'dart:typed_data';

class PairedMachine {
  final String machineId;
  final String hostname;
  final String url;
  final String deviceToken;
  final String os;

  const PairedMachine({
    required this.machineId,
    required this.hostname,
    required this.url,
    required this.deviceToken,
    required this.os,
  });

  factory PairedMachine.fromJson(Map<String, dynamic> j) => PairedMachine(
    machineId: j['machineId'] as String,
    hostname: j['hostname'] as String,
    url: j['url'] as String,
    deviceToken: j['deviceToken'] as String,
    os: (j['os'] as String?) ?? 'unknown',
  );

  Map<String, dynamic> toJson() => {
    'machineId': machineId,
    'hostname': hostname,
    'url': url,
    'deviceToken': deviceToken,
    'os': os,
  };
}

/// A machine-to-machine peer link reported by a paired daemon.
class LinkedPeer {
  const LinkedPeer({
    required this.machineId,
    required this.hostname,
    required this.url,
    required this.os,
    required this.linkedAt,
  });

  final String machineId;
  final String hostname;
  final String url;
  final String os;
  final String linkedAt;

  String get label => hostname.trim().isEmpty ? machineId : hostname.trim();

  factory LinkedPeer.fromJson(Map<String, dynamic> j) => LinkedPeer(
    machineId: (j['machineId'] as String?) ?? '',
    hostname: (j['hostname'] as String?) ?? '',
    url: (j['url'] as String?) ?? '',
    os: (j['os'] as String?) ?? 'unknown',
    linkedAt: (j['linkedAt'] as String?) ?? '',
  );
}

/// One directory plus the subdirectories the remote machine reported for it.
///
/// [path] is the resolved directory: when [MeshController.listDirs] is called
/// without a path the daemon answers with the remote machine's home directory,
/// which lets the New Session dialog prefill a sensible working directory.
class DirListing {
  const DirListing({required this.path, this.entries = const []});

  final String path;
  final List<String> entries;

  static const empty = DirListing(path: '');
}

/// A base64-encoded image block from Pi (user/assistant content or tool
/// output) or an image the app is about to send to Pi.
class ImageBlock {
  ImageBlock({required this.data, required this.mimeType});

  final String data;
  final String mimeType;
  Uint8List? _bytes;

  /// Decoded image bytes, cached after the first access.
  Uint8List get bytes {
    final cached = _bytes;
    if (cached != null) return cached;
    Uint8List decoded;
    try {
      decoded = base64Decode(data);
    } catch (_) {
      decoded = Uint8List(0);
    }
    _bytes = decoded;
    return decoded;
  }

  bool get hasData => data.trim().isNotEmpty;

  static ImageBlock? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final data = raw['data'];
    if (data is! String || data.trim().isEmpty) return null;
    final rawMime = raw['mimeType'] ?? raw['mime_type'];
    final mime =
        (rawMime is String && rawMime.trim().isNotEmpty)
            ? rawMime.trim()
            : 'image/png';
    return ImageBlock(data: data, mimeType: mime);
  }
}

enum SessionSource { rpc, tui, saved }

enum SessionStatus { idle, working, needsInput, compacting, stopped, error }

class ExtensionUiRequest {
  final String id;
  final String method;
  final String? title;
  final String? message;
  final List<String> options;
  final String? placeholder;
  final String? prefill;

  const ExtensionUiRequest({
    required this.id,
    required this.method,
    this.title,
    this.message,
    this.options = const [],
    this.placeholder,
    this.prefill,
  });

  factory ExtensionUiRequest.fromJson(Map<String, dynamic> j) =>
      ExtensionUiRequest(
        id: (j['id'] as String?) ?? '',
        method: (j['method'] as String?) ?? '',
        title: j['title'] as String?,
        message: j['message'] as String?,
        options:
            (j['options'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        placeholder: j['placeholder'] as String?,
        prefill: j['prefill'] as String?,
      );
}

class SessionSummary {
  final String machineId;
  final String machineHostname;
  final String id;
  final String? sessionFile;
  final String? name;
  final String cwd;
  final SessionSource source;
  final SessionStatus status;
  final String? model;
  final String? thinkingLevel;
  final int messageCount;
  final String? lastPreview;
  final String updatedAt;
  final ExtensionUiRequest? pendingDialog;

  const SessionSummary({
    required this.machineId,
    required this.machineHostname,
    required this.id,
    this.sessionFile,
    this.name,
    required this.cwd,
    required this.source,
    required this.status,
    this.model,
    this.thinkingLevel,
    required this.messageCount,
    this.lastPreview,
    required this.updatedAt,
    this.pendingDialog,
  });

  String get key => '$machineId::$id';

  /// True when Pi gave this session an explicit name.
  bool get hasExplicitName => (name?.trim() ?? '').isNotEmpty;

  /// Title shown for this session: an explicit Pi [name] always wins, then
  /// the [cwd] basename, then the last message preview for path-less chats.
  /// Lists therefore never render a bare `.` (the daemon default).
  String get displayTitle {
    if (hasExplicitName) return name!.trim();
    return folderLabel ?? subtitle ?? 'Untitled session';
  }

  /// Basename of [cwd], ignoring empty, `.` and `..` path segments. Returns
  /// null when the path carries no real folder name.
  String? get folderLabel {
    final cleaned = cwd.trim().replaceAll('\\', '/');
    final parts =
        cleaned
            .split('/')
            .where((p) => p.isNotEmpty && p != '.' && p != '..')
            .toList();
    if (parts.isNotEmpty) return parts.last;
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return null;
    return cleaned;
  }

  /// Single-line, whitespace-collapsed [lastPreview] for list subtitles.
  String? get subtitle {
    final raw = lastPreview;
    if (raw == null) return null;
    final cleaned = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    return cleaned.isEmpty ? null : cleaned;
  }

  bool get isLive => source == SessionSource.rpc || source == SessionSource.tui;

  factory SessionSummary.fromJson(
    Map<String, dynamic> j, {
    required String machineId,
    required String machineHostname,
  }) {
    final srcStr = (j['source'] as String?) ?? 'saved';
    final source = switch (srcStr) {
      'rpc' => SessionSource.rpc,
      'tui' => SessionSource.tui,
      _ => SessionSource.saved,
    };
    final stStr = (j['status'] as String?) ?? 'stopped';
    final status = switch (stStr) {
      'idle' => SessionStatus.idle,
      'working' => SessionStatus.working,
      'needs_input' => SessionStatus.needsInput,
      'compacting' => SessionStatus.compacting,
      'error' => SessionStatus.error,
      _ => SessionStatus.stopped,
    };
    return SessionSummary(
      machineId: machineId,
      machineHostname: machineHostname,
      id: j['id'] as String,
      sessionFile: j['sessionFile'] as String?,
      name: j['name'] as String?,
      cwd: (j['cwd'] as String?) ?? '.',
      source: source,
      status: status,
      model: j['model'] as String?,
      thinkingLevel: j['thinkingLevel'] as String?,
      messageCount: (j['messageCount'] as num?)?.toInt() ?? 0,
      lastPreview: j['lastPreview'] as String?,
      updatedAt: (j['updatedAt'] as String?) ?? '',
      pendingDialog:
          j['pendingDialog'] is Map<String, dynamic>
              ? ExtensionUiRequest.fromJson(
                j['pendingDialog'] as Map<String, dynamic>,
              )
              : null,
    );
  }
}

class ToolCallBlock {
  final String id;
  final String name;
  final String argsText;
  String? resultText;
  bool isError;
  bool isRunning;

  /// Images returned by the tool (for example a simulator screenshot).
  final List<ImageBlock> images;

  ToolCallBlock({
    required this.id,
    required this.name,
    required this.argsText,
    this.resultText,
    this.isError = false,
    this.isRunning = false,
    List<ImageBlock>? images,
  }) : images = images ?? [];
}

class ChatMessage {
  final String role; // user, assistant, toolResult, system, custom
  String text;
  String thinking;
  final List<ToolCallBlock> toolCalls;
  final List<ImageBlock> images;
  final String? model;
  bool isStreaming;

  ChatMessage({
    required this.role,
    this.text = '',
    this.thinking = '',
    List<ToolCallBlock>? toolCalls,
    List<ImageBlock>? images,
    this.model,
    this.isStreaming = false,
  }) : toolCalls = toolCalls ?? [],
       images = images ?? [];

  static ChatMessage? fromPiJson(Map<String, dynamic> msg) {
    final role = (msg['role'] as String?) ?? '';
    if (role == 'system') return null;

    if (role == 'toolResult') {
      return null; // Merged into matching ToolCallBlock when rendering.
    }

    final buf = StringBuffer();
    final thinkBuf = StringBuffer();
    final tools = <ToolCallBlock>[];
    final images = <ImageBlock>[];

    final content = msg['content'];
    if (content is String) {
      buf.write(content);
    } else if (content is List) {
      for (final block in content) {
        if (block is! Map<String, dynamic>) continue;
        final t = block['type'] as String?;
        if (t == 'text') {
          final txt = block['text'] as String?;
          if (txt != null) buf.write(txt);
        } else if (t == 'thinking') {
          final th = block['thinking'] as String?;
          if (th != null) thinkBuf.write(th);
        } else if (t == 'image') {
          final image = ImageBlock.fromJson(block);
          if (image != null) images.add(image);
        } else if (t == 'toolCall') {
          tools.add(
            ToolCallBlock(
              id: (block['id'] as String?) ?? '',
              name: (block['name'] as String?) ?? 'tool',
              argsText: (block['arguments'] ?? '').toString(),
            ),
          );
        }
      }
    }

    return ChatMessage(
      role: role.isEmpty ? 'assistant' : role,
      text: buf.toString(),
      thinking: thinkBuf.toString(),
      toolCalls: tools,
      images: images,
      model: msg['model'] as String?,
    );
  }
}

class SessionPaneRef {
  final String machineId;
  final String sessionId;

  const SessionPaneRef(this.machineId, this.sessionId);

  String get key => '$machineId::$sessionId';

  @override
  bool operator ==(Object other) =>
      other is SessionPaneRef &&
      other.machineId == machineId &&
      other.sessionId == sessionId;

  @override
  int get hashCode => Object.hash(machineId, sessionId);
}
