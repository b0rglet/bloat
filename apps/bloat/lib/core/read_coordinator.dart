import 'dart:async';
import 'dart:math' as math;

import '../platform/desktop_services.dart';
import 'chat_controller.dart';
import 'read_state.dart';
import 'models.dart';
import 'thread_backend.dart';

class _Exposure {
  _Exposure(this.slice);
  MessageVisibility slice;
  Timer? timer;
}

/// Visibility and focus drive local progress. Network retries do not gate it.
class ReadCoordinator {
  ReadCoordinator(
    this.controller, {
    this.desktop = const DesktopServices(),
    this.sendUpdates = true,
  });
  final bool sendUpdates;
  ReadCoordinator? _paneReads;
  void _paneChanged() {
    final previous = _paneReads;
    _paneReads = null;
    if (previous != null) unawaited(previous.dispose());
    final pane = controller.threadPanel.value;
    if (!_disposed && pane != null) {
      final reads = ReadCoordinator(pane, desktop: desktop, sendUpdates: false);
      _paneReads = reads;
      if (_paused) reads.pause();
      unawaited(reads.start());
    }
  }

  final ChatController controller;
  final DesktopServices desktop;
  final _exposures = <String, _Exposure>{};
  final _matured = <String, MessageVisibility>{};
  // One declined, completed local observation for the current pane. This is
  // not another durable queue: accepted work remains in account.threadReads.
  ({ThreadReadPosition position, int generation, int content})?
  _declinedThreadRead;
  String? _room;
  int _generation = -1;
  StreamSubscription<DesktopEvent>? _events;
  Timer? _sendTimer;
  bool _focused = false, _disposed = false, _sending = false;
  int _focusRevision = 0;
  bool _paused = false;
  bool get _inactive => _disposed || _paused;

  void pause() {
    if (_disposed) return;
    _paused = true;
    _sendTimer?.cancel();
    _sendTimer = null;
    _paneReads?.pause();
    _viewChanged();
  }

  void resume() {
    if (_disposed) return;
    _paused = false;
    _paneReads?.resume();
    _viewChanged();
    _queueSend();
  }

  bool _storageLimited = false;
  int _retrySeconds = 1;
  ReadStateBackend? get source => controller.backend is ReadStateBackend
      ? controller.backend as ReadStateBackend
      : null;

  Future<void> start() async {
    if (source == null) return;
    if (sendUpdates) {
      controller.threadPanel.addListener(_paneChanged);
      _paneChanged();
    }
    controller.visibility.addListener(_viewChanged);
    controller.supplementalVisibility.addListener(_viewChanged);
    controller.conversationObscured.addListener(_viewChanged);
    controller.selection.addListener(_viewChanged);
    _storageLimited = controller.reads.capacityWarning != null;
    controller.reads.addListener(_progressChanged);
    controller.threadReads.addListener(_threadProgressChanged);
    controller.connection.addListener(_connectionChanged);
    _events = desktop.events.listen(
      (event) {
        if (event is DesktopFocusChanged) {
          _focusRevision++;
          _focused = event.focused;
          _viewChanged();
        }
      },
      onError: (Object _) {
        _focusRevision++;
        _focused = false;
        _viewChanged();
      },
    );
    final focusRevision = _focusRevision;
    try {
      final focused = await desktop.windowFocused();
      if (focusRevision == _focusRevision) _focused = focused;
    } catch (_) {
      if (focusRevision == _focusRevision) _focused = false;
    }
    if (_disposed) return;
    _viewChanged();
    _queueSend();
  }

  bool get _canView =>
      !_inactive &&
      _focused &&
      !controller.conversationObscured.value &&
      controller.visibility.value.roomId == controller.selection.value?.id &&
      controller.visibility.value.generation == controller.timelineGeneration;

