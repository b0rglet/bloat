import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../core/models.dart';
import 'timeline_layout.dart';

/// Bounded geometry only. Unknown offscreen rows use estimates, while mounted
/// rows always lay out at their natural height. The index follows the current
/// immutable message snapshot.
class TimelineExtents extends ChangeNotifier {
  final _heights = <String, (int, double)>{};
  List<ChatMessage> _messages = const [];
  final _signatures = <String, int>{};
  final _indices = <String, int>{};
  List<double> _prefix = const [0];
  Object? _shape;
  double _estimate = 27;
  double _bottomPadding = TimelineLayout.verticalPadding;
  bool _dirty = true;
  bool _changedDuringLayout = false;
  bool hasShape(Object shape) => _shape == shape;
  int? indexOf(String id) => _indices[id];

  ChatMessage? messageFor(String id) {
    final index = _indices[id];
    return index == null ? null : _messages[index];
  }

  void configure(
    List<ChatMessage> reversed,
    Object shape,
    double estimate, {
    double bottomPadding = TimelineLayout.verticalPadding,
  }) {
    _bottomPadding = bottomPadding;
    if (_shape != shape) {
      _heights.clear();
      _shape = shape;
      _dirty = true;
    }
    if (_estimate != estimate) {
      _estimate = estimate;
      _dirty = true;
    }
    // Measuring a newly visible row can request another layout with exactly
    // the same messages. Their signatures and positions are still current.
    if (identical(reversed, _messages)) return;
    _messages = reversed;
    _signatures.clear();
    _indices.clear();
    for (var i = 0; i < reversed.length; i++) {
      final m = reversed[i];
      _indices[m.id] = i;
      _signatures[m.id] = Object.hash(
        m.body,
        m.kind,
        m.timestamp,
        m.timestampKnown,
        m.senderName,
        m.highlighted,
        m.authenticity.warning != null,
        m.edited,
        m.isOwn,
        m.status,
        m.editStatus,
        m.redactionStatus,
        m.threadReplyCount,
        m.attachment?.image,
        m.attachment?.size,
        m.reply?.body,
        m.reply?.senderName,
        m.reply?.image != null,
        Object.hashAll(m.reactions.map((r) => Object.hash(r.key, r.count))),
      );
    }
    _heights.removeWhere((id, _) => !_indices.containsKey(id));
    _dirty = true;
  }

  void record(String id, double height) {
    final signature = _signatures[id];
    if (signature == null || !height.isFinite || height <= 0) return;
    final old = _heights[id];
    if (old?.$1 == signature && (old!.$2 - height).abs() < .01) return;
    _heights[id] = (signature, height);
    final previousHeight = old?.$1 == signature ? old!.$2 : _estimate;
    if ((height - previousHeight).abs() >= .01) {
      _dirty = _changedDuringLayout = true;
    }
  }

  void publishMeasurements() {
    if (!_changedDuringLayout) return;
    _changedDuringLayout = false;
    notifyListeners();
  }

  List<double> get prefix {
    if (_dirty) {
      final result = <double>[0];
      for (final message in _messages) {
        final id = message.id;
        final cached = _heights[id];
        final height = cached?.$1 == _signatures[id] ? cached!.$2 : _estimate;
        result.add(result.last + height);
      }
      _prefix = result;
      _dirty = false;
    }
    return _prefix;
  }

  int indexAt(double offset) {
    final offsets = prefix;
    var lo = 0, hi = _messages.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (offsets[mid + 1] <= offset) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// Make room to center a live notification at either end of the list.
  /// Newer rows take up the space below it as they arrive.
  ({double top, double bottom}) paddingToCenter(
    int index,
    double viewportHeight, {
    double coveredTop = 0,
    double coveredBottom = 0,
  }) {
    final offsets = prefix;
    final middle = (offsets[index] + offsets[index + 1]) / 2;
    final center =
        coveredTop +
        math.max(0.0, viewportHeight - coveredTop - coveredBottom) / 2;
    _bottomPadding = math.max(
      coveredBottom + TimelineLayout.verticalPadding,
      viewportHeight - center - middle,
    );
    final top = math.max(
      coveredTop + TimelineLayout.verticalPadding,
      center - (offsets.last - middle),
    );
    return (top: top, bottom: _bottomPadding);
  }

  double? pixelsFor(String id, double top, double viewportHeight) {
    final index = _indices[id];
    if (index == null) return null;
    final offsets = prefix;
    final height = offsets[index + 1] - offsets[index];
    // A negative saved offset may refer to an unmeasured very tall row.
    // Bring that row into the layout window first, then use its actual height.
    final estimatedTop = top.clamp(-height + .1, viewportHeight - .1);
    return _bottomPadding + offsets[index + 1] - viewportHeight + estimatedTop;
  }
}
