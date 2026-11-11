import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart' show PlatformException;

import '../../app/native_widgets.dart';

import '../../core/media_backend.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';

/// Preview bytes belong only to a mounted, visible row. The SDK owns disk cache.
class AttachmentView extends StatefulWidget {
  const AttachmentView({
    super.key,
    required this.attachment,
    required this.status,
    required this.load,
    this.desktop = const DesktopServices(),
    this.autoPreview = false,
  }) : attribution = null,
       timestampLabel = null,
       warning = null,
       onShowSecurityDetails = null,
       onShowMessage = null;

  /// Compact file presentation for the room inspector, sharing the same bounded
  /// download and preview lifetime as attachments in the conversation.
  const AttachmentView.sidebar({
    super.key,
    required this.attachment,
    required this.status,
    required this.load,
    required String this.attribution,
    this.timestampLabel,
    this.warning,
    this.onShowMessage,
    this.onShowSecurityDetails,
    this.desktop = const DesktopServices(),
    this.autoPreview = false,
  });
  final Attachment attachment;
  final SendStatus status;
  final Future<Uint8List> Function()? load;
  final DesktopServices desktop;
  final bool autoPreview;
  final String? attribution, timestampLabel, warning;
  final VoidCallback? onShowMessage;
  final VoidCallback? onShowSecurityDetails;
  @override
  State<AttachmentView> createState() => _AttachmentViewState();
}

class _AttachmentViewState extends State<AttachmentView> {
  Uint8List? _preview;
  bool _busy = false;
  String? _error;
  ImageProvider? _image;
  int _previewGeneration = 0;
  int _contentGeneration = 0;
  bool _pendingPreview = false;
  @override
  void initState() {
    super.initState();
    if (widget.autoPreview && widget.attachment.image) _download(preview: true);
  }

  @override
  void didUpdateWidget(AttachmentView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.attachment, current = widget.attachment;
    final contentChanged =
        old.contentRevision != current.contentRevision ||
        old.name != current.name ||
        old.mime != current.mime ||
        old.size != current.size ||
        old.image != current.image ||
        old.encrypted != current.encrypted;
    if (contentChanged) {
      _contentGeneration++;
      _previewGeneration++;
      _clearPreview();
      _error = null;
      _pendingPreview = widget.autoPreview && current.image;
    } else if (!widget.autoPreview && oldWidget.autoPreview) {
      _previewGeneration++;
      _clearPreview();
      _pendingPreview = false;
    } else if (widget.autoPreview &&
        !oldWidget.autoPreview &&
        current.image &&
        _preview == null) {
      _pendingPreview = true;
    }
    _startPendingPreview();
  }

  void _clearPreview() {
    _image?.evict();
    _image = null;
    _preview = null;
  }

  void _startPendingPreview() {
    if (!_pendingPreview ||
        _busy ||
        !widget.autoPreview ||
        !widget.attachment.image) {
      return;
    }
    _pendingPreview = false;
    _download(preview: true);
  }

  @override
  void dispose() {
    _previewGeneration++;
    _image?.evict();
    super.dispose();
  }