  void _viewChanged() {
    final report = controller.visibility.value;
    if (_room != report.roomId || _generation != report.generation) {
      _matured.clear();
      _room = report.roomId;
      _generation = report.generation;
    }
    _retryDeclinedThreadRead();
    final extra = controller.supplementalVisibility.value;
    final current = _canView
        ? {
            for (final slice in report.messages) slice.eventId: slice,
            if (extra.roomId == report.roomId &&
                extra.generation == report.generation)
              for (final slice in extra.messages) slice.eventId: slice,
          }
        : <String, MessageVisibility>{};
    for (final id in _exposures.keys.toList()) {
      final exposure = _exposures[id]!;
      final next = current[id];
      if (next == null || next.layout != exposure.slice.layout) {
        exposure.timer?.cancel();
        _exposures.remove(id);
      } else {
        // Count only the portion continuously visible for the whole dwell,
        // allowing readable slow scrolling without treating a fling as a read.
        final from = math.max(next.from, exposure.slice.from);
        final to = math.min(next.to, exposure.slice.to);
        if (to <= from) {
          exposure.timer?.cancel();
          _exposures.remove(id);
        } else {
          exposure.slice = MessageVisibility(
            id,
            from,
            to,
            next.layout,
            content: next.content,
          );
        }
      }
    }
    if (!_canView || report.roomId == null) return;
    final bodies = {
      for (final message in controller.timeline.value.messages)
        message.eventId: message,
    };
    for (final slice in current.values) {
      final message = bodies[slice.eventId];
      if (message?.kind == MessageKind.missingKeys ||
          slice.content != null &&
              Object.hash(message?.body, message?.kind) != slice.content) {
        continue;
      }
      if (_exposures.containsKey(slice.eventId)) continue;
      final progress = controller.reads.forRoom(report.roomId!);
      final reminder =
          progress?.reminder == true ||
          controller.selection.value?.markedUnread == true;
      if (controller.reads.locallyViewed(report.roomId!, slice.eventId) &&
          !controller.reads.needsSeenUpdate(report.roomId!, slice.eventId) &&
          !reminder) {
        continue;
      }
      if (_matured[slice.eventId] == slice && !reminder) continue;
      final exposure = _Exposure(slice);
      _exposures[slice.eventId] = exposure;
      exposure.timer = Timer(const Duration(milliseconds: 250), () {
        _exposures.remove(slice.eventId);
        if (!_canView ||
            controller.visibility.value.roomId != report.roomId ||
            controller.visibility.value.generation != report.generation) {
          return;
        }
        _matured[slice.eventId] = exposure.slice;
        controller.reads.clearReminderWhenViewed(report.roomId!);
        final read = controller.reads.recordVisible(
          report.roomId!,
          exposure.slice,
        );
        final root = controller.timeline.value.threadRootId;
        if (read && root != null) {
          final admitted = controller.recordThreadRead(
            report.roomId!,
            root,
            exposure.slice.eventId,
          );
          if (!admitted && controller.threadReadCapacityWarning != null) {
            final state = controller.timeline.value;
            final next = state.messages.indexWhere(
              (message) => message.eventId == exposure.slice.eventId,
            );
            final previous = _declinedThreadRead == null
                ? -1
                : state.messages.indexWhere(
                    (message) =>
                        message.eventId ==
                        _declinedThreadRead!.position.eventId,
                  );
            if (next >= 0 && next >= previous) {
              final message = state.messages[next];
              _declinedThreadRead = (
                position: ThreadReadPosition(
                  report.roomId!,
                  root,
                  exposure.slice.eventId,
                ),
                generation: controller.timelineGeneration,
                content: Object.hash(message.body, message.kind),
              );
            }
          }
        }
        _viewChanged();
      });
    }
  }

  void _retryDeclinedThreadRead() {
    final declined = _declinedThreadRead;
    if (declined == null) return;
    final state = controller.timeline.value;
    final position = declined.position;
    final message = state.messages
        .where((message) => message.eventId == position.eventId)
        .firstOrNull;
    if (declined.generation != controller.timelineGeneration ||
        state.room?.id != position.roomId ||
        state.threadRootId != position.rootEventId ||
        message == null ||
        Object.hash(message.body, message.kind) != declined.content) {
      _declinedThreadRead = null;
      return;
    }
    if (!_canView) return;
    final extra = controller.supplementalVisibility.value;
    final visible = [
      ...controller.visibility.value.messages,
      if (extra.roomId == position.roomId &&
          extra.generation == declined.generation)
        ...extra.messages,
    ].any((slice) => slice.eventId == position.eventId);
    if (!visible) return;
    // Admission publishes synchronously. A nested listener must not retry the
    // same candidate or overwrite a newer admitted frontier.
    _declinedThreadRead = null;
    if (!controller.recordThreadRead(
          position.roomId,
          position.rootEventId,
          position.eventId,
        ) &&
        controller.threadReadCapacityWarning != null) {
      _declinedThreadRead = declined;
    }
  }

  void _threadProgressChanged() {
    if (_declinedThreadRead != null) _viewChanged();
    _queueSend();
  }

  void _connectionChanged() {
    _sendTimer?.cancel();
    _sendTimer = null;
    _retrySeconds = 1;
    _queueSend();
  }

