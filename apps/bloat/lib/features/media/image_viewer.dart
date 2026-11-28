import 'package:flutter/services.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';

/// A solid, zoomable image surface. Only its toolbar uses the app chrome.
class ImageViewer extends StatefulWidget {
  const ImageViewer({
    super.key,
    required this.bytes,
    required this.name,
    this.onSave,
  });
  final Uint8List bytes;
  final String name;

  /// Completes with whether the image was saved; false means the user
  /// cancelled. A failure throws: the viewer shows a [ChatFailure]'s message
  /// or the platform file service's reason, and a safe generic text otherwise.
  final Future<bool> Function()? onSave;

  @override
  State<ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<ImageViewer> {
  final _transform = TransformationController();
  late ImageProvider _image = _provider();
  ImageProvider _provider() => ResizeImage(
    MemoryImage(widget.bytes),
    width: 4096,
    height: 4096,
    policy: ResizeImagePolicy.fit,
  );
  Size _viewport = Size.zero;
  Offset? _doubleTapPosition;
  bool _saving = false;
  String? _saveError, _saved;
  int _generation = 0;

  @override
  void didUpdateWidget(ImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bytes, widget.bytes) ||
        oldWidget.name != widget.name) {
      _generation++;
      _saveError = _saved = null;
      _image.evict();
      _image = _provider();
      _reset();
    }
  }

  void _zoom(double factor, {Offset? at}) {
    final oldScale = _transform.value.getMaxScaleOnAxis();
    final scale = (oldScale * factor).clamp(1.0, 8.0);
    if (scale == 1) {
      _reset();
      return;
    }
    final center = at ?? _viewport.center(Offset.zero);
    final scene = _transform.toScene(center);
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        center.dx - scene.dx * scale,
        center.dy - scene.dy * scale,
        0,
        1,
      )
      ..scaleByDouble(scale, scale, 1, 1);
  }

  void _reset() => _transform.value = Matrix4.identity();

  Future<void> _save() async {
    if (_saving || widget.onSave == null) return;
    final generation = _generation;
    setState(() {
      _saving = true;
      _saveError = _saved = null;
    });
    try {
      final saved = await widget.onSave!();
      if (mounted && generation == _generation && saved) {
        setState(() => _saved = 'Image saved.');
      }
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(
          () => _saveError = error is ChatFailure
              ? error.message
              : fileFailureMessage(
                  error,
                  'Could not save this image. Try again.',
                ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _transform.dispose();
    _image.evict();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.equal): () => _zoom(1.5),
        const SingleActivator(LogicalKeyboardKey.equal, shift: true): () =>
            _zoom(1.5),
        const SingleActivator(LogicalKeyboardKey.minus): () => _zoom(1 / 1.5),
        const SingleActivator(LogicalKeyboardKey.digit0): _reset,
        const SingleActivator(LogicalKeyboardKey.digit0, meta: true): _reset,
        const SingleActivator(LogicalKeyboardKey.digit0, control: true): _reset,
      },
      child: Focus(
        autofocus: true,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: 1400,
                maxHeight: 1000,
              ),
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: theme.colors.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: theme.colors.border),
                ),
                child: ColoredBox(
                  color: theme.colors.surface,
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
                        child: Row(
                          children: [
                            Expanded(
                              child: GlassTooltip(
                                message: widget.name,
                                child: Text(
                                  widget.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.text.title,
                                ),
                              ),
                            ),
                            BloatIconButton(
                              tooltip: 'Close image',
                              onPressed: () => Navigator.of(context).pop(),
                              icon: const Icon(CupertinoIcons.xmark, size: 18),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                        child: ValueListenableBuilder(
                          valueListenable: _transform,
                          builder: (context, value, _) {
                            final scale = value.getMaxScaleOnAxis();
                            return Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    BloatIconButton(
                                      tooltip: 'Zoom out',
                                      onPressed: scale <= 1
                                          ? null
                                          : () => _zoom(1 / 1.5),
                                      icon: const Icon(
                                        CupertinoIcons.zoom_out,
                                        size: 19,
                                      ),
                                    ),
                                    GlassTooltip(
                                      message: 'Zoom relative to fit',
                                      child: SizedBox(
                                        width: 54,
                                        child: Text(
                                          '${scale.toStringAsFixed(1)}×',
                                          key: const ValueKey('image-zoom'),
                                          textAlign: TextAlign.center,
                                          style: theme.text.small,
                                        ),
                                      ),
                                    ),
                                    BloatIconButton(
                                      tooltip: 'Zoom in',
                                      onPressed: scale >= 8
                                          ? null
                                          : () => _zoom(1.5),
                                      icon: const Icon(
                                        CupertinoIcons.zoom_in,
                                        size: 19,
                                      ),
                                    ),
                                  ],
                                ),
                                GlassTooltip(
                                  message: 'Fit image (0)',
                                  child: BloatTextButton(
                                    onPressed: _reset,
                                    child: const Text('Fit'),
                                  ),
                                ),
                                if (widget.onSave != null)
                                  BloatTextButton.icon(
                                    onPressed: _saving ? null : _save,
                                    icon: _saving
                                        ? const SizedBox.square(
                                            dimension: 14,
                                            child: BloatActivityIndicator(),
                                          )
                                        : const Icon(
                                            CupertinoIcons.arrow_down_to_line,
                                            size: 15,
                                          ),
                                    label: Text(_saving ? 'Saving…' : 'Save…'),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                      Expanded(
                        child: ColoredBox(
                          color: theme.colors.mutedSurface,
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              _viewport = constraints.biggest;
                              return GestureDetector(
                                onDoubleTapDown: (details) =>
                                    _doubleTapPosition = details.localPosition,
                                onDoubleTap: () =>
                                    _transform.value.getMaxScaleOnAxis() > 1
                                    ? _reset()
                                    : _zoom(2, at: _doubleTapPosition),
                                child: InteractiveViewer(
                                  transformationController: _transform,
                                  minScale: 1,
                                  maxScale: 8,
                                  child: SizedBox.expand(
                                    child: Image(
                                      image: _image,
                                      fit: BoxFit.contain,
                                      semanticLabel: widget.name,
                                      errorBuilder: (_, _, _) => Center(
                                        child: Padding(
                                          padding: const EdgeInsets.all(20),
                                          child: Text(
                                            widget.onSave == null
                                                ? 'Image unavailable.'
                                                : 'Image could not be displayed. You can still save the file.',
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        child: Semantics(
                          liveRegion: _saveError != null || _saved != null,
                          child: Text(
                            _saveError ?? _saved ?? 'Pinch or use + / − to zoom. Double-click to zoom or fit.',
                            style: theme.text.small.copyWith(
                              color: _saveError == null
                                  ? theme.colors.secondaryText
                                  : theme.colors.error,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
