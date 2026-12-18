import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../app/native_fields.dart' show BloatSelectionArea;

/// Copy after a selection-driven window expansion has registered its text.
/// Flutter still owns the selection contents, partial edges and clipboard action.
class TimelineSelectionArea extends StatelessWidget {
  const TimelineSelectionArea({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Actions(
    actions: {
      CopySelectionTextIntent: _CopyAfterLayoutAction(() => context.mounted),
    },
    child: BloatSelectionArea(child: child),
  );
}

class _CopyAfterLayoutAction extends Action<CopySelectionTextIntent> {
  _CopyAfterLayoutAction(this.isMounted);
  final bool Function() isMounted;

  @override
  Future<void> invoke(CopySelectionTextIntent intent) async {
    final action = callingAction;
    await WidgetsBinding.instance.endOfFrame;
    // Nested selection registrars finish merging additions after layout.
    await Future<void>.value();
    if (isMounted()) action?.invoke(intent);
  }
}

/// Selected rows stay mounted while their viewport moves. The owner still
/// virtualizes every row outside this interval and releases it on collapse.
class TimelineSelectionRetention extends ChangeNotifier {
  Set<String> _messageIds = const {};
  Set<String> get messageIds => _messageIds;

  void _retain(Set<String> ids) {
    if (setEquals(ids, _messageIds)) return;
    _messageIds = Set.unmodifiable(ids);
    notifyListeners();
  }
}

/// Uses known message order for selection across rows. Flutter still handles
/// selection, geometry and column order inside each row through its public API.
class TimelineSelection extends StatefulWidget {
  const TimelineSelection({
    super.key,
    required this.messageIds,
    required this.child,
    this.retention,
    this.revision,
  });
  final List<String> messageIds;
  final Widget child;
  final TimelineSelectionRetention? retention;
  final Object? revision;

  /// Capture the same fragments and separators as keyboard copy before the
  /// context menu takes focus and Flutter clears the active selection.
  static String? selectedTextAt(BuildContext context, Offset position) {
    final delegate = context
        .getInheritedWidgetOfExactType<_OrderScope>()
        ?.delegate;
    if (delegate == null ||
        delegate.value.status != SelectionStatus.uncollapsed) {
      return null;
    }
    final transform = delegate.getTransformTo(null);
    for (final rect in delegate.value.selectionRects) {
      if (MatrixUtils.transformRect(transform, rect).contains(position)) {
        return delegate.getSelectedContent()?.plainText;
      }
    }
    return null;
  }

  @override
  State<TimelineSelection> createState() => _TimelineSelectionState();
}

class _TimelineSelectionState extends State<TimelineSelection> {
  final _delegate = _TimelineSelectionDelegate();

  @override
  void didUpdateWidget(TimelineSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision ||
        !listEquals(oldWidget.messageIds, widget.messageIds)) {
      _delegate.restoreSelectionAfterLayout();
    }
  }

  @override
  Widget build(BuildContext context) {
    _delegate.retention = widget.retention;
    _delegate.updateOrder(widget.messageIds);
    return SelectionContainer(
      delegate: _delegate,
      child: _OrderScope(delegate: _delegate, child: widget.child),
    );
  }

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }
}

class TimelineSelectionRow extends StatefulWidget {
  const TimelineSelectionRow({
    super.key,
    required this.messageId,
    required this.child,
  });
  final String messageId;
  final Widget child;

  @override
  State<TimelineSelectionRow> createState() => _TimelineSelectionRowState();
}

class _TimelineSelectionRowState extends State<TimelineSelectionRow> {
  _RowRegistrar? _registrar;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final delegate = context
        .dependOnInheritedWidgetOfExactType<_OrderScope>()!
        .delegate;
    if (_registrar?.delegate != delegate) {
      _registrar = _RowRegistrar(delegate, widget.messageId);
    }
  }

  @override
  void didUpdateWidget(TimelineSelectionRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId != widget.messageId) {
      _registrar = _RowRegistrar(_registrar!.delegate, widget.messageId);
    }
  }

  @override
  Widget build(BuildContext context) =>
      SelectionRegistrarScope(registrar: _registrar!, child: widget.child);
}

class _OrderScope extends InheritedWidget {
  const _OrderScope({required this.delegate, required super.child});
  final _TimelineSelectionDelegate delegate;
  @override
  bool updateShouldNotify(_OrderScope oldWidget) =>
      oldWidget.delegate != delegate;
}

class _RowRegistrar implements SelectionRegistrar {
  _RowRegistrar(this.delegate, this.messageId);
  final _TimelineSelectionDelegate delegate;
  final String messageId;

  @override
  void add(Selectable selectable) {
    delegate.messages[selectable] = messageId;
    delegate.add(selectable);
  }

  @override
  void remove(Selectable selectable) {
    delegate.remove(selectable);
    delegate.messages.remove(selectable);
  }
}

class _TimelineSelectionDelegate extends StaticSelectionContainerDelegate {
  final messages = <Selectable, String>{};
  Map<String, int> _order = const {};
  List<String> _ids = const [];
  bool _sortPending = false, _disposed = false;
  TimelineSelectionRetention? retention;
  Set<String>? _allIds;
  bool _repairPending = false;

