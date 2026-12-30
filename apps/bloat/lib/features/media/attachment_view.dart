import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart' show PlatformException;
import 'package:desktop_services/desktop_services.dart' show DesktopMediaPlayer;

import '../../app/native_widgets.dart';

import '../../core/media_backend.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';
import 'image_viewer.dart';

const _maxPreviewBytes = 16 * 1024 * 1024;

/// A preview that has not arrived by then shows an error and Load preview,
/// rather than loading forever.
const previewLoadTimeout = Duration(minutes: 2);

/// Identifies a timeline attachment's preview across rebuilds of its row.
class PreviewCacheKey {
  const PreviewCacheKey(
    this.owner,
    this.room,
    this.message,
    this.revision, {
    Object? account,
  }) : account = account ?? owner;

  /// Message handles belong to a timeline backend. Storage belongs to the
  /// account, which can have several independent timeline backends.
  final Object owner, account;
  final String room, message, revision;
}

void clearAttachmentPreviews(Object account) {
  _PreviewCache._accounts[account] = null;
}

/// Preview bytes already downloaded and checked, per backend, so returning to
/// a conversation shows its images without loading them again. Decoded images
/// are still released with their rows.
class _PreviewCache {
  static const maxBytes = 48 * 1024 * 1024;
  static final _accounts = Expando<Expando<_PreviewCache>>('preview accounts');
  static _PreviewCache of(PreviewCacheKey key) {
    final caches = _accounts[key.account] ??= Expando<_PreviewCache>(
      'previews',
    );
    return caches[key.owner] ??= _PreviewCache();
  }

  final _entries = <(String, String, String), (Uint8List, bool)>{};
  int _bytes = 0;

  (Uint8List, bool)? get(PreviewCacheKey key) {
    final id = (key.room, key.message, key.revision);
    final entry = _entries.remove(id);
    if (entry != null) _entries[id] = entry;
    return entry;
  }

  void put(PreviewCacheKey key, Uint8List bytes, bool original) {
    if (bytes.length > maxBytes ~/ 4) return;
    final id = (key.room, key.message, key.revision);
    final old = _entries.remove(id);
    if (old != null) _bytes -= old.$1.length;
    _entries[id] = (bytes, original);
    _bytes += bytes.length;
    while (_bytes > maxBytes && _entries.isNotEmpty) {
      final first = _entries.keys.first;
      _bytes -= _entries.remove(first)!.$1.length;
    }
  }
}

const _changedWhileSaving =
    'This attachment changed while it was being saved. Try again.';
const _noLongerShown =
    'This attachment is no longer shown. Save it from the conversation.';

/// Decoded previews belong to the visible row. The SDK owns the disk cache.
class AttachmentView extends StatefulWidget {
  const AttachmentView({
    super.key,
    required this.attachment,
    required this.status,
    required this.load,
    this.stream,
    this.desktop = const DesktopServices(),
    this.autoPreview = true,
    this.quoted = false,
    this.sticker = false,
    this.loadThumbnail,
    this.onForward,
    this.previewCacheKey,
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
    this.stream,
    required String this.attribution,
    this.timestampLabel,
    this.warning,
    this.onShowMessage,
    this.onShowSecurityDetails,
    this.desktop = const DesktopServices(),
    this.autoPreview = true,
  }) : quoted = false,
       sticker = false,
       onForward = null,
       loadThumbnail = null,
       previewCacheKey = null;
  final Attachment attachment;
  final SendStatus status;
  final Future<Uint8List> Function()? load;
  final Stream<Uint8List> Function()? stream;
  final DesktopServices desktop;

  /// [sticker] shows only the image, at sticker size, without file details.
  final bool autoPreview, quoted, sticker;
  final Future<Uint8List?> Function()? loadThumbnail;
  final String? attribution, timestampLabel, warning;
  final VoidCallback? onShowMessage;
  final VoidCallback? onShowSecurityDetails;
  final Future<void> Function()? onForward;