  void _queueSend() {
    if (!sendUpdates || _inactive || _sending || _sendTimer != null) return;
    if (controller.threadReads.value.isEmpty &&
        !controller.reads.progress.values.any(
          (p) => p.pending && p.reminder != true || p.reminderPending,
        )) {
      return;
    }
    // Throttle, rather than debounce: continuous arrivals cannot postpone a
    // read update forever. New progress remains queued while a request runs.
    _sendTimer = Timer(const Duration(milliseconds: 200), () {
      _sendTimer = null;
      unawaited(_send());
    });
  }

  void _progressChanged() {
    final limited = controller.reads.capacityWarning != null;
    if (_storageLimited && !limited) {
      _matured.clear();
      _viewChanged();
    }
    _storageLimited = limited;
    _queueSend();
  }

  Future<void> _send() async {
    if (_inactive || _sending || source == null) return;
    _sending = true;
    var failed = false;
    try {
      if (controller.backend is ThreadBackend) {
        for (final entry in controller.threadReads.value.entries) {
          await controller.flushLocalState();
          if (_inactive) return;
          if (controller.workspaceWarning.value != null) {
            throw StateError('Thread read progress is waiting for storage.');
          }
          final position = entry.value;
          try {
            final sharingRevision = controller.readReceiptSharingRevision;
            await (controller.backend as ThreadBackend).markThreadRead(
              position.roomId,
              position.rootEventId,
              position.eventId,
              controller.shareReadReceipts.value,
            );
            if (_inactive) return;
            if (sharingRevision == controller.readReceiptSharingRevision) {
              controller.acknowledgeThreadRead(entry.key, position);
            }
          } catch (_) {
            failed = true;
          }
        }
      }
      for (final entry in controller.reads.progress.entries) {
        if (_inactive) return;
        final p = entry.value;
        if ((!p.pending || p.reminder == true) && !p.reminderPending) continue;
        // Persist before the request so abrupt termination cannot lose an
        // offline frontier merely because its network request was in flight.
        await controller.flushLocalState();
        if (controller.workspaceWarning.value != null) {
          throw StateError('Local read progress is waiting for storage.');
        }
        if (_inactive) return;
        try {
          if (p.reminderPending && p.reminder != null) {
            await source!.setRoomUnread(entry.key, p.reminder!);
            if (_inactive) return;
          }
          var readAcknowledged = false;
          if (p.pending && p.seen != null && p.reminder != true) {
            final sharingRevision = controller.readReceiptSharingRevision;
            await source!.advanceReadState(
              entry.key,
              p.seen!,
              p.fullyRead,
              controller.shareReadReceipts.value,
            );
            if (_inactive) return;
            readAcknowledged =
                sharingRevision == controller.readReceiptSharingRevision;
          }
          controller.reads.acknowledge(
            entry.key,
            p,
            read: readAcknowledged,
            reminder: p.reminderPending,
          );
        } catch (_) {
          failed = true;
        }
      }
      if (!_inactive) {
        controller.readWarning.value =
            controller.readCapacityWarning ??
            (failed
                ? 'Read progress is saved locally and waiting to sync.'
                : null);
      }
      if (!failed) _retrySeconds = 1;
    } catch (_) {
      failed = true;
      if (!_inactive) {
        controller.readWarning.value = controller.workspaceWarning.value == null
            ? controller.readCapacityWarning ??
                  'Read progress is saved locally and waiting to sync.'
            : 'Read progress could not be saved. Keep Bloat open while storage retries.';
      }
    } finally {
      _sending = false;
      if (!_inactive) {
        if (failed) {
          _sendTimer = Timer(Duration(seconds: _retrySeconds), () {
            _sendTimer = null;
            unawaited(_send());
          });
          _retrySeconds = math.min(10, _retrySeconds * 2);
        } else {
          _queueSend();
        }
      }
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _declinedThreadRead = null;
    if (sendUpdates) controller.threadPanel.removeListener(_paneChanged);
    final pane = _paneReads;
    _paneReads = null;
    // Remove exposure listeners immediately, before the pane's controller dies.
    final paneDisposal = pane?.dispose();
    _sendTimer?.cancel();
    for (final exposure in _exposures.values) {
      exposure.timer?.cancel();
    }
    _exposures.clear();
    controller.visibility.removeListener(_viewChanged);
    controller.supplementalVisibility.removeListener(_viewChanged);
    controller.conversationObscured.removeListener(_viewChanged);
    controller.selection.removeListener(_viewChanged);
    controller.reads.removeListener(_progressChanged);
    controller.threadReads.removeListener(_threadProgressChanged);
    controller.connection.removeListener(_connectionChanged);
    await _events?.cancel();
    await paneDisposal;
  }
}
