import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent, ViewportOffset;
import 'package:flutter/scheduler.dart';

import '../../core/models.dart';
import 'timeline_extents.dart';
import 'timeline_selection.dart';

/// SliverLayoutBuilder reselects the window during viewport corrections too,
/// so a distant anchor can settle before paint without walking skipped rows.
class WindowedTimeline extends StatefulWidget {
  const WindowedTimeline({
    super.key,
    required this.controller,
    required this.messages,
    required this.extents,
    required this.padding,
    required this.itemBuilder,
    required this.history,
    required this.revision,
    this.shrinkWrap = false,
  });
  final ScrollController controller;
  final List<ChatMessage> messages;
  final TimelineExtents extents;
  final EdgeInsets padding;
  final IndexedWidgetBuilder itemBuilder;
  final Widget history;
  final Object revision;
  final bool shrinkWrap;

  @override
  State<WindowedTimeline> createState() => _WindowedTimelineState();
}

class _WindowedTimelineState extends State<WindowedTimeline> {
  final _builtRows = <int, Widget>{};
  final _selection = TimelineSelectionRetention();
  Widget? _rows;
  (int, int, int, int)? _window;
  bool _selectionFramePending = false;

  @override
  void initState() {
    super.initState();
    widget.extents.addListener(_measurementsChanged);
    _selection.addListener(_selectionChanged);
  }

  void _measurementsChanged() {
    // Only the sliver spacers need the new heights. Keep the composer, header
    // and timestamp measurements out of ordinary scrolling frames.
    setState(() {
      if (_selection.messageIds.isNotEmpty) _rows = null;
    });
  }

  void _selectionChanged() {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      if (_selectionFramePending) return;
      _selectionFramePending = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _selectionFramePending = false;
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.extents.removeListener(_measurementsChanged);
    _selection.removeListener(_selectionChanged);
    _selection.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(WindowedTimeline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.extents != widget.extents) {
      oldWidget.extents.removeListener(_measurementsChanged);
      widget.extents.addListener(_measurementsChanged);
    }
    if (oldWidget.revision != widget.revision) {
      _builtRows.clear();
      _rows = null;
    }
  }

  @override
  Widget build(BuildContext context) => _OrderedScrollView(
    revision: widget.revision,
    retention: _selection,
    messageIds: widget.messages.reversed
        .map((m) => m.id)
        .toList(growable: false),
    controller: widget.controller,
    reverse: true,
    shrinkWrap: widget.shrinkWrap,
    semanticChildCount: widget.messages.length + 1,
    // Reselect the destination during this frame's layout, without constructing
    // extra offscreen rows on every cold room switch or history jump.
    scrollCacheExtent: const ScrollCacheExtent.pixels(0),
    slivers: [
      SliverPadding(
        padding: widget.padding,
        sliver: SliverLayoutBuilder(
          builder: (context, constraints) {
            final extents = widget.extents, messages = widget.messages;
            final offsets = extents.prefix;
            final startOffset = math.max(
              0.0,
              constraints.scrollOffset + constraints.cacheOrigin,
            );
            final endOffset = startOffset + constraints.remainingCacheExtent;
            final visibleStart = extents
                .indexAt(startOffset)
                .clamp(0, messages.length);
            final visibleEnd = math.min(
              messages.length,
              extents.indexAt(endOffset) + 1,
            );
            var selectedStart = messages.length, selectedEnd = 0;
            for (final id in _selection.messageIds) {
              final index = extents.indexOf(id);
              if (index == null) continue;
              selectedStart = math.min(selectedStart, index);
              selectedEnd = math.max(selectedEnd, index + 1);
            }
            final intervals = [
              (visibleStart, visibleEnd),
              if (selectedStart < selectedEnd) (selectedStart, selectedEnd),
            ]..sort((a, b) => a.$1.compareTo(b.$1));
            if (intervals.length == 2 &&
                intervals.first.$2 >= intervals.last.$1) {
              intervals[0] = (
                intervals.first.$1,
                math.max(intervals.first.$2, intervals.last.$2),
              );
              intervals.removeLast();
            }
            final start = intervals.first.$1, end = intervals.last.$2;
            final window = (
              visibleStart,
              visibleEnd,
              selectedStart,
              selectedEnd,
            );
            if (_rows == null || _window != window) {
              _window = window;
              _rows = SliverToBoxAdapter(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  verticalDirection: VerticalDirection.up,
                  children: [
                    for (var part = 0; part < intervals.length; part++) ...[
                      if (part > 0)
                        SizedBox(
                          key: ValueKey((
                            'selection-gap',
                            intervals[part - 1].$2,
                            intervals[part].$1,
                          )),
                          height:
                              offsets[intervals[part].$1] -
                              offsets[intervals[part - 1].$2],
                        ),
                      for (
                        var index = intervals[part].$1;
                        index < intervals[part].$2;
                        index++
                      )
                        IndexedSemantics(
                          key: ValueKey(messages[index].id),
                          index: index,
                          child: _builtRows.putIfAbsent(
                            index,
                            () => widget.itemBuilder(context, index),
                          ),
                        ),
                    ],
                  ],
                ),
              );
            }
            return SliverMainAxisGroup(
              slivers: [
                SliverToBoxAdapter(child: SizedBox(height: offsets[start])),
                _rows!,
                SliverToBoxAdapter(
                  child: SizedBox(height: offsets.last - offsets[end]),
                ),
                SliverToBoxAdapter(
                  child: IndexedSemantics(
                    index: messages.length,
                    child: widget.history,
                  ),
                ),
              ],
            );
          },
        ),
      ),
    ],
  );
}

/// Insert the ordered container below Scrollable's own selection handler, so
/// its normal edge dragging/autoscroll continues to receive selection events.
class _OrderedScrollView extends CustomScrollView {
  const _OrderedScrollView({
    required this.revision,
    required this.retention,
    required this.messageIds,
    required super.controller,
    required super.reverse,
    required super.shrinkWrap,
    required super.semanticChildCount,
    required super.scrollCacheExtent,
    required super.slivers,
  });
  final List<String> messageIds;
  final TimelineSelectionRetention retention;
  final Object revision;

  @override
  Widget buildViewport(
    BuildContext context,
    ViewportOffset offset,
    AxisDirection axisDirection,
    List<Widget> slivers,
  ) => TimelineSelection(
    revision: revision,
    retention: retention,
    messageIds: messageIds,
    child: super.buildViewport(context, offset, axisDirection, slivers),
  );
}