  /// Keeps this preview's bytes after the row goes, such as on a room switch.
  final PreviewCacheKey? previewCacheKey;
  @override
  State<AttachmentView> createState() => _AttachmentViewState();
}

class _AttachmentViewState extends State<AttachmentView> {
  Uint8List? _preview;
  Uint8List? _playback;
  bool _previewIsOriginal = false;
  bool _loadingPreview = false;
  bool _busy = false;
  bool _viewerOpen = false;
  bool _loadingOriginal = false;
  String? _error, _saved;
  ImageProvider? _image;
  int _previewGeneration = 0;
  int _contentGeneration = 0;
  bool _pendingPreview = false;
  StreamIterator<Uint8List>? _saveIterator;
  DesktopFileSave? _saveDestination;
  @override
  void initState() {
    super.initState();
    _pendingPreview = widget.autoPreview && widget.attachment.image;
    _startPendingPreview();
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
      _cancelSave();
      _previewGeneration++;
      _clearPreview();
      _playback = null;
      _error = _saved = null;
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
        widget.status == SendStatus.pending ||
        widget.load == null ||
        !widget.autoPreview ||
        !widget.attachment.image) {
      return;
    }
    _pendingPreview = false;
    final key = widget.previewCacheKey;
    final cached =
        key != null && key.revision == widget.attachment.contentRevision
        ? _PreviewCache.of(key).get(key)
        : null;
    if (cached case (final bytes, final original)) {
      // Already checked when it was first loaded. Show it in this frame so a
      // returning row neither flickers nor reserves a loading box.
      _showPreview(bytes, original);
      if (mounted) setState(() {});
      return;
    }
    if (widget.loadThumbnail != null ||
        widget.attachment.size <= _maxPreviewBytes) {
      _download(preview: true);
    }
  }

  void _showPreview(Uint8List bytes, bool original) {
    _preview = bytes;
    _previewIsOriginal = original;
    _image = ResizeImage(
      MemoryImage(bytes),
      width: widget.quoted ? 192 : 512,
      height: widget.quoted ? 144 : 384,
      policy: ResizeImagePolicy.fit,
    );
  }

  @override
  void dispose() {
    _previewGeneration++;
    _cancelSave();
    _image?.evict();
    super.dispose();
  }

  void _cancelSave() {
    final iterator = _saveIterator, destination = _saveDestination;
    _saveIterator = null;
    _saveDestination = null;
    if (iterator != null) {
      unawaited(iterator.cancel().catchError((Object _) {}));
    }
    if (destination != null) {
      unawaited(destination.cancel().catchError((Object _) {}));
    }
  }

  /// With [throwFailure], a failure also throws a [ChatFailure] carrying the
  /// row's message so a caller with its own surface, such as the image viewer,
  /// can show it there.
  Future<bool> _download({
    bool preview = false,
    bool playback = false,
    bool throwFailure = false,
  }) async {
    if (_busy ||
        widget.load == null ||
        !preview && !playback && !widget.desktop.filesAvailable) {
      // Only a cancelled save dialog returns false to such a caller.
      if (throwFailure) {
        throw ChatFailure(
          _busy
              ? 'This attachment is still loading. Try again in a moment.'
              : 'Could not save the attachment. Try again.',
        );
      }
      return false;
    }
    final generation = _previewGeneration,
        contentGeneration = _contentGeneration;
    final attachment = widget.attachment, load = widget.load!;
    final desktop = widget.desktop;
    final cacheKey =
        preview &&
            widget.previewCacheKey?.revision == attachment.contentRevision
        ? widget.previewCacheKey
        : null;
    // A download begun before Clear must never populate the new cache.
    final cache = cacheKey == null ? null : _PreviewCache.of(cacheKey);
    final viewId =
        !preview && !playback && defaultTargetPlatform == TargetPlatform.macOS
        ? View.of(context).viewId
        : null;
    var saving = false;
    setState(() {
      _busy = true;
      _loadingPreview = preview;
      _error = _saved = null;
    });
    try {
      if (!preview && !playback && widget.stream != null) {
        final stream = widget.stream!;
        saving = true;
        final destination = await desktop.beginFileSave(
          attachment.name,
          viewId: viewId,
        );
        if (destination == null) return false;
        var committed = false;
        StreamIterator<Uint8List>? iterator;
        bool changed() {
          if (throwFailure) {
            throw ChatFailure(mounted ? _changedWhileSaving : _noLongerShown);
          }
          return false;
        }

        try {
          if (!mounted || contentGeneration != _contentGeneration) {
            return changed();
          }
          _saveDestination = destination;
          saving = false;
          iterator = StreamIterator(stream());
          _saveIterator = iterator;
          while (await iterator.moveNext()) {
            if (!mounted || contentGeneration != _contentGeneration) {
              return changed();
            }
            saving = true;
            await destination.write(iterator.current);
            saving = false;
          }
          if (!mounted || contentGeneration != _contentGeneration) {
            return changed();
          }
          saving = true;
          await destination.commit();
          committed = true;
          if (mounted && contentGeneration == _contentGeneration) {
            setState(() => _saved = 'Attachment saved.');
          }
        } finally {
          if (identical(_saveIterator, iterator)) _saveIterator = null;
          if (identical(_saveDestination, destination)) _saveDestination = null;
          if (iterator != null) {
            unawaited(iterator.cancel().catchError((Object _) {}));
          }
          if (!committed) {
            // Preserve the download/write error if cleanup also fails.
            await destination.cancel().catchError((Object _) {});
          }
        }
        return committed;
      }
      Uint8List? thumbnail;
      final thumbnailLoader = widget.loadThumbnail;
      if (preview && thumbnailLoader != null) {
        try {
          thumbnail = await thumbnailLoader().timeout(previewLoadTimeout);
        } on ChatFailure {
          // Some homeservers cannot generate thumbnails. Use the same bounded
          // original-image path as an inline attachment when it fits.
        }
        if (!mounted ||
            contentGeneration != _contentGeneration ||
            generation != _previewGeneration) {
          return false;
        }
        if (thumbnail == null && attachment.size > _maxPreviewBytes) {
          return false;
        }
      }
      final bytes =
          thumbnail ??
          await (preview ? load().timeout(previewLoadTimeout) : load());
      if (!mounted ||
          contentGeneration != _contentGeneration ||
          preview && generation != _previewGeneration) {
        return false;
      }
      if (bytes.length > _maxPreviewBytes) throw const FormatException();
      if (preview) {
        await _validateImage(bytes);
        if (mounted &&
            contentGeneration == _contentGeneration &&
            generation == _previewGeneration) {
          setState(() => _showPreview(bytes, thumbnail == null));
          if (cacheKey != null) cache!.put(cacheKey, bytes, thumbnail == null);
          return true;
        }
      } else if (playback) {
        if (DesktopMediaPlayer.supports(attachment.mime)) {
          setState(() => _playback = bytes);
          return true;
        }
      } else if (mounted) {
        saving = true;
        final saved = await desktop.saveAttachment(
          attachment.name,
          bytes,
          viewId: viewId,
        );
        if (mounted && contentGeneration == _contentGeneration && saved) {
          setState(() => _saved = 'Attachment saved.');
        }
        return saved;
      }
    } catch (error) {
      final current =
          mounted &&
          contentGeneration == _contentGeneration &&
          (!preview || generation == _previewGeneration);
      final message = error is ChatFailure
          ? error.message
          : saving && error is PlatformException && error.code == 'unsupported'
          ? 'Saving attachments is unavailable on this platform.'
          : saving
          ? fileFailureMessage(
              error,
              'Could not save the attachment. Try again.',
            )
          : preview
          ? 'Could not load the attachment. It may be unavailable or exceed the preview limits.'
          : playback
          ? 'Could not load playback. Save this file to use another player.'
          : 'Could not load the attachment. Try again.';
      if (current) setState(() => _error = message);
      if (throwFailure) throw ChatFailure(message);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _loadingPreview = false;
        });
        _startPendingPreview();
      }
    }
    return false;
  }

  static Future<void> _validateImage(Uint8List bytes) async {
    if (bytes.length > _maxPreviewBytes) throw const FormatException();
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
  }

  Future<Uint8List> _originalImage() async {
    if (_previewIsOriginal && _preview != null) return _preview!;
    final bytes = await widget.load!();
    await _validateImage(bytes);
    return bytes;
  }

  bool get _largeStickerPreview =>
      widget.sticker &&
      _preview != null &&
      !_previewIsOriginal &&
      widget.attachment.size > _maxPreviewBytes;

  Future<void> _viewImage() async {
    if (widget.load == null || _viewerOpen) return;
    final generation = _contentGeneration;
    final name = widget.attachment.name, desktop = widget.desktop;
    final largeSticker = _largeStickerPreview;
    final viewId = defaultTargetPlatform == TargetPlatform.macOS
        ? View.of(context).viewId
        : null;
    setState(() {
      _viewerOpen = true;
      _loadingOriginal = true;
      _error = null;
    });
    try {
      final bytes = largeSticker ? _preview! : await _originalImage();
      if (!mounted || generation != _contentGeneration) return;
      setState(() => _loadingOriginal = false);
      Future<bool> Function()? save;
      if (desktop.filesAvailable) {
        if (!largeSticker) {
          save = () => desktop.saveImage(name, bytes, viewId: viewId);
        } else if (widget.stream != null) {
          // The row's download reports failures in the viewer as well, which
          // covers this row while the dialog is open. Only a cancelled save
          // dialog returns false, which the viewer treats as no outcome.
          save = () async {
            if (!mounted) throw const ChatFailure(_noLongerShown);
            if (generation != _contentGeneration) {
              throw const ChatFailure(_changedWhileSaving);
            }
            return _download(throwFailure: true);
          };
        }
      }
      await showBloatDialog<void>(
        context: context,
        builder: (_) => ImageViewer(bytes: bytes, name: name, onSave: save),
      );
    } catch (error) {
      if (mounted && generation == _contentGeneration) {
        setState(
          () => _error = error is ChatFailure ? error.message : 'Could not open the image. It may be unavailable or exceed the preview limits.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _viewerOpen = false;
          _loadingOriginal = false;
        });
      }
    }
  }

  Future<void> _imageMenu(Offset position) async {
    final preview = _preview;
    if (preview == null || _busy) return;
    final forward = widget.onForward;
    final choice = await showBloatMenu<String>(
      context: context,
      position: position,
      items: [
        BloatMenuItem(
          value: 'copy',
          child: Text(_largeStickerPreview ? 'Copy preview' : 'Copy image'),
        ),
        if (!_largeStickerPreview || widget.stream != null)
          const BloatMenuItem(value: 'save', child: Text('Save image…')),
        if (forward != null) ...[
          const BloatMenuDivider(),
          const BloatMenuItem(value: 'forward', child: Text('Forward…')),
        ],
      ],
    );
    if (!mounted || !identical(preview, _preview) || choice == null) return;
    if (choice == 'save' && _largeStickerPreview) {
      await _download();
      return;
    }
    if (choice == 'forward') {
      await forward!();
      return;
    }
    final generation = _contentGeneration;
    setState(() {
      _busy = true;
      _saved = _error = null;
    });
    try {
      final bytes = _largeStickerPreview ? preview : await _originalImage();
      if (!mounted || generation != _contentGeneration) return;
      String? notice;
      if (choice == 'copy') {
        await widget.desktop.copyImage(bytes);
        notice = 'Image copied.';
      } else {
        final saved = await widget.desktop.saveImage(
          widget.attachment.name,
          bytes,
          viewId: defaultTargetPlatform == TargetPlatform.macOS
              ? View.of(context).viewId
              : null,
        );
        if (saved) notice = 'Image saved.';
      }
      if (mounted && generation == _contentGeneration) {
        setState(() => _saved = notice);
      }
    } catch (error) {
      if (mounted && generation == _contentGeneration) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : fileFailureMessage(
                  error,
                  choice == 'copy'
                      ? 'Could not copy the image. Try again.'
                      : 'Could not save the image. Try again.',
                ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _startPendingPreview();
      }
    }
  }

  static const _stickerSize = 128.0;

  Widget _buildSticker(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final image = _image;
    final Widget child;
    if (image != null) {
      child = _previewButton(
        Image(
          image: image,
          width: _stickerSize,
          height: _stickerSize,
          fit: BoxFit.contain,
          alignment: Alignment.centerLeft,
          gaplessPlayback: true,
          semanticLabel: 'Sticker: ${widget.attachment.name}',
          errorBuilder: (_, _, _) => Icon(
            CupertinoIcons.photo,
            color: colors.secondaryText,
            semanticLabel: 'Sticker unavailable',
          ),
        ),
      );
    } else if (_error case final error?) {
      child = GlassTooltip(
        message: '$error Click to retry.',
        child: CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: _busy ? null : () => _download(preview: true),
          child: Icon(
            CupertinoIcons.exclamationmark_circle,
            color: colors.error,
            semanticLabel: 'Sticker failed to load. Retry',
          ),
        ),
      );
    } else {
      child = const Center(child: BloatActivityIndicator());
    }
    final sticker = SizedBox(
      width: _stickerSize,
      height: _stickerSize,
      child: Align(alignment: Alignment.centerLeft, child: child),
    );
    // A displayed sticker reports its menu's Save and Copy below it, as an
    // image row does. Without an image, the retry button carries the error.
    final feedback = image == null ? null : _feedback(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: feedback == null
          ? sticker
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [sticker, feedback],
            ),
    );
  }

  Widget _previewButton(Widget child) => BloatContextMenuRegion(
    onOpen: _imageMenu,
    child: GlassTooltip(
      message: 'View image',
      excludeFromSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.zoomIn,
        child: CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: _viewImage,
          child: child,
        ),
      ),
    ),
  );

  String get _mime => widget.attachment.mime.toLowerCase();
  bool get _isPlayableKind =>
      _mime.startsWith('audio/') || _mime.startsWith('video/');

  Widget? _feedback(BuildContext context) {
    final theme = BloatTheme.of(context);
    // A sticker is shown as an image and never offers a player.
    final unsupported =
        !widget.sticker &&
        _isPlayableKind &&
        !DesktopMediaPlayer.supports(widget.attachment.mime);
    final text =
        _error ??
        _saved ??
        (unsupported
            ? widget.desktop.filesAvailable
                  ? 'Playback unavailable. Save this file to use another player.'
                  : 'Playback is unavailable on this platform.'
            : null);
    if (text == null) return null;
    // A status notice, not message content: a copied selection leaves it out.
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Semantics(
          liveRegion: _error != null || _saved != null,
          child: Text(
            text,
            style: theme.text.small.copyWith(
              color: _error == null
                  ? theme.colors.secondaryText
                  : theme.colors.error,
            ),
          ),
        ),
      ),
    );
  }

  Widget _player() => SizedBox(
    height: _mime.startsWith('video/') ? 240 : 80,
    child: DesktopMediaPlayer(
      key: ObjectKey(_playback),
      bytes: _playback!,
      mime: widget.attachment.mime,
      onError: (error) {
        if (mounted) {
          setState(() {
            _playback = null;
            _error = error.message;
          });
        }
      },
    ),
  );

  Widget _playButton({bool compact = false}) {
    final supported = DesktopMediaPlayer.supports(widget.attachment.mime);
    final action = _playback != null
        ? () => setState(() => _playback = null)
        : _busy || widget.load == null || !supported
        ? null
        : () => _download(playback: true);
    final label = _playback != null ? 'Close player' : 'Open player';
    final tooltip = supported
        ? label
        : 'Playback for this format is unavailable on this platform.';
    return compact
        ? BloatIconButton(
            tooltip: tooltip,
            onPressed: action,
            icon: Icon(
              _playback == null
                  ? CupertinoIcons.play_circle
                  : CupertinoIcons.stop_circle,
              size: 18,
            ),
          )
        : GlassTooltip(
            message: tooltip,
            child: BloatTextButton(onPressed: action, child: Text(label)),
          );
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.attachment;
    final pending = widget.status == SendStatus.pending;
    if (widget.quoted) {
      final image = _image;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (image != null)
            _previewButton(
              Stack(
                alignment: Alignment.center,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: Image(
                      image: image,
                      width: 96,
                      height: 72,
                      fit: BoxFit.contain,
                      semanticLabel: 'View image: ${file.name}',
                      errorBuilder: (_, _, _) => const SizedBox(
                        width: 96,
                        height: 72,
                        child: Icon(
                          CupertinoIcons.photo,
                          semanticLabel: 'Thumbnail unavailable',
                        ),
                      ),
                    ),
                  ),
                  if (_loadingOriginal) const BloatActivityIndicator(),
                ],
              ),
            )
          else
            SizedBox(
              width: widget.autoPreview ? 96 : 36,
              height: widget.autoPreview ? 72 : 36,
              child: GlassTooltip(
                message: 'Open image: ${file.name}',
                child: CupertinoButton(
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  onPressed: widget.load == null ? null : _viewImage,
                  child: _busy || _loadingOriginal
                      ? const BloatActivityIndicator()
                      : const Icon(
                          CupertinoIcons.photo,
                          semanticLabel: 'Open quoted image',
                        ),
                ),
              ),
            ),
          if ((_error ?? _saved) case final notice?)
            GlassTooltip(
              message: notice,
              excludeFromSemantics: true,
              child: Semantics(
                liveRegion: true,
                label: notice,
                child: Icon(
                  _error == null
                      ? CupertinoIcons.checkmark_circle
                      : CupertinoIcons.exclamationmark_circle,
                  size: 14,
                  color: _error == null
                      ? BloatTheme.of(context).colors.secondaryText
                      : BloatTheme.of(context).colors.error,
                ),
              ),
            ),
        ],
      );
    }
    if (widget.attribution != null) return _buildSidebar(context);
    // Use the file controls when the sticker has no displayable preview.
    if (widget.sticker &&
        (_image != null ||
            widget.autoPreview &&
                (_loadingPreview ||
                    _error != null && file.size <= _maxPreviewBytes))) {
      return _buildSticker(context);
    }
    // Scrolling a row back into view can start another preview load. Reserve
    // its final height immediately so neighbouring messages stay in place.
    final inlineImage =
        _preview != null ||
        (file.image && widget.autoPreview && _loadingPreview);
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (inlineImage)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _image == null
                  ? SizedBox(
                      width: 256,
                      height: 192,
                      child: ColoredBox(
                        color: BloatTheme.of(context).colors.mutedSurface,
                        child: const Center(
                          child: Icon(
                            CupertinoIcons.photo,
                            semanticLabel: 'Loading image preview',
                          ),
                        ),
                      ),
                    )
                  : _previewButton(
                      Image(
                        image: _image!,
                        width: 256,
                        height: 192,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        semanticLabel: 'View image: ${file.name}',
                        errorBuilder: (_, _, _) =>
                            const Text('Image preview unavailable'),
                      ),
                    ),
            ),
          if (_playback != null) _player(),
          // The size and buttons are not message content; the file name is
          // the message body.
          SelectionContainer.disabled(
            child: Wrap(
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
                if (file.image &&
                    !inlineImage &&
                    (!widget.sticker ||
                        file.size <= _maxPreviewBytes ||
                        widget.loadThumbnail != null))
                  BloatTextButton(
                    onPressed: _busy || widget.load == null
                        ? null
                        : () => _download(preview: true),
                    child: const Text('Load preview'),
                  ),
                if (_isPlayableKind) _playButton(),
                if (!inlineImage)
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
                if (_busy && !(inlineImage && _loadingPreview))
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
          ),
          ?_feedback(context),
        ],
      ),
    );
  }

  Widget _buildSidebar(BuildContext context) {
    final theme = BloatTheme.of(context), file = widget.attachment;
    final type = file.mime.split('/').last.toUpperCase();
    final kind = file.image
        ? 'Image'
        : _mime == 'application/pdf'
        ? 'PDF'
        : _mime.startsWith('audio/')
        ? 'Audio'
        : _mime.startsWith('video/')
        ? 'Video'
        : _mime.startsWith('text/')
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
                    : _mime.startsWith('audio/')
                    ? CupertinoIcons.music_note_2
                    : _mime.startsWith('video/')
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
            child: _previewButton(
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: ColoredBox(
                  color: theme.colors.mutedSurface,
                  child: AspectRatio(
                    aspectRatio: 1.6,
                    child: Image(
                      image: _image!,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      semanticLabel: 'View image: ${file.name}',
                      errorBuilder: (_, _, _) => const Center(
                        child: Text('Image preview unavailable'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (_playback != null) _player(),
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
            if (_isPlayableKind) _playButton(compact: true),
            if (_preview == null)
              BloatIconButton(
                tooltip: widget.desktop.filesAvailable
                    ? 'Save attachment'
                    : 'Saving attachments is unavailable on this platform.',
                onPressed:
                    _busy ||
                        widget.load == null ||
                        !widget.desktop.filesAvailable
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
        ?_feedback(context),
      ],
    );
  }
}

Widget? attachmentViewFor(
  Object backend,
  String roomId,
  ChatMessage message, {
  required bool autoPreview,
  Object? account,
  Future<void> Function()? onForward,
}) {
  final attachment = message.attachment;
  if (attachment == null) return null;
  final largeSticker =
      message.kind == MessageKind.sticker && attachment.size > _maxPreviewBytes;
  return AttachmentView(
    attachment: attachment,
    status: message.status,
    autoPreview: autoPreview,
    sticker: message.kind == MessageKind.sticker,
    loadThumbnail: largeSticker && backend is ImageThumbnailBackend
        ? () => backend.replyImageThumbnail(
            roomId,
            message.id,
            attachment.contentRevision,
          )
        : null,
    onForward: onForward,
    previewCacheKey: PreviewCacheKey(
      backend,
      roomId,
      message.id,
      attachment.contentRevision,
      account: account,
    ),
    load: backend is MediaBackend
        ? () => downloadMessageAttachment(backend, roomId, message)
        : null,
    stream: backend is MediaTransferBackend
        ? () => backend.downloadAttachmentStream(
            roomId,
            message.id,
            attachment.contentRevision,
          )
        : null,
  );
}

Widget? quotedImageFor(
  Object? backend,
  String? room,
  String? event,
  Attachment? image, {
  required bool autoPreview,
}) {
  if (backend is! MediaBackend ||
      room == null ||
      event == null ||
      image == null ||
      !image.image) {
    return null;
  }
  final revision = image.contentRevision;
  return AttachmentView(
    key: ValueKey((backend, room, event, revision)),
    attachment: image,
    status: SendStatus.sent,
    autoPreview: autoPreview,
    quoted: true,
    load: backend is RevisionedMediaBackend
        ? () => (backend as RevisionedMediaBackend).downloadAttachmentRevision(
            room,
            event,
            revision,
          )
        : () => backend.downloadAttachment(room, event),
    loadThumbnail: backend is ImageThumbnailBackend
        ? () => (backend as ImageThumbnailBackend).replyImageThumbnail(
            room,
            event,
            revision,
          )
        : null,
  );
}