  void restoreSelectionAfterLayout() {
    if (_repairPending) return;
    _repairPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // RenderParagraph may reset an edited fragment without re-registering it.
      // Wait for other registrars' layout additions before restoring interiors.
      scheduleMicrotask(() {
        _repairPending = false;
        if (_disposed || value.status != SelectionStatus.uncollapsed) return;
        final first = currentSelectionStartIndex;
        final last = currentSelectionEndIndex;
        if (first < 0 || last < 0) return;
        final low = first < last ? first : last;
        final high = first > last ? first : last;
        for (var index = 0; index < selectables.length; index++) {
          final selectable = selectables[index];
          if (_allIds?.contains(messages[selectable]) ??
              (index > low && index < high)) {
            selectable.dispatchSelectionEvent(const SelectAllSelectionEvent());
          }
        }
        _retainSelection();
      });
    });
  }

  void _retainSelection() {
    if (_disposed) return;
    final all = _allIds;
    if (all != null) {
      retention?._retain(all.intersection(_order.keys.toSet()));
      return;
    }
    retention?._retain({
      if (value.status == SelectionStatus.uncollapsed)
        for (final selectable in selectables)
          if (selectable.value.hasSelection && messages[selectable] != null)
            messages[selectable]!,
    });
  }

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    _allIds = event.type == SelectionEventType.selectAll ? _ids.toSet() : null;
    final result = super.dispatchSelectionEvent(event);
    _retainSelection();
    return result;
  }

  @override
  void ensureChildUpdated(Selectable selectable) {
    if (_allIds case final Set<String> all) {
      selectable.dispatchSelectionEvent(
        all.contains(messages[selectable])
            ? const SelectAllSelectionEvent()
            : const ClearSelectionEvent(),
      );
      return;
    }
    super.ensureChildUpdated(selectable);
  }

  @override
  void didChangeSelectables() {
    // The selected children remain mounted as the viewport moves. Refresh the
    // cached edge locations from their current geometry before StaticSelection
    // replays those edges for newly visible children.
    if (value.status == SelectionStatus.uncollapsed) {
      didReceiveSelectionBoundaryEvents();
    }
    super.didChangeSelectables();
    if (_allIds case final Set<String> all) {
      currentSelectionStartIndex = currentSelectionEndIndex = -1;
      for (var index = 0; index < selectables.length; index++) {
        final selectable = selectables[index];
        final selected = all.contains(messages[selectable]);
        dispatchSelectionEventToChild(
          selectable,
          selected
              ? const SelectAllSelectionEvent()
              : const ClearSelectionEvent(),
        );
        if (selected) {
          if (currentSelectionStartIndex < 0) {
            currentSelectionStartIndex = index;
          }
          currentSelectionEndIndex = index;
        }
      }
      didReceiveSelectionBoundaryEvents();
      layoutDidChange();
    }
    _retainSelection();
  }

  void updateOrder(List<String> ids) {
    if (listEquals(ids, _ids)) return;
    _ids = List.unmodifiable(ids);
    _order = {for (var i = 0; i < ids.length; i++) ids[i]: i};
    _allIds?.retainAll(ids);
    // Appends/prepends preserve the relative order of existing selectable rows.
    // A reordered local echo must also preserve the active selection endpoints.
    var previous = -1;
    for (final selectable in selectables) {
      final rank = _order[messages[selectable]];
      if (rank == null) continue;
      if (rank < previous && !_sortPending) {
        _sortPending = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _sortPending = false;
          if (_disposed) return;
          final start = currentSelectionStartIndex < 0
              ? null
              : selectables[currentSelectionStartIndex];
          final end = currentSelectionEndIndex < 0
              ? null
              : selectables[currentSelectionEndIndex];
          selectables.sort(compareOrder);
          currentSelectionStartIndex = start == null
              ? -1
              : selectables.indexOf(start);
          currentSelectionEndIndex = end == null
              ? -1
              : selectables.indexOf(end);
          didChangeSelectables();
        });
      }
      previous = rank;
    }
  }

  /// Flutter joins the selected fragments directly. Put a tab between columns
  /// on the same line of a message and a newline between its lines and
  /// between messages. Fragments of one paragraph and inline widgets in it
  /// overlap, and stay joined.
  @override
  SelectedContent? getSelectedContent() {
    final output = StringBuffer();
    Selectable? previous;
    String? previousText;
    for (final selectable in selectables) {
      final text = selectable.getSelectedContent()?.plainText;
      if (text == null || text.isEmpty) continue;
      if (previous != null) {
        final message = messages[selectable];
        if (message == null || message != messages[previous]) {
          output.write(_lineBreak(previousText!, text));
        } else {
          final before = _globalRect(previous), after = _globalRect(selectable);
          if (!before.overlaps(after)) {
            final beside =
                after.left >= before.right - precisionErrorTolerance &&
                after.top < before.bottom &&
                before.top < after.bottom;
            output.write(beside ? '\t' : _lineBreak(previousText!, text));
          }
        }
      }
      output.write(text);
      previous = selectable;
      previousText = text;
    }
    return previous == null
        ? null
        : SelectedContent(plainText: output.toString());
  }

  static String _lineBreak(String before, String after) =>
      before.endsWith('\n') || after.startsWith('\n') ? '' : '\n';

  static Rect _globalRect(Selectable selectable) => MatrixUtils.transformRect(
    selectable.getTransformTo(null),
    Offset.zero & selectable.size,
  );

  @override
  Comparator<Selectable> get compareOrder => (a, b) {
    final first = _order[messages[a]], second = _order[messages[b]];
    if (first != null && second != null && first != second) {
      return first.compareTo(second);
    }
    if (first != null && first == second) {
      // IRC columns use different font sizes but share a baseline. Their text
      // bounds must not put a taller body before its timestamp and username.
      final aLeft = MatrixUtils.transformPoint(
        a.getTransformTo(null),
        Offset.zero,
      ).dx;
      final bLeft = MatrixUtils.transformPoint(
        b.getTransformTo(null),
        Offset.zero,
      ).dx;
      if ((aLeft - bLeft).abs() > precisionErrorTolerance) {
        return aLeft.compareTo(bLeft);
      }
    }
    return super.compareOrder(a, b);
  };

  @override
  void dispose() {
    _disposed = true;
    messages.clear();
    super.dispose();
  }
}