  Future<void> _download({bool preview = false}) async {
    if (_busy ||
        widget.load == null ||
        !preview && !widget.desktop.filesAvailable) {
      return;
    }
    final generation = _previewGeneration,
        contentGeneration = _contentGeneration;
    final attachment = widget.attachment, load = widget.load!;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await load();
      if (!mounted ||
          contentGeneration != _contentGeneration ||
          preview && generation != _previewGeneration) {
        return;
      }
      if (bytes.length > 16 * 1024 * 1024) throw const FormatException();
      if (preview) {
        // Inspect encoded dimensions before scheduling a full image decode.
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        ui.ImageDescriptor? descriptor;
        try {
          descriptor = await ui.ImageDescriptor.encoded(buffer);
          if (descriptor.width <= 0 ||
              descriptor.height <= 0 ||
              descriptor.width > 8192 ||
              descriptor.height > 8192 ||
              descriptor.width * descriptor.height > 16777216) {
            throw const FormatException();
          }
        } finally {
          descriptor?.dispose();
          buffer.dispose();
        }
        if (mounted &&
            contentGeneration == _contentGeneration &&
            generation == _previewGeneration) {
          setState(() {
            _preview = bytes;
            _image = ResizeImage(
              MemoryImage(bytes),
              width: 512,
              height: 384,
              policy: ResizeImagePolicy.fit,
            );
          });
        }
      } else if (mounted) {
        await widget.desktop.saveAttachment(attachment.name, bytes);
      }
    } catch (error) {
      if (mounted &&
          contentGeneration == _contentGeneration &&
          (!preview || generation == _previewGeneration)) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : error is PlatformException && error.code == 'unsupported'
              ? 'Saving attachments is unavailable on this platform.'
              : 'Could not load the attachment. It may be unavailable or exceed the preview limits.',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _startPendingPreview();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.attachment;
    final pending = widget.status == SendStatus.pending;
    if (widget.attribution != null) return _buildSidebar(context);
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_preview != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Image(
                image: _image!,
                width: 256,
                height: 192,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) =>
                    const Text('Image preview unavailable'),
              ),
            ),
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Icon(
                file.image ? CupertinoIcons.photo : CupertinoIcons.doc,
                size: 18,
              ),
              Text(
                file.size == 0
                    ? 'Attachment'
                    : '${(file.size / 1024).toStringAsFixed(1)} KiB',
                style: BloatTheme.of(context).text.small,
              ),
              if (file.image && _preview == null)
                BloatTextButton(
                  onPressed: _busy || widget.load == null
                      ? null
                      : () => _download(preview: true),
                  child: const Text('Load preview'),
                ),
              GlassTooltip(
                message: widget.desktop.filesAvailable
                    ? 'Save attachment'
                    : 'Saving attachments is unavailable on this platform.',
                child: BloatTextButton(
                  onPressed:
                      _busy ||
                          widget.load == null ||
                          !widget.desktop.filesAvailable
                      ? null
                      : _download,
                  child: const Text('Save…'),
                ),
              ),
              if (_busy)
                const SizedBox.square(
                  dimension: 14,
                  child: BloatActivityIndicator(),
                ),
              if (pending)
                SizedBox(
                  width: 100,
                  child: BloatProgress(
                    value: file.total > 0
                        ? (file.transferred / file.total).clamp(0, 1)
                        : null,
                    semanticsLabel: 'Uploading attachment',
                  ),
                ),
            ],
          ),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(
                color: BloatTheme.of(context).colors.error,
                fontSize: 12,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSidebar(BuildContext context) {
    final theme = BloatTheme.of(context), file = widget.attachment;
    final type = file.mime.split('/').last.toUpperCase();
    final kind = file.image
        ? 'Image'
        : file.mime == 'application/pdf'
        ? 'PDF'
        : file.mime.startsWith('audio/')
        ? 'Audio'
        : file.mime.startsWith('video/')
        ? 'Video'
        : file.mime.startsWith('text/')
        ? 'Text'
        : 'File';
    final size = file.size <= 0
        ? null
        : file.size < 1024
        ? '${file.size} B'
        : file.size < 1024 * 1024
        ? '${(file.size / 1024).toStringAsFixed(1)} KiB'
        : '${(file.size / (1024 * 1024)).toStringAsFixed(1)} MiB';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 36,
              height: 40,
              decoration: BoxDecoration(
                color: theme.colors.mutedSurface,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Icon(
                file.image
                    ? CupertinoIcons.photo
                    : file.mime.startsWith('audio/')
                    ? CupertinoIcons.music_note_2
                    : file.mime.startsWith('video/')
                    ? CupertinoIcons.film
                    : CupertinoIcons.doc_text,
                color: theme.colors.secondaryText,
                size: 21,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  GlassTooltip(
                    message: file.name,
                    child: Text(
                      file.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.text.title,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      file.image && type.length <= 5 ? type : kind,
                      ?size,
                    ].join(' · '),
                    style: theme.text.small.copyWith(fontSize: 11),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (_preview != null)
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 4),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: ColoredBox(
                color: theme.colors.mutedSurface,
                child: AspectRatio(
                  aspectRatio: 1.6,
                  child: Image(
                    image: _image!,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    semanticLabel: file.name,
                    errorBuilder: (_, _, _) =>
                        const Center(child: Text('Image preview unavailable')),
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: 5),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Flexible(
                        child: Text(
                          widget.attribution!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.text.small.copyWith(fontSize: 11),
                        ),
                      ),
                      if (widget.warning case final warning?) ...[
                        const SizedBox(width: 4),
                        MessageWarningIcon(
                          message: warning,
                          onPressed: widget.onShowSecurityDetails,
                        ),
                      ],
                    ],
                  ),
                  if (widget.timestampLabel case final timestamp?) ...[
                    const SizedBox(height: 2),
                    Text(
                      timestamp,
                      style: theme.text.small.copyWith(fontSize: 11),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (file.image && _preview == null)
              BloatIconButton(
                tooltip: 'Load preview',
                onPressed: _busy || widget.load == null
                    ? null
                    : () => _download(preview: true),
                icon: const Icon(CupertinoIcons.eye, size: 15),
              ),
            BloatIconButton(
              tooltip: widget.desktop.filesAvailable
                  ? 'Save attachment'
                  : 'Saving attachments is unavailable on this platform.',
              onPressed:
                  _busy || widget.load == null || !widget.desktop.filesAvailable
                  ? null
                  : _download,
              icon: _busy
                  ? const SizedBox.square(
                      dimension: 15,
                      child: BloatActivityIndicator(),
                    )
                  : const Icon(CupertinoIcons.arrow_down_to_line, size: 15),
            ),
            if (widget.onShowMessage != null)
              BloatIconButton(
                tooltip: 'Show message',
                onPressed: widget.onShowMessage,
                icon: const Icon(CupertinoIcons.arrow_turn_up_right, size: 15),
              ),
          ],
        ),
        if (widget.status == SendStatus.pending)
          BloatProgress(
            value: file.total > 0
                ? (file.transferred / file.total).clamp(0, 1)
                : null,
            semanticsLabel: 'Uploading attachment',
          ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Semantics(
              liveRegion: true,
              child: Text(
                error,
                style: theme.text.small.copyWith(color: theme.colors.error),
              ),
            ),
          ),
      ],
    );
  }
}

Widget? attachmentViewFor(Object backend, String roomId, ChatMessage message) {
  final attachment = message.attachment;
  if (attachment == null) return null;
  return AttachmentView(
    attachment: attachment,
    status: message.status,
    load: backend is MediaBackend
        ? () => downloadMessageAttachment(backend, roomId, message)
        : null,
  );
}
