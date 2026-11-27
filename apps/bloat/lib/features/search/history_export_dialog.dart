import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/history_backend.dart';
import '../../core/history_export.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';

class HistoryExportDialog extends StatefulWidget {
  const HistoryExportDialog({
    super.key,
    required this.backend,
    required this.room,
    this.desktop = const DesktopServices(),
  });
  final HistoryBackend backend;
  final ChatRoom room;
  final DesktopServices desktop;

  @override
  State<HistoryExportDialog> createState() => _HistoryExportDialogState();
}

class _HistoryExportDialogState extends State<HistoryExportDialog> {
  var _format = HistoryExportFormat.text;
  StreamIterator<HistoryExportBatch>? _iterator;
  DesktopFileSave? _destination;
  bool _saving = false, _committing = false;
  int _scanned = 0, _messages = 0, _generation = 0;
  String? _error, _saved;

  String get _filename {
    final safeName = widget.room.name
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f-\x9f]'), '-')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final shortName = String.fromCharCodes(safeName.runes.take(40))
        .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
    final name = shortName.isEmpty ? 'conversation' : shortName;
    return 'Bloat-$name.${_format == HistoryExportFormat.text ? 'txt' : 'json'}';
  }

  bool _current(int generation) => mounted && generation == _generation;

  // Native stream cancellation may need acknowledgement. Detach immediately so
  // closing the dialog or quitting never waits for that acknowledgement.
  void _cancel() {
    _generation++;
    final iterator = _iterator, destination = _destination;
    _iterator = null;
    _destination = null;
    unawaited(_ignoreFailure(() async => iterator?.cancel()));
    unawaited(_ignoreFailure(() async => destination?.cancel()));
  }

  Future<void> _save() async {
    if (_saving) return;
    final generation = ++_generation;
    final format = _format;
    final viewId = defaultTargetPlatform == TargetPlatform.macOS
        ? View.of(context).viewId
        : null;
    setState(() {
      _saving = true;
      _committing = false;
      _error = null;
      _saved = null;
      _scanned = 0;
      _messages = 0;
    });
    DesktopFileSave? destination;
    StreamIterator<HistoryExportBatch>? iterator;
    var committed = false;
    try {
      destination = await widget.desktop.beginFileSave(
        _filename,
        viewId: viewId,
      );
      if (!_current(generation) || destination == null) return;
      _destination = destination;
      final target = destination;
      final writer = HistoryExportWriter(
        roomId: widget.room.id,
        format: format,
        write: (bytes) async {
          if (!_current(generation)) throw const _ExportCancelled();
          await target.write(bytes);
          if (!_current(generation)) throw const _ExportCancelled();
        },
      );
      await writer.start();
      iterator = StreamIterator(
        widget.backend.exportCachedHistory(widget.room.id),
      );
      _iterator = iterator;
      var complete = false;
      while (await iterator.moveNext()) {
        if (!_current(generation)) return;
        final batch = iterator.current;
        if (complete || batch.limited) {
          throw const ChatFailure(
            'The export was incomplete. Your destination file has not been replaced. Try again.',
          );
        }
        for (final message in batch.messages) {
          await writer.add(message);
        }
        if (!_current(generation)) return;
        complete = batch.finished;
        setState(() {
          _scanned = batch.scannedEvents;
          _messages = writer.messages;
        });
      }
      if (!_current(generation)) return;
      if (!complete) {
        throw const ChatFailure(
          'The export ended before it was complete. Try again.',
        );
      }
      await writer.finish();
      if (!_current(generation)) return;
      // Publication is atomic, but cannot be withdrawn once submitted. Keep
      // closing the dialog available without promising to cancel this step.
      setState(() => _committing = true);
      await destination.commit();
      committed = true;
      if (_current(generation)) {
        setState(
          () => _saved = 'Conversation export saved. $_messages text messages.',
        );
      }
    } on _ExportCancelled {
      // Cancellation belongs to the closed or superseded dialog operation.
    } catch (error) {
      if (_current(generation)) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : fileFailureMessage(
                  error,
                  'Could not save the export. Your destination file has not been replaced. Try again.',
                ),
        );
      }
    } finally {
      if (identical(_iterator, iterator)) _iterator = null;
      if (identical(_destination, destination)) _destination = null;
      unawaited(_ignoreFailure(() async => iterator?.cancel()));
      if (!committed) {
        unawaited(_ignoreFailure(() async => destination?.cancel()));
      }
      if (_current(generation)) {
        setState(() {
          _saving = false;
          _committing = false;
        });
      }
    }
  }

  void _stop() {
    if (_committing) return;
    _cancel();
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: Text(
      'Export ${widget.room.name}',
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ),
    scrollable: true,
    content: SizedBox(
      width: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Save all locally stored, decrypted text messages, including threads. Messages without keys, history that has not been loaded, and attachment contents are excluded. Load older history in Search first if needed.',
          ),
          const SizedBox(height: 12),
          const Text(
            'The saved file is not encrypted. Anyone with access to it can read these messages.',
          ),
          const SizedBox(height: 16),
          GlassSegmentedControl<HistoryExportFormat>(
            selected: _format,
            segments: const {
              HistoryExportFormat.text: Text('Plain text'),
              HistoryExportFormat.json: Text('JSON'),
            },
            onChanged: (value) {
              if (!_saving) {
                setState(() {
                  _format = value;
                  _saved = null;
                });
              }
            },
          ),
          const SizedBox(height: 8),
          Text(
            _format == HistoryExportFormat.text
                ? 'Plain text is easy to read and share.'
                : 'JSON includes message IDs and timestamps for use with other tools.',
            style: BloatTheme.of(context).text.small,
          ),
          const SizedBox(height: 16),
          if (!widget.desktop.filesAvailable)
            const Text('Saving files is unavailable on this platform.'),
          if (_saving) ...[
            const BloatProgress(),
            Text(
              _committing
                  ? 'Finishing export…'
                  : 'Exporting $_messages text messages… $_scanned cached events checked',
            ),
            BloatTextButton(
              onPressed: _committing ? null : _stop,
              child: const Text('Cancel export'),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                _error!,
                style: TextStyle(color: BloatTheme.of(context).colors.error),
              ),
            ),
          if (_saved != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Semantics(liveRegion: true, child: Text(_saved!)),
            ),
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
      BloatButton(
        onPressed: !_saving && widget.desktop.filesAvailable ? _save : null,
        child: Text(_saving ? 'Saving…' : 'Save export…'),
      ),
    ],
  );

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }
}

class _ExportCancelled implements Exception {
  const _ExportCancelled();
}

Future<void> _ignoreFailure(Future<void> Function() action) async {
  try {
    await action();
  } catch (_) {
    /* Owner teardown is terminal. */
  }
}
