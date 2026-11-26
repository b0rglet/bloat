import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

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

typedef _RoomReadRequest = ({
  String room,
  String seen,
  String? fullyRead,
  bool share,
});
typedef _ThreadReadRequest = ({
  String room,
  String root,
  String seen,
  bool share,
});
typedef _ReminderRequest = ({String room, bool unread});

/// Visibility and focus drive local progress. Network retries do not gate it.
class ReadCoordinator with WidgetsBindingObserver {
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
  final _messagesByEvent = Expando<Map<String, ChatMessage>>();
  // One declined, completed local observation for the current pane. This is
  // not another durable queue: accepted work remains in account.threadReads.
  ({ThreadReadPosition position, int generation, int content})?
  _declinedThreadRead;
  String? _room;
  int _generation = -1;
  StreamSubscription<DesktopEvent>? _events;
  Timer? _sendTimer;
  bool _focused = false, _disposed = false, _sending = false;
  bool _observingAppFocus = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _focused = state == AppLifecycleState.resumed;
    _viewChanged();
  }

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
    // An in-flight rejection can settle while quit has paused presentation.
    // Restore its action on cancelled quit without replacing a different error.
    if ((_sessionFailure != null || _blocked.isNotEmpty) &&
        (controller.readWarning.value == null ||
            controller.readWarning.value == _syncWarning)) {
      _publishWarning();
    }
  }

  bool _storageLimited = false;
  int _retrySeconds = 1;
  final _blocked = <Object, ChatFailure>{};
  ChatFailure? _sessionFailure;
  String? _syncWarning;
  ConnectionStatus? _lastConnection;
  ReadStateBackend? get source => controller.backend is ReadStateBackend
      ? controller.backend as ReadStateBackend
      : null;

  Future<void> start() async {
    if (source == null) return;
    _lastConnection = controller.connection.value;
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
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      _observingAppFocus = true;
      WidgetsBinding.instance.addObserver(this);
      _focused =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      _viewChanged();
      _queueSend();
      return;
    }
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
    if (_disposed) return;
    controller.setReadViewActive(
      _focused &&
          !controller.conversationObscured.value &&
          !controller.inspectorCoversMain,
    );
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
    // Visibility changes on every scroll frame. The immutable message snapshot
    // changes only when the timeline does, including edits and decryption.
    final messages = controller.timeline.value.messages;
    final bodies = _messagesByEvent[messages] ??= {
      for (final message in messages) ?message.eventId: message,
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
    final connection = controller.connection.value;
    if (connection == _lastConnection) return;
    _lastConnection = connection;
    _sendTimer?.cancel();
    _sendTimer = null;
    if (connection == ConnectionStatus.online) {
      _retrySeconds = 1;
      _queueSend();
    }
  }

  /// Retry retained progress after the user has corrected an account/server issue.
  void retry() {
    if (_disposed) return;
    _blocked.clear();
    _sessionFailure = null;
    _sendTimer?.cancel();
    _sendTimer = null;
    _retrySeconds = 1;
    _publishWarning();
    _queueSend();
  }

  bool get canRetry =>
      !_disposed &&
      (_sessionFailure != null || _blocked.isNotEmpty) &&
      controller.readWarning.value == _syncWarning;

  bool get _canSend =>
      sendUpdates &&
      !_inactive &&
      _sessionFailure == null &&
      controller.connection.value == ConnectionStatus.online;

  _RoomReadRequest? _roomRequest(String room, RoomReadProgress p) =>
      p.pending && p.seen != null && !controller.reads.reminderActive(room)
      ? (
          room: room,
          seen: p.seen!,
          fullyRead: p.fullyRead,
          share: controller.shareReadReceipts.value,
        )
      : null;

  _ReminderRequest? _reminderRequest(String room, RoomReadProgress p) =>
      p.reminderPending && p.reminder != null
      ? (room: room, unread: p.reminder!)
      : null;

  _ThreadReadRequest _threadRequest(ThreadReadPosition p) => (
    room: p.roomId,
    root: p.rootEventId,
    seen: p.eventId,
    share: controller.shareReadReceipts.value,
  );

  Iterable<Object> _pendingRequests() sync* {
    if (controller.backend is ThreadBackend) {
      for (final p in controller.threadReads.value.values) {
        yield _threadRequest(p);
      }
    }
    for (final entry in controller.reads.progress.entries) {
      if (_roomRequest(entry.key, entry.value) case final request?) {
        yield request;
      }
      if (_reminderRequest(entry.key, entry.value) case final request?) {
        yield request;
      }
    }
  }

  bool _eligible(Object? request) =>
      request != null && !_blocked.containsKey(request);

  bool _hasEligibleWork() {
    if (_blocked.isEmpty) return _pendingRequests().isNotEmpty;
    final pending = _pendingRequests().toSet();
    final blockedCount = _blocked.length;
    // Store only failures for current pending work, never every rejected frontier.
    _blocked.removeWhere((request, _) => !pending.contains(request));
    if (_blocked.length != blockedCount) _publishWarning();
    return pending.any(_eligible);
  }

  void _publishWarning({bool retryableFailure = false}) {
    final previous = _syncWarning;
    final failure = _sessionFailure ?? _blocked.values.firstOrNull;
    _syncWarning = controller.workspaceWarning.value != null
        ? 'Read progress could not be saved. Keep Bloat open while storage retries.'
        : controller.readCapacityWarning ??
              (failure != null
                  ? 'Read progress is saved locally. ${failure.message}'
                  : retryableFailure
                  ? 'Read progress is saved locally and waiting to sync.'
                  : null);
    // The controller also reports stream failures here. Clear only our warning;
    // a receipt success must not dismiss an unrelated connection error.
    if (_syncWarning != null || controller.readWarning.value == previous) {
      controller.readWarning.value = _syncWarning;
    }
  }

  bool _recordFailure(Object request, Object error) {
    if (error is! ChatFailure || error.retryable) return true;
    _blocked[request] = error;
    if (error.kind == ChatFailureKind.sessionExpired ||
        error.kind == ChatFailureKind.authentication) {
      _sessionFailure = error;
    }
    return false;
  }

  void _queueSend() {
    if (!sendUpdates || _inactive || _sending) return;
    final pending = _hasEligibleWork();
    if (!_canSend || _sendTimer != null || !pending) {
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
    if (!_canSend || _sending || source == null || !_hasEligibleWork()) return;
    _sending = true;
    var retryableFailure = false;
    try {
      if (controller.backend is ThreadBackend) {
        for (final entry in controller.threadReads.value.entries) {
          final position = entry.value;
          if (!_eligible(_threadRequest(position))) continue;
          if (!await _persist()) return;
          final request = _threadRequest(position);
          if (!_eligible(request)) continue;
          try {
            final sharingRevision = controller.readReceiptSharingRevision;
            await (controller.backend as ThreadBackend).markThreadRead(
              request.room,
              request.root,
              request.seen,
              request.share,
            );
            if (_inactive) return;
            if (sharingRevision == controller.readReceiptSharingRevision) {
              controller.acknowledgeThreadRead(entry.key, position);
            }
          } catch (error) {
            retryableFailure =
                _recordFailure(request, error) || retryableFailure;
          }
          if (!_canSend) return;
        }
      }
      for (final entry in controller.reads.progress.entries) {
        if (!_canSend) return;
        var p = entry.value;
        final reminder = _reminderRequest(entry.key, p);
        if (_eligible(reminder)) {
          if (!await _persist()) return;
          try {
            await source!.setRoomUnread(reminder!.room, reminder.unread);
            if (_inactive) return;
            controller.reads.acknowledge(entry.key, p, read: false);
          } catch (error) {
            retryableFailure =
                _recordFailure(reminder!, error) || retryableFailure;
          }
          if (!_canSend) return;
          // A reminder acknowledgement replaces progress; newer local work may
          // also have arrived while it was in flight. Never acknowledge it as p.
          final current = controller.reads.forRoom(entry.key);
          if (current == null) continue;
          p = current;
        }
        if (!_eligible(_roomRequest(entry.key, p))) continue;
        if (!await _persist()) return;
        if (!identical(controller.reads.forRoom(entry.key), p)) continue;
        final request = _roomRequest(entry.key, p);
        if (request == null || !_eligible(request)) continue;
        try {
          final sharingRevision = controller.readReceiptSharingRevision;
          await source!.advanceReadState(
            request.room,
            request.seen,
            request.fullyRead,
            request.share,
          );
          if (_inactive) return;
          controller.reads.acknowledge(
            entry.key,
            p,
            read: sharingRevision == controller.readReceiptSharingRevision,
            reminder: false,
          );
        } catch (error) {
          retryableFailure = _recordFailure(request, error) || retryableFailure;
        }
      }
    } catch (_) {
      retryableFailure = true;
    } finally {
      _sending = false;
      if (!_inactive) {
        final pending = _hasEligibleWork();
        _publishWarning(retryableFailure: retryableFailure);
        if (!retryableFailure) _retrySeconds = 1;
        if (retryableFailure && _canSend && pending) {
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

  Future<bool> _persist() async {
    // Persist before each request so termination cannot lose an offline frontier.
    await controller.flushLocalState();
    if (!_canSend) return false;
    if (controller.workspaceWarning.value != null) {
      throw StateError('Local read progress is waiting for storage.');
    }
    return true;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_observingAppFocus) WidgetsBinding.instance.removeObserver(this);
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
