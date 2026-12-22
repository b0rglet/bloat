import 'package:flutter/rendering.dart';

import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/scroll_anchor.dart';
import 'anchored_scroll_controller.dart';
import 'measured_timeline_row.dart';
import 'timeline_extents.dart';

class TimelineRowGeometry {
  const TimelineRowGeometry(
    this.message,
    this.top,
    this.size,
    this.viewportHeight,
  );
  final ChatMessage message;
  final Size size;
  final double top, viewportHeight;
  double get height => size.height;
}

/// Keeps the message being read stationary when the bounded timeline changes.
/// Layout corrections happen before paint and never animate pointer input.
class TimelinePosition {
  TimelinePosition(
    this.owner,
    this.roomId, {
    required this.onLayout,
    String? focusEventId,
  }) : historical = focusEventId != null,
       _centerTarget = focusEventId != null {
    final saved = focusEventId == null
        ? owner.workspace.scrollAnchors[roomId]
        : ScrollAnchor(
            messageId: focusEventId,
            eventId: focusEventId,
            top: 0,
            pixels: 0,
          );
    if (saved != null) {
      _pending = [saved];
      restoring = true;
    }
    scroll = AnchoredScrollController(
      resolvePixels: _resolvePixels,
      onViewportResize: preserve,
      initialPixels: _initialPixels,
    );
    scroll.addListener(_scrolled);
  }
  final ChatController owner;
  final String roomId;
  final VoidCallback onLayout;
  final bool historical;
  bool _centerTarget;
  late final AnchoredScrollController scroll;
  final rows = <String, RenderTimelineRow>{};
  final extents = TimelineExtents();
  List<ChatMessage> _messages = const [];
  List<ChatMessage> _reversed = const [];
  List<ChatMessage> get reversedMessages => _reversed;
  List<ScrollAnchor> _snapshot = const [];
  List<ScrollAnchor>? _pending;
  double _snapshotPixels = 0, _lastPixels = 0, _userDelta = 0;
  bool _snapshotAtLatest = true, _followLatest = false;
  bool restoring = false;
  bool unavailable = false;
  bool get settling => _pending != null;
  int _passes = 0, _seekPasses = 0;
  double viewportHeight = 0;
  EdgeInsets overlay = EdgeInsets.zero;
  double _centeredTop(double height, double rowHeight) =>
      overlay.top +
      ((height - overlay.vertical - rowHeight) / 2).clamp(0.0, double.infinity);

  void reveal(String eventId) {
    _pending = [
      ScrollAnchor(messageId: eventId, eventId: eventId, top: 0, pixels: 0),
    ];
    _centerTarget = true;
    _followLatest = false;
    _userDelta = 0;
    _passes = _seekPasses = 0;
    restoring = true;
    unavailable = false;
    onLayout();
  }

  double? _initialPixels() {
    if (!restoring || viewportHeight <= 0 || !targetLoaded) return null;
    final saved = _pending!.firstWhere(
      (a) => _messages.any((m) => _matches(a, m)),
    );
    final message = _messages.firstWhere((m) => _matches(saved, m));
    return extents
        .pixelsFor(
          message.id,
          _centerTarget ? _centeredTop(viewportHeight, 28) : saved.top,
          viewportHeight,
        )
        ?.clamp(0, double.infinity);
  }

  void update(List<ChatMessage> messages) {
    if (identical(messages, _messages)) return;
    preserve();
    _messages = messages;
    _reversed = messages.reversed.toList(growable: false);
  }

  void preserve() {
    if (_pending != null || _snapshot.isEmpty || !scroll.hasClients) return;
    // Preserve an active elastic-edge gesture through the normal physics.
    if (scroll.position.outOfRange) return;
    _pending = _snapshot;
    _userDelta = scroll.position.pixels - _snapshotPixels;
    _followLatest = _snapshotAtLatest && _userDelta.abs() <= 2;
    _lastPixels = scroll.position.pixels;
  }

  void _scrolled() {
    final pixels = scroll.position.pixels;
    if (_pending != null && !restoring) {
      _userDelta += pixels - _lastPixels;
      if (_userDelta.abs() > 2) _followLatest = false;
    }
    _lastPixels = pixels;
  }

  List<TimelineRowGeometry> _geometry() {
    final result = <TimelineRowGeometry>[];
    for (final row in rows.values) {
      final message = extents.messageFor(row.id);
      if (message == null) continue;
      final point = row.viewportPosition;
      if (point == null) continue;
      result.add(
        TimelineRowGeometry(message, point.$1, row.measuredSize!, point.$2),
      );
    }
    return result;
  }

  bool _matches(ScrollAnchor anchor, ChatMessage message) =>
      anchor.eventId != null && anchor.eventId == message.eventId ||
      anchor.messageId == message.id;

  bool get targetLoaded =>
      _pending?.any(
        (anchor) => _messages.any((message) => _matches(anchor, message)),
      ) ??
      false;

