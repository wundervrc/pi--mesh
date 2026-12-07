import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../mesh_controller.dart';
import '../models.dart';
import 'dialogs.dart';

enum _PaneMenuAction { copyResume, rename, moveToSaved }

/// A self-contained live chat pane for one `(machineId, sessionId)` pair.
class SessionPane extends StatefulWidget {
  const SessionPane({
    super.key,
    required this.controller,
    required this.machineId,
    required this.sessionId,
    this.onClose,
    this.compact = false,
  });

  final MeshController controller;
  final String machineId;
  final String sessionId;
  final VoidCallback? onClose;

  /// Collapses the live header to a single ~40px row and tightens the
  /// composer. Used by the mobile `Chats` tab to maximise transcript space.
  final bool compact;

  @override
  State<SessionPane> createState() => _SessionPaneState();
}

class _SessionPaneState extends State<SessionPane> {
  /// Distance from the newest message that still counts as "at the bottom".
  static const double _bottomThreshold = 120;

  final ScrollController _scrollController = ScrollController();
  final TextEditingController _composer = TextEditingController();
  final FocusNode _composerFocus = FocusNode();
  final ImagePicker _imagePicker = ImagePicker();
  final List<ImageBlock> _attachedImages = [];
  String _streamingBehavior = 'steer';
  bool _sending = false;
  bool _pickingImage = false;

  /// True while the viewport shows (or is within [_bottomThreshold] of) the
  /// newest message, and also while the transcript does not scroll at all.
  bool _isAtBottom = true;

