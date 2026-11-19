import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'models.dart';

/// Plays already downloaded bytes using the operating system's media controls.
///
/// The caller owns fetching/decryption. Playback never receives a remote URL or
/// writes an unencrypted temporary file. The native view releases its player
/// when removed. Unsupported platforms must retain their Save/open workflow.
class DesktopMediaPlayer extends StatefulWidget {
  const DesktopMediaPlayer({
    super.key,
    required this.bytes,
    required this.mime,
    this.onError,
  });

  static const viewType = 'dev.slopbot.desktop_services/media';
  static const maxBytes = 16 * 1024 * 1024;
  static const supportedMimeTypes = {
    'audio/mpeg',
    'audio/mp4',
    'audio/x-m4a',
    'audio/aac',
    'audio/wav',
    'audio/x-wav',
    'audio/flac',
    'audio/x-flac',
    'video/mp4',
    'video/quicktime',
  };

  static bool supports(String mime) =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.macOS &&
      supportedMimeTypes.contains(mime.toLowerCase().split(';').first.trim());

  final Uint8List bytes;
  final String mime;
  final ValueChanged<DesktopException>? onError;

  @override
  State<DesktopMediaPlayer> createState() => _DesktopMediaPlayerState();
}

class _DesktopMediaPlayerState extends State<DesktopMediaPlayer> {
  MethodChannel? _channel;
  int _generation = 0;
  bool _visible = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible && !visible) _releaseCurrent();
    _visible = visible;
  }

  void _failed(String code, String? message) {
    if (!mounted) return;
    widget.onError?.call(
      DesktopException(
        DesktopErrorCode.values
                .where((value) => value.name == code)
                .firstOrNull ??
            DesktopErrorCode.failed,
        message ?? 'This media could not be played.',
      ),
    );
  }

  Future<void> _created(int id, int generation) async {
    final channel = MethodChannel('${DesktopMediaPlayer.viewType}/$id');
    if (!mounted || !_visible || generation != _generation) {
      await _release(channel);
      return;
    }
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted || generation != _generation) return;
      if (call.method == 'error') {
        _failed('failed', 'This media could not be played by macOS.');
      }
    });
    try {
      await channel.invokeMethod<void>('load', {
        'bytes': widget.bytes,
        'mime': widget.mime,
      });
    } on PlatformException catch (error) {
      if (generation == _generation) _failed(error.code, error.message);
    } on MissingPluginException {
      if (generation == _generation) {
        _failed('unsupported', 'Media playback is unavailable in this build.');
      }
    }
  }

  @override
  void didUpdateWidget(DesktopMediaPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.bytes, widget.bytes) &&
        oldWidget.mime == widget.mime) {
      return;
    }
    _releaseCurrent();
  }

  void _releaseCurrent() {
    _generation++;
    final channel = _channel;
    _channel = null;
    channel?.setMethodCallHandler(null);
    if (channel != null) unawaited(_release(channel));
  }

  Future<void> _release(MethodChannel channel) async {
    try {
      await channel.invokeMethod<void>('dispose');
    } on PlatformException {
      // Native view/engine teardown also releases the player.
    } on MissingPluginException {
      // The native view may already have detached.
    }
  }

  @override
  void dispose() {
    _releaseCurrent();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Conversation panes stay mounted while hidden. Native playback does not
    // obey Flutter's ticker policy by itself, so release its source and player
    // until the pane is visible again. The replacement never auto-plays.
    if (!_visible) return const SizedBox.shrink();
    if (!DesktopMediaPlayer.supports(widget.mime) ||
        widget.bytes.isEmpty ||
        widget.bytes.length > DesktopMediaPlayer.maxBytes) {
      return const Center(
        child: Text('Playback is unavailable for this attachment.'),
      );
    }
    final generation = _generation;
    return AppKitView(
      key: ValueKey((widget.bytes, widget.mime)),
      viewType: DesktopMediaPlayer.viewType,
      onPlatformViewCreated: (id) => _created(id, generation),
      layoutDirection: Directionality.of(context),
    );
  }
}