  double? _resolvePixels(double min, double max) {
    onLayout();
    if (_pending == null || !scroll.hasClients || _messages.isEmpty) {
      return null;
    }
    // Leave room for the viewport's own sliver/boundary corrections. A saved
    // anchor outside the first lazy page can seek across several frames.
    if (++_passes > 5) return null;
    final pixels = scroll.position.pixels;
    double? target;
    var precise = false;
    if (_followLatest) {
      target = min;
      precise = true;
    } else {
      final rows = _geometry();
      final anchors = _pending!;
      TimelineRowGeometry? match;
      ScrollAnchor? anchor;
      for (final candidate in anchors) {
        match = rows
            .where((row) => _matches(candidate, row.message))
            .firstOrNull;
        if (match != null) {
          anchor = candidate;
          break;
        }
      }
      if (match != null && anchor != null) {
        precise = true;
        // If the anchored row itself shrinks, keep some of its content visible.
        final top =
            (_centerTarget
                    ? _centeredTop(match.viewportHeight, match.height)
                    : anchor.top)
                .clamp(
                  -((match.height - .1).clamp(0, double.infinity)),
                  (match.viewportHeight - .1).clamp(0, double.infinity),
                ) +
            _userDelta;
        target = pixels + top - match.top;
      } else if (targetLoaded && rows.isNotEmpty) {
        final saved = anchors.firstWhere(
          (candidate) =>
              _messages.any((message) => _matches(candidate, message)),
        );
        final message = _messages.firstWhere((m) => _matches(saved, m));
        target = extents.pixelsFor(
          message.id,
          _centerTarget
              ? _centeredTop(rows.first.viewportHeight, 28)
              : saved.top,
          rows.first.viewportHeight,
        );
        if (target != null) target += _userDelta;
        // A deliberate large input can move the original anchor outside the
        // window. Accept the new destination instead of seeking it back onscreen.
        if (!restoring && _userDelta.abs() > rows.first.viewportHeight) {
          precise = true;
        }
        if (++_seekPasses > 24) {
          abandonRestore();
          return null;
        }
      } else {
        // A removed/redacted anchor can use a still-visible neighbour. If the
        // whole window was replaced, there is no defensible geometric offset.
        if (!restoring) abandonRestore();
        return null;
      }
    }
    if (target == null) return null;
    target = target.clamp(min, max);
    _lastPixels = target;
    if ((target - pixels).abs() <= .1) {
      if (precise) {
        _pending = null;
        restoring = false;
        _centerTarget = false;
        _seekPasses = 0;
      }
      return null;
    }
    return target;
  }

  /// Snapshot visible rows once for both scroll restoration and read tracking.
  List<TimelineRowGeometry> afterLayout() {
    _passes = 0;
    if (!scroll.hasClients || !scroll.position.hasContentDimensions) {
      return const [];
    }
    if (_pending != null) {
      if (targetLoaded) {
        final rows = _geometry();
        if (rows.isNotEmpty) {
          final box = this.rows[rows.first.message.id];
          RenderAbstractViewport.maybeOf(box)?.markNeedsLayout();
        }
      }
      return const [];
    }
    final rows =
        _geometry()
            .where(
              (row) => row.top < row.viewportHeight && row.top + row.height > 0,
            )
            .toList()
          ..sort((a, b) => a.top.compareTo(b.top));
    if (rows.isEmpty) return rows;
    // Prefer a complete row over a clipped fragment at the viewport edge. A
    // single tall row remains a valid anchor when no complete row fits.
    bool complete(TimelineRowGeometry row) =>
        row.top >= 0 && row.top + row.height <= row.viewportHeight;
    final pixels = scroll.position.pixels;
    _lastPixels = _snapshotPixels = pixels;
    _snapshotAtLatest = pixels <= 2;
    final completeAnchors = <ScrollAnchor>[], partialAnchors = <ScrollAnchor>[];
    for (final row in rows) {
      // Membership notices can disappear as soon as the setting changes.
      if (row.message.kind == MessageKind.membership) continue;
      (complete(row) ? completeAnchors : partialAnchors).add(
        ScrollAnchor(
          messageId: row.message.id,
          eventId: row.message.eventId,
          top: row.top,
          pixels: pixels.clamp(0, double.infinity),
        ),
      );
    }
    _snapshot = completeAnchors..addAll(partialAnchors);
    if (!historical || owner.timeline.value.isThread) {
      owner.saveScrollAnchor(
        roomId,
        _snapshotAtLatest
            ? null
            : _snapshot.where((anchor) => anchor.isPersistable).firstOrNull,
      );
    }
    return rows;
  }

  void abandonRestore() {
    _centerTarget = false;
    unavailable = true;
    restoring = false;
    _pending = null;
  }

  void latest() {
    _centerTarget = false;
    restoring = false;
    _pending = null;
    unavailable = false;
    _snapshotAtLatest = true;
    owner.saveScrollAnchor(roomId, null);
  }

  void dispose() {
    extents.dispose();
    scroll.dispose();
  }
}