  /// Set while we scroll the list ourselves, so our own scroll notifications
  /// cannot flip [_isAtBottom] mid-jump or mid-animation.
  bool _programmaticScroll = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    widget.controller.addListener(_onControllerChanged);
    _loadSavedDraft();
  }

  @override
  void didUpdateWidget(SessionPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.machineId != widget.machineId ||
        oldWidget.sessionId != widget.sessionId) {
      _isAtBottom = true;
      _attachedImages.clear();
      _loadSavedDraft();
      _scheduleAutoScrollToBottom();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _scrollController.dispose();
    _composer.dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_programmaticScroll) return;
    final atBottom = _computeIsAtBottom();
    if (atBottom == _isAtBottom) return;
    setState(() => _isAtBottom = atBottom);
  }

  bool _computeIsAtBottom() {
    if (!_scrollController.hasClients) return true;
    final position = _scrollController.position;
    if (!position.hasContentDimensions) return true;
    if (position.maxScrollExtent <= 0) return true;
    return position.maxScrollExtent - position.pixels <= _bottomThreshold;
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
    // New messages and streaming deltas keep the view pinned to the bottom
    // only while the reader has not scrolled away from it.
    if (_isAtBottom) _scheduleAutoScrollToBottom();
  }

  void _scheduleAutoScrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoScrollToBottom());
  }

  /// Jumps straight to the newest message. Lazily built lists can only guess
  /// their full extent on the first pass, so this is retried for a few frames.
  void _autoScrollToBottom({int attempt = 0}) {
    if (!mounted || _programmaticScroll || !_isAtBottom) return;
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    if (!position.hasContentDimensions) return;
    if (position.maxScrollExtent - position.pixels <= 0.5) return;
    _programmaticScroll = true;
    _scrollController.jumpTo(position.maxScrollExtent);
    _programmaticScroll = false;
    if (attempt < 3) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        final current = _scrollController.position;
        if (current.maxScrollExtent - current.pixels <= 0.5) return;
        _autoScrollToBottom(attempt: attempt + 1);
      });
    }
  }

  /// Discord-style "jump to latest": glide to the bottom and resume
  /// auto-scrolling for new messages.
  Future<void> _jumpToBottom() async {
    if (!_scrollController.hasClients) return;
    setState(() => _isAtBottom = true);
    _programmaticScroll = true;
    try {
      await _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    } catch (_) {
      // The list was detached mid-animation; nothing left to scroll.
    }
    _programmaticScroll = false;
    if (!mounted) return;
    setState(() => _isAtBottom = true);
    _scheduleAutoScrollToBottom();
  }

  bool _isWorking(SessionSummary session) =>
      session.status == SessionStatus.working ||
      session.status == SessionStatus.compacting;

  /// Loads the auto-saved draft for the current chat into the composer.
  void _loadSavedDraft() {
    final draft = widget.controller.draftFor(
      widget.machineId,
      widget.sessionId,
    );
    if (_composer.text == draft) return;
    _composer.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
  }

  void _onComposerChanged(String text) {
    widget.controller.setDraft(widget.machineId, widget.sessionId, text);
  }

  Future<void> _pickImage() async {
    if (_pickingImage || _sending) return;
    setState(() => _pickingImage = true);
    try {
      final picked = await _imagePicker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 2048,
        imageQuality: 90,
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      if (bytes.isEmpty) return;
      final image = ImageBlock(
        data: base64Encode(bytes),
        mimeType: _mimeTypeForName(picked.name),
      );
      if (!mounted) return;
      setState(() => _attachedImages.add(image));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not attach photo: $error')));
    } finally {
      if (mounted) setState(() => _pickingImage = false);
    }
  }

  String _mimeTypeForName(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.bmp')) return 'image/bmp';
    if (lower.endsWith('.heic')) return 'image/heic';
    return 'image/png';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = widget.controller.findSession(
      widget.machineId,
      widget.sessionId,
    );

    if (session == null) {
      return _MissingSessionCard(
        machineId: widget.machineId,
        sessionId: widget.sessionId,
        onClose: widget.onClose,
      );
    }

    final messages = widget.controller.messagesFor(
      widget.machineId,
      widget.sessionId,
    );

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          _buildHeader(context, session),
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child:
                      messages.isEmpty
                          ? _buildEmptyBody(context, session)
                          : _buildMessages(context, messages),
                ),
                if (!_isAtBottom && messages.isNotEmpty)
                  Positioned(
                    right: 12,
                    bottom: 10,
                    child: _JumpToBottomButton(onPressed: _jumpToBottom),
                  ),
              ],
            ),
          ),
          if (session.pendingDialog != null)
            _ExtensionDialogBanner(
              key: ValueKey(session.pendingDialog!.id),
              controller: widget.controller,
              machineId: widget.machineId,
              sessionId: widget.sessionId,
              dialog: session.pendingDialog!,
            ),
          _buildComposer(context, session),
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context, SessionSummary session) {
    if (widget.compact) return _buildCompactHeader(context, session);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final working = _isWorking(session);

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        border: Border(
          bottom: BorderSide(
            color: colors.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 420;
          return Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      session.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Flexible(
                          child: _MetaPill(
                            icon: Icons.dns_outlined,
                            label: session.machineHostname,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(child: _StatusPill(session: session)),
                        if (!narrow) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              session.cwd,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colors.onSurfaceVariant,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (!narrow) ...[
                const SizedBox(width: 6),
                _SourceBadge(source: session.source),
              ],
              const SizedBox(width: 2),
              _PaneIconAction(
                icon: Icons.terminal_outlined,
                tooltip: 'Copy Terminal Resume Command',
                onPressed:
                    session.sessionFile == null
                        ? null
                        : () => _copyResumeCommand(context, session),
              ),
              _PaneIconAction(
                icon: Icons.stop_circle_outlined,
                tooltip: 'Abort',
                color: colors.error,
                onPressed:
                    working
                        ? () => widget.controller.abortSession(
                          widget.machineId,
                          widget.sessionId,
                        )
                        : null,
              ),
              _PaneIconAction(
                icon: Icons.close,
                tooltip: 'Close Pane',
                onPressed:
                    widget.onClose ??
                    () => widget.controller.closeSessionPane(
                      SessionPaneRef(widget.machineId, widget.sessionId),
                    ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// One ~46px row: status dot, title, machine pill, then generous 40x40
  /// touch targets for Abort (while working), secondary actions and Close.
  /// The working directory moves into the title tooltip to save a line.
  Widget _buildCompactHeader(BuildContext context, SessionSummary session) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final working = _isWorking(session);
    final (statusLabel, statusColor) = _statusInfo(session, colors);

    return Container(
      key: const ValueKey('session-pane-header'),
      height: 46,
      padding: const EdgeInsets.only(left: 10, right: 2),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        border: Border(
          bottom: BorderSide(
            color: colors.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
      ),
      child: Row(
        children: [
          Tooltip(
            message: statusLabel,
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: statusColor,
                shape: BoxShape.circle,
              ),
            ),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Tooltip(
              message: session.cwd,
              waitDuration: const Duration(milliseconds: 350),
              child: Text(
                session.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  fontSize: 13.5,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 96),
            child: Tooltip(
              message: '${session.machineHostname} - ${session.cwd}',
              child: _MetaPill(
                icon: Icons.dns_outlined,
                label: session.machineHostname,
                dense: true,
              ),
            ),
          ),
          if (working)
            _PaneIconAction(
              icon: Icons.stop_circle_outlined,
              tooltip: 'Abort',
              dense: true,
              color: colors.error,
              onPressed:
                  () => widget.controller.abortSession(
                    widget.machineId,
                    widget.sessionId,
                  ),
            ),
          SizedBox(
            width: 40,
            height: 40,
            child: PopupMenuButton<_PaneMenuAction>(
              key: const ValueKey('session-more-actions'),
              tooltip: 'More actions',
              padding: EdgeInsets.zero,
              iconSize: 20,
              constraints: const BoxConstraints(minWidth: 280, maxWidth: 340),
              icon: Icon(
                Icons.more_horiz,
                size: 20,
                color: colors.onSurfaceVariant,
              ),
              onSelected: (action) {
                switch (action) {
                  case _PaneMenuAction.copyResume:
                    _copyResumeCommand(context, session);
                    break;
                  case _PaneMenuAction.rename:
                    _renameSession(context, session);
                    break;
                  case _PaneMenuAction.moveToSaved:
                    _moveToSaved(context, session);
                    break;
                }
              },
              itemBuilder:
                  (context) => [
                    PopupMenuItem<_PaneMenuAction>(
                      value: _PaneMenuAction.copyResume,
                      enabled: session.sessionFile != null,
                      child: const Row(
                        children: [
                          Icon(Icons.terminal_outlined, size: 18),
                          SizedBox(width: 10),
                          Flexible(child: Text('Copy Terminal Resume Command')),
                        ],
                      ),
                    ),
                    // Rename works for every session, saved transcripts
                    // included; moving to Saved only makes sense while live.
                    PopupMenuItem<_PaneMenuAction>(
                      value: _PaneMenuAction.rename,
                      child: const Row(
                        children: [
                          Icon(Icons.drive_file_rename_outline, size: 18),
                          SizedBox(width: 10),
                          Flexible(child: Text('Rename session')),
                        ],
                      ),
                    ),
                    if (session.isLive)
                      PopupMenuItem<_PaneMenuAction>(
                        value: _PaneMenuAction.moveToSaved,
                        child: const Row(
                          children: [
                            Icon(Icons.bedtime_outlined, size: 18),
                            SizedBox(width: 10),
                            Flexible(child: Text('Move to Saved')),
                          ],
                        ),
                      ),
                  ],
            ),
          ),
          _PaneIconAction(
            icon: Icons.close,
            tooltip: 'Close Pane',
            dense: true,
            onPressed:
                widget.onClose ??
                () => widget.controller.closeSessionPane(
                  SessionPaneRef(widget.machineId, widget.sessionId),
                ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyBody(BuildContext context, SessionSummary session) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              session.source == SessionSource.saved
                  ? Icons.history_toggle_off
                  : Icons.forum_outlined,
              size: 42,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 12),
            Text(
              session.source == SessionSource.saved
                  ? 'Saved session. Send a prompt to resume it remotely.'
                  : 'No messages yet. Say hello to Pi.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessages(BuildContext context, List<ChatMessage> messages) {
    // First paint, and any rebuild while pinned to the bottom, lands on the
    // newest message instead of the top of the transcript.
    if (_isAtBottom) _scheduleAutoScrollToBottom();
    return ListView.builder(
      controller: _scrollController,
      padding:
          widget.compact
              ? const EdgeInsets.fromLTRB(8, 8, 8, 6)
              : const EdgeInsets.fromLTRB(12, 10, 12, 6),
      itemCount: messages.length,
      itemBuilder:
          (context, index) => Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: _ChatBubble(message: messages[index], dense: widget.compact),
          ),
    );
  }

  Widget _buildComposer(BuildContext context, SessionSummary session) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final working = _isWorking(session);
    final saved = session.source == SessionSource.saved;

    return Container(
      padding:
          widget.compact
              ? const EdgeInsets.fromLTRB(8, 6, 8, 8)
              : const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        border: Border(
          top: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.45)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (working)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'Working - reply mode',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment<String>(
                        value: 'steer',
                        icon: Icon(Icons.alt_route, size: 15),
                        label: Text('Steer'),
                      ),
                      ButtonSegment<String>(
                        value: 'followUp',
                        icon: Icon(Icons.queue_outlined, size: 15),
                        label: Text('Follow-up'),
                      ),
                    ],
                    selected: {_streamingBehavior},
                    onSelectionChanged: (selection) {
                      setState(() => _streamingBehavior = selection.first);
                    },
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ],
              ),
            ),
          if (_attachedImages.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final image in _attachedImages)
                    _AttachmentChip(
                      image: image,
                      onRemove:
                          () => setState(() => _attachedImages.remove(image)),
                    ),
                ],
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _composer,
                  focusNode: _composerFocus,
                  minLines: 1,
                  maxLines: 5,
                  textInputAction: TextInputAction.newline,
                  style: theme.textTheme.bodyMedium,
                  onChanged: _onComposerChanged,
                  decoration: InputDecoration(
                    hintText:
                        saved ? 'Resume with a prompt...' : 'Message Pi...',
                    isDense: true,
                    filled: true,
                    fillColor: colors.surfaceContainerHighest,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                key: const ValueKey('attach-photo'),
                tooltip: 'Attach photo',
                onPressed: _sending || _pickingImage ? null : _pickImage,
                icon:
                    _pickingImage
                        ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                        : const Icon(Icons.image_outlined, size: 22),
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                style: IconButton.styleFrom(
                  foregroundColor: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 4),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                onPressed: _sending ? null : () => _send(session),
                icon:
                    _sending
                        ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                        : const Icon(Icons.send_rounded, size: 17),
                label: const Text('Send'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _send(SessionSummary session) async {
    final text = _composer.text.trim();
    final images = List<ImageBlock>.of(_attachedImages);
    if ((text.isEmpty && images.isEmpty) || _sending) return;
    setState(() => _sending = true);
    try {
      if (session.source == SessionSource.saved) {
        final resumed = await widget.controller.startSession(
          machineId: widget.machineId,
          cwd: session.cwd,
          sessionFile: session.sessionFile,
          name: session.name,
        );
        if (resumed == null) {
          throw Exception('The machine did not return a resumed session.');
        }
        widget.controller.sendPrompt(
          widget.machineId,
          resumed.id,
          text,
          images: images,
          streamingBehavior: _isWorking(session) ? _streamingBehavior : null,
        );
        widget.controller.closeSessionPane(
          SessionPaneRef(widget.machineId, widget.sessionId),
        );
      } else {
        widget.controller.sendPrompt(
          widget.machineId,
          widget.sessionId,
          text,
          images: images,
          streamingBehavior: _isWorking(session) ? _streamingBehavior : null,
        );
      }
      widget.controller.setDraft(widget.machineId, widget.sessionId, '');
      _composer.clear();
      if (mounted) {
        setState(() => _attachedImages.clear());
        _composerFocus.requestFocus();
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Send failed: $error')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// Opens the rename dialog and dispatches `rename_session` for any
  /// session: live RPC/TUI chats and Saved transcripts alike.
  Future<void> _renameSession(
    BuildContext context,
    SessionSummary session,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final name = await showRenameSessionDialog(
      context,
      currentName: session.displayTitle,
    );
    if (name == null || !mounted) return;
    if (name == session.name?.trim()) return;
    widget.controller.renameSession(widget.machineId, widget.sessionId, name);
    messenger.showSnackBar(
      SnackBar(
        content: Text('Renamed session to "$name"'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// Moves a live session (RPC or TUI) back to Saved.
  Future<void> _moveToSaved(
    BuildContext context,
    SessionSummary session,
  ) async {
    if (!session.isLive) return;
    widget.controller.stopSession(widget.machineId, widget.sessionId);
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

  Future<void> _copyResumeCommand(
    BuildContext context,
    SessionSummary session,
  ) async {
    final file = session.sessionFile;
    if (file == null) return;
    final command = 'pi --session $file';
    await Clipboard.setData(ClipboardData(text: command));
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Copied: $command')));
  }
}

/// Discord-style floating control that appears once the reader scrolls away
/// from the newest message. Tapping it glides back down and re-arms
/// auto-scroll.
class _JumpToBottomButton extends StatelessWidget {
  const _JumpToBottomButton({required this.onPressed});

  static const double _size = 38;

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: 'Jump to latest',
      child: DecoratedBox(
        key: const ValueKey('jump-to-bottom'),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Material(
          color: colors.surfaceContainerHighest,
          elevation: 0,
          shape: CircleBorder(
            side: BorderSide(
              color: colors.outlineVariant.withValues(alpha: 0.9),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: _size,
              height: _size,
              child: Icon(
                Icons.keyboard_arrow_down,
                size: 22,
                color: colors.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MissingSessionCard extends StatelessWidget {
  const _MissingSessionCard({
    required this.machineId,
    required this.sessionId,
    this.onClose,
  });

  final String machineId;
  final String sessionId;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.link_off, size: 36),
              const SizedBox(height: 10),
              Text(
                'Session $sessionId is no longer available on $machineId.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium,
              ),
              if (onClose != null) ...[
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: onClose,
                  child: const Text('Close Pane'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceBadge extends StatelessWidget {
  const _SourceBadge({required this.source});

  final SessionSource source;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (label, color) = switch (source) {
      SessionSource.tui => ('TUI', colors.tertiary),
      SessionSource.rpc => ('RPC', colors.primary),
      SessionSource.saved => ('Saved', colors.onSurfaceVariant),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.session});

  final SessionSummary session;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (label, color) = _statusInfo(session, colors);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

(String, Color) _statusInfo(SessionSummary session, ColorScheme colors) {
  if (session.source == SessionSource.saved) {
    return ('Saved', colors.onSurfaceVariant);
  }
  return switch (session.status) {
    SessionStatus.working ||
    SessionStatus.compacting => ('Working', colors.primary),
    SessionStatus.needsInput => ('Needs Input', colors.tertiary),
    SessionStatus.error => ('Error', colors.error),
    _ => ('Idle', colors.secondary),
  };
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    required this.icon,
    required this.label,
    this.dense = false,
  });

  final IconData icon;
  final String label;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: dense ? 6 : 7,
        vertical: dense ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: dense ? 10 : 11, color: colors.onSurfaceVariant),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: dense ? 9.5 : 10.5,
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A compact, tooltip-only action used in the pane header so the title row
/// never wraps, even on narrow phones.
class _PaneIconAction extends StatelessWidget {
  const _PaneIconAction({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color,
    this.dense = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final Color? color;

  /// 40px square with 20px icons for the compact header's phone touch targets.
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = color ?? colors.onSurfaceVariant;
    final side = dense ? 40.0 : 34.0;
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, size: dense ? 20 : 18),
      style: IconButton.styleFrom(
        foregroundColor: foreground,
        disabledForegroundColor: colors.onSurfaceVariant.withValues(
          alpha: 0.32,
        ),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.zero,
        minimumSize: Size(side, side),
        maximumSize: Size(side, side),
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  const _ChatBubble({required this.message, this.dense = false});

  final ChatMessage message;

  /// Phone layout: slightly tighter inner padding and inline gaps.
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isUser = message.role == 'user';
    final background =
        isUser
            ? colors.primaryContainer.withValues(alpha: 0.5)
            : colors.surfaceContainerHigh;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 760),
        padding:
            dense
                ? const EdgeInsets.fromLTRB(10, 6, 10, 7)
                : const EdgeInsets.fromLTRB(12, 7, 12, 8),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(14),
            topRight: const Radius.circular(14),
            bottomLeft: Radius.circular(isUser ? 14 : 4),
            bottomRight: Radius.circular(isUser ? 4 : 14),
          ),
          border: Border.all(
            color: (isUser ? colors.primary : colors.outlineVariant).withValues(
              alpha: isUser ? 0.25 : 0.4,
            ),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  isUser ? 'You' : 'Pi',
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: isUser ? colors.primary : colors.tertiary,
                    letterSpacing: 0.4,
                  ),
                ),
                if (message.model != null) ...[
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      message.model!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        fontSize: 9.5,
                      ),
                    ),
                  ),
                ],
                if (message.isStreaming) ...[
                  const SizedBox(width: 7),
                  SizedBox(
                    width: 9,
                    height: 9,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.5,
                      color: colors.primary,
                    ),
                  ),
                ],
              ],
            ),
            if (message.thinking.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              _ThinkingSection(text: message.thinking),
            ],
            if (message.text.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              _RichMessageText(text: message.text),
            ],
            if (message.images.isNotEmpty) ...[
              const SizedBox(height: 5),
              _MessageImages(images: message.images),
            ],
            if (message.text.isEmpty &&
                message.toolCalls.isEmpty &&
                message.images.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  message.isStreaming ? 'Thinking...' : '',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontStyle: FontStyle.italic,
                  ),
                ),
              ),
            for (final tool in message.toolCalls) ...[
              const SizedBox(height: 5),
              _ToolCallCard(tool: tool),
            ],
          ],
        ),
      ),
    );
  }
}

class _ThinkingSection extends StatelessWidget {
  const _ThinkingSection({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.surface.withValues(alpha: 0.55),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(9),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.4)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: theme.copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 9),
          childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
          minTileHeight: 34,
          dense: true,
          leading: Icon(
            Icons.psychology_outlined,
            size: 16,
            color: colors.tertiary,
          ),
          title: Text(
            'Thinking',
            style: theme.textTheme.labelMedium?.copyWith(
              color: colors.tertiary,
              fontWeight: FontWeight.w700,
            ),
          ),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: SelectableText(
                text,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TextSegment {
  const _TextSegment(this.text, {this.code = false, this.language});

  final String text;
  final bool code;
  final String? language;
}

class _RichMessageText extends StatelessWidget {
  const _RichMessageText({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final segments = _splitCode(text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final segment in segments)
          if (segment.code)
            _CodeBlock(segment: segment)
          else if (segment.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: SelectableText(
                segment.text.trimRight(),
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.42),
              ),
            ),
      ],
    );
  }
}

class _CodeBlock extends StatelessWidget {
  const _CodeBlock({required this.segment});

  final _TextSegment segment;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 4, bottom: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF090B10),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: 0.5),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(8),
              ),
            ),
            child: Text(
              (segment.language == null || segment.language!.trim().isEmpty)
                  ? 'code'
                  : segment.language!.trim(),
              style: TextStyle(
                fontSize: 9.5,
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5,
              ),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(10),
            child: SelectableText(
              segment.text.trimRight(),
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                height: 1.45,
                color: Color(0xFFD8E1F0),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

List<_TextSegment> _splitCode(String text) {
  final segments = <_TextSegment>[];
  final pattern = RegExp(r'```([^\n]*)\n?([\s\S]*?)```');
  var cursor = 0;
  for (final match in pattern.allMatches(text)) {
    if (match.start > cursor) {
      segments.add(_TextSegment(text.substring(cursor, match.start)));
    }
    segments.add(
      _TextSegment(match.group(2) ?? '', code: true, language: match.group(1)),
    );
    cursor = match.end;
  }
  if (cursor < text.length) {
    segments.add(_TextSegment(text.substring(cursor)));
  }
  return segments;
}

class _ToolCallCard extends StatelessWidget {
  const _ToolCallCard({required this.tool});

  final ToolCallBlock tool;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final statusColor =
        tool.isRunning
            ? colors.primary
            : tool.isError
            ? colors.error
            : colors.tertiary;
    final statusLabel =
        tool.isRunning
            ? 'Running'
            : tool.isError
            ? 'Failed'
            : 'OK';

    return Material(
      color: colors.surface.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(9),
        side: BorderSide(color: statusColor.withValues(alpha: 0.3)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: theme.copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 9),
          childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
          minTileHeight: 34,
          dense: true,
          leading:
              tool.isRunning
                  ? SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: statusColor,
                    ),
                  )
                  : Icon(
                    tool.isError
                        ? Icons.error_outline
                        : Icons.check_circle_outline,
                    size: 17,
                    color: statusColor,
                  ),
          title: Row(
            children: [
              Flexible(
                child: Text(
                  tool.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                statusLabel,
                style: TextStyle(
                  color: statusColor,
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          // Tool screenshots stay visible even while the text output is
          // collapsed, so simulator shots and generated UI prototypes pop.
          subtitle:
              tool.images.isEmpty
                  ? null
                  : Padding(
                    padding: const EdgeInsets.only(top: 4, bottom: 2),
                    child: _MessageImages(
                      images: tool.images,
                      thumbWidth: 104,
                      thumbHeight: 78,
                    ),
                  ),
          children: [
            if (tool.argsText.trim().isNotEmpty) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Arguments',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 3),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFF090B10),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: SelectableText(
                  tool.argsText,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: Color(0xFFD8E1F0),
                  ),
                ),
              ),
              const SizedBox(height: 7),
            ],
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                tool.resultText == null || tool.resultText!.isEmpty
                    ? (tool.isRunning ? 'Waiting for output...' : 'No output')
                    : 'Result',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: tool.isError ? colors.error : colors.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (tool.resultText != null && tool.resultText!.isNotEmpty) ...[
              const SizedBox(height: 3),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color:
                      tool.isError
                          ? colors.errorContainer.withValues(alpha: 0.3)
                          : const Color(0xFF090B10),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: SelectableText(
                  tool.resultText!,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color:
                        tool.isError
                            ? colors.onErrorContainer
                            : const Color(0xFFD8E1F0),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ExtensionDialogBanner extends StatefulWidget {
  const _ExtensionDialogBanner({
    super.key,
    required this.controller,
    required this.machineId,
    required this.sessionId,
    required this.dialog,
  });

  final MeshController controller;
  final String machineId;
  final String sessionId;
  final ExtensionUiRequest dialog;

  @override
  State<_ExtensionDialogBanner> createState() => _ExtensionDialogBannerState();
}

class _ExtensionDialogBannerState extends State<_ExtensionDialogBanner> {
  late final TextEditingController _valueController = TextEditingController(
    text: widget.dialog.prefill ?? '',
  );

  @override
  void dispose() {
    _valueController.dispose();
    super.dispose();
  }

  void _respond({String? value, bool? confirmed, bool? cancelled}) {
    widget.controller.respondUi(
      widget.machineId,
      widget.sessionId,
      dialogId: widget.dialog.id,
      value: value,
      confirmed: confirmed,
      cancelled: cancelled,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final method = widget.dialog.method.toLowerCase();
    final isConfirm = method == 'confirm';
    final isSelect = method == 'select';
    final isInput = method == 'input' || method == 'editor';

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: colors.primaryContainer.withValues(alpha: 0.38),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.primary.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.extension_outlined, size: 16, color: colors.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  widget.dialog.title ?? 'Extension request',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colors.primary,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Cancel',
                onPressed: () => _respond(cancelled: true),
                icon: const Icon(Icons.close, size: 16),
              ),
            ],
          ),
          if (widget.dialog.message != null) ...[
            const SizedBox(height: 2),
            Text(widget.dialog.message!, style: theme.textTheme.bodySmall),
          ],
          const SizedBox(height: 8),
          if (isConfirm)
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: () => _respond(confirmed: true),
                  child: const Text('Confirm'),
                ),
                TextButton(
                  onPressed: () => _respond(cancelled: true),
                  child: const Text('Cancel'),
                ),
              ],
            )
          else if (isSelect)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final option in widget.dialog.options)
                  ActionChip(
                    label: Text(option),
                    onPressed: () => _respond(value: option),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.close, size: 13),
                  label: const Text('Cancel'),
                  onPressed: () => _respond(cancelled: true),
                ),
              ],
            )
          else if (isInput)
            Column(
              children: [
                TextField(
                  controller: _valueController,
                  minLines: 1,
                  maxLines: method == 'editor' ? 6 : 3,
                  decoration: InputDecoration(
                    hintText: widget.dialog.placeholder ?? 'Type a value...',
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => _respond(cancelled: true),
                      child: const Text('Cancel'),
                    ),
                    const SizedBox(width: 6),
                    FilledButton(
                      onPressed: () => _respond(value: _valueController.text),
                      child: const Text('Submit'),
                    ),
                  ],
                ),
              ],
            )
          else
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: () => _respond(cancelled: true),
                  child: const Text('Dismiss'),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// Inline thumbnails for images in a chat bubble or tool result.
class _MessageImages extends StatelessWidget {
  const _MessageImages({
    required this.images,
    this.thumbWidth = 136,
    this.thumbHeight = 102,
  });

  final List<ImageBlock> images;
  final double thumbWidth;
  final double thumbHeight;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 7,
      runSpacing: 7,
      children: [
        for (final image in images)
          _ImageThumb(image: image, width: thumbWidth, height: thumbHeight),
      ],
    );
  }
}

