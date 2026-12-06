import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

/// Opens the full-screen QR scanner and resolves with the first non-empty
/// barcode payload that was read, or `null` when the user closes the scanner.
///
/// Only Android and iOS provide a camera implementation, so callers should
/// check [ScannerPage.isSupported] before pushing this page.
Future<String?> showQrScannerPage(BuildContext context) {
  return Navigator.of(context).push<String>(
    MaterialPageRoute<String>(
      builder: (_) => const QrScannerPage(),
      fullscreenDialog: true,
    ),
  );
}

/// A pairing payload decoded from a scanned QR code.
class PairQrPayload {
  const PairQrPayload({
    required this.raw,
    this.link,
    this.url,
    this.code,
    this.hostname,
  });

  /// The exact (trimmed) string that was encoded in the QR code.
  final String raw;

  /// The `pimesh://pair?...` link, when the payload was one.
  final String? link;

  /// The Tailscale base URL of the daemon, when it could be decoded.
  final String? url;

  /// The pairing code, when it could be decoded.
  final String? code;

  /// The hostname reported by the daemon, when the payload contained one.
  final String? hostname;

  /// Whether the payload carries both halves needed to pair a machine.
  bool get isComplete =>
      (url?.isNotEmpty ?? false) && (code?.isNotEmpty ?? false);

  @override
  String toString() =>
      'PairQrPayload(url: $url, code: $code, hostname: $hostname)';
}

String? _clean(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// Decodes a scanned QR payload.
///
/// Supports the `pi-mesh-daemon pair` JSON payload
/// (`{"url":...,"code":...,"hostname":...}`), a `pimesh://pair?...` link,
/// and a bare Tailscale URL. Unknown payloads are returned as-is so the
/// caller can decide what to do with them.
PairQrPayload parsePairQrPayload(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return const PairQrPayload(raw: '');

  if (value.startsWith('{')) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map) {
        return PairQrPayload(
          raw: value,
          url: _clean(decoded['url']),
          code: _clean(decoded['code']),
          hostname: _clean(decoded['hostname']),
        );
      }
    } on FormatException {
      // Not JSON after all; fall through to the link parsing below.
    }
  }

  final uri = Uri.tryParse(value);
  if (uri != null) {
    if (uri.scheme == 'pimesh') {
      return PairQrPayload(
        raw: value,
        link: value,
        url: _clean(uri.queryParameters['url']),
        code: _clean(uri.queryParameters['code']),
        hostname: _clean(uri.queryParameters['hostname']),
      );
    }
    if (uri.scheme == 'http' || uri.scheme == 'https') {
      return PairQrPayload(raw: value, url: value);
    }
  }

  return PairQrPayload(raw: value);
}

/// Full-screen dark QR scanner used to pair a machine.
class QrScannerPage extends StatefulWidget {
  const QrScannerPage({super.key});

  @override
  State<QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<QrScannerPage> {
  final MobileScannerController _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );

  /// Guards against reporting more than one barcode.
  bool _handled = false;
  String? _message;

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  void _finish(String value) {
    if (_handled) return;
    _handled = true;
    // The scan result is delivered first; Dart runs the current microtask
    // before the route animation starts, so this pops exactly once.
    unawaited(_controller.stop());
    Navigator.of(context).pop(value);
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled || !mounted) return;
    for (final barcode in capture.barcodes) {
      final value = barcode.rawValue?.trim();
      if (value == null || value.isEmpty) continue;
      _finish(value);
      return;
    }
  }

  Future<void> _toggleTorch() async {
    try {
      await _controller.toggleTorch();
    } on MobileScannerException catch (error) {
      if (!mounted) return;
      setState(
        () => _message = error.errorDetails?.message ?? error.toString(),
      );
    }
  }

  Future<void> _switchCamera() async {
    try {
      await _controller.switchCamera();
      if (!mounted) return;
      setState(() => _message = null);
    } on MobileScannerException catch (error) {
      if (!mounted) return;
      setState(
        () => _message = error.errorDetails?.message ?? error.toString(),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    return Scaffold(
      backgroundColor: const Color(0xFF000000),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            fit: BoxFit.cover,
            placeholderBuilder:
                (_) => const ColoredBox(color: Color(0xFF000000)),
            errorBuilder: (context, error) => _ScannerError(error: error),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.biggest;
              final side = math.min(size.width, size.height) * 0.68;
              final window = Rect.fromCenter(
                center: Offset(size.width / 2, size.height / 2 - 8),
                width: side,
                height: side,
              );
              return IgnorePointer(
                child: CustomPaint(
                  painter: _ViewfinderPainter(window: window, color: accent),
                ),
              );
            },
          ),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
                  child: Row(
                    children: [
                      _GlassIconButton(
                        icon: Icons.close,
                        tooltip: 'Close scanner',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                      const Spacer(),
                      ValueListenableBuilder<MobileScannerState>(
                        valueListenable: _controller,
                        builder: (context, state, _) {
                          final torchOn =
                              state.torchState == TorchState.on ||
                              state.torchState == TorchState.auto;
                          final canToggle =
                              state.isRunning &&
                              state.torchState != TorchState.unavailable;
                          return _GlassIconButton(
                            icon:
                                torchOn
                                    ? Icons.flashlight_on
                                    : Icons.flashlight_off,
                            tooltip:
                                torchOn ? 'Turn torch off' : 'Turn torch on',
                            active: torchOn,
                            onPressed: canToggle ? _toggleTorch : null,
                          );
                        },
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  child: Text(
                    _message ??
                        'Point your camera at the pi--mesh pairing QR code',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color:
                          _message == null
                              ? Colors.white70
                              : theme.colorScheme.error,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                ValueListenableBuilder<MobileScannerState>(
                  valueListenable: _controller,
                  builder: (context, state, _) {
                    // Treat an unknown camera count as flippable so the
                    // button stays usable on platforms that do not report it.
                    final cameraCount = state.availableCameras ?? 2;
                    final canFlip = state.isRunning && cameraCount > 1;
                    return _GlassIconButton(
                      icon: Icons.flip_camera_ios_outlined,
                      tooltip: 'Switch camera',
                      large: true,
                      onPressed: canFlip ? _switchCamera : null,
                    );
                  },
                ),
                const SizedBox(height: 26),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ScannerError extends StatelessWidget {
  const _ScannerError({required this.error});

  final MobileScannerException error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final permissionDenied =
        error.errorCode == MobileScannerErrorCode.permissionDenied;
    return ColoredBox(
      color: const Color(0xFF000000),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                permissionDenied
                    ? Icons.no_photography_outlined
                    : Icons.error_outline,
                size: 40,
                color: theme.colorScheme.error,
              ),
              const SizedBox(height: 14),
              Text(
                permissionDenied
                    ? 'Camera access is required to scan QR codes.'
                    : 'The camera could not be started.',
                textAlign: TextAlign.center,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                permissionDenied
                    ? 'Allow camera access for pi--mesh in the system settings, '
                        'then open the scanner again.'
                    : (error.errorDetails?.message ?? error.errorCode.message),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: Colors.white60,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GlassIconButton extends StatelessWidget {
  const _GlassIconButton({
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.active = false,
    this.large = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool active;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Material(
      color: Colors.black.withValues(alpha: 0.5),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: IconButton(
        tooltip: tooltip,
        onPressed: onPressed,
        iconSize: large ? 28 : 22,
        icon: Icon(icon, color: active ? accent : Colors.white),
      ),
    );
  }
}

class _ViewfinderPainter extends CustomPainter {
  const _ViewfinderPainter({required this.window, required this.color});

  final Rect window;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = Radius.circular(window.shortestSide * 0.08);
    final mask =
        Path()
          ..addRect(Offset.zero & size)
          ..addRRect(RRect.fromRectAndRadius(window, radius))
          ..fillType = PathFillType.evenOdd;
    canvas.drawPath(mask, Paint()..color = const Color(0x99000000));

    final frame = RRect.fromRectAndRadius(window, radius);
    canvas.drawRRect(
      frame,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = Colors.white.withValues(alpha: 0.35),
    );

    final rect = window.deflate(2);
    final arm = rect.shortestSide * 0.18;
    final corners =
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5
          ..strokeCap = StrokeCap.round
          ..color = color;
    final path =
        Path()
          ..moveTo(rect.left, rect.top + arm)
          ..lineTo(rect.left, rect.top)
          ..lineTo(rect.left + arm, rect.top)
          ..moveTo(rect.right - arm, rect.top)
          ..lineTo(rect.right, rect.top)
          ..lineTo(rect.right, rect.top + arm)
          ..moveTo(rect.right, rect.bottom - arm)
          ..lineTo(rect.right, rect.bottom)
          ..lineTo(rect.right - arm, rect.bottom)
          ..moveTo(rect.left + arm, rect.bottom)
          ..lineTo(rect.left, rect.bottom)
          ..lineTo(rect.left, rect.bottom - arm);
    canvas.drawPath(path, corners);
  }

  @override
  bool shouldRepaint(_ViewfinderPainter oldDelegate) =>
      oldDelegate.window != window || oldDelegate.color != color;
}