class _ImageThumb extends StatelessWidget {
  const _ImageThumb({
    required this.image,
    required this.width,
    required this.height,
  });

  final ImageBlock image;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: 'Tap to view image',
      child: GestureDetector(
        onTap: () => showImageLightbox(context, image),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(9),
          child: Container(
            width: width,
            height: height,
            color: colors.surfaceContainerHighest,
            child: Image.memory(
              image.bytes,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder:
                  (context, error, stackTrace) => Center(
                    child: Icon(
                      Icons.broken_image_outlined,
                      size: 22,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Removable thumbnail shown above the composer for a picked photo.
class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({required this.image, required this.onRemove});

  final ImageBlock image;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      height: 44,
      padding: const EdgeInsets.fromLTRB(3, 3, 4, 3),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: SizedBox(
              width: 38,
              height: 38,
              child: Image.memory(
                image.bytes,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder:
                    (context, error, stackTrace) => Icon(
                      Icons.image_outlined,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
              ),
            ),
          ),
          const SizedBox(width: 7),
          Text(
            'Photo',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(width: 2),
          InkWell(
            onTap: onRemove,
            customBorder: const CircleBorder(),
            child: Tooltip(
              message: 'Remove photo',
              child: SizedBox(
                width: 32,
                height: 38,
                child: Icon(
                  Icons.close,
                  size: 16,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens a dark, pinch-to-zoom full-screen view of [image].
Future<void> showImageLightbox(BuildContext context, ImageBlock image) {
  return showDialog<void>(
    context: context,
    useSafeArea: false,
    barrierColor: Colors.black.withValues(alpha: 0.92),
    builder: (context) => _ImageLightbox(image: image),
  );
}

class _ImageLightbox extends StatelessWidget {
  const _ImageLightbox({required this.image});

  final ImageBlock image;

  @override
  Widget build(BuildContext context) {
    return Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: Stack(
        children: [
          Positioned.fill(
            child: InteractiveViewer(
              minScale: 0.7,
              maxScale: 6,
              boundaryMargin: const EdgeInsets.all(48),
              child: Center(
                child: Image.memory(
                  image.bytes,
                  fit: BoxFit.contain,
                  errorBuilder:
                      (context, error, stackTrace) => const Icon(
                        Icons.broken_image_outlined,
                        size: 48,
                        color: Colors.white54,
                      ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 6,
            right: 6,
            child: SafeArea(
              child: IconButton(
                key: const ValueKey('image-lightbox-close'),
                tooltip: 'Close image',
                onPressed: () => Navigator.of(context).pop(),
                style: IconButton.styleFrom(
                  backgroundColor: Colors.black.withValues(alpha: 0.55),
                  foregroundColor: Colors.white,
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.close, size: 26),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
