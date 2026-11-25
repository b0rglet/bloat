import '../../app/native_widgets.dart';

/// Only the message body joins this region. Sender, timestamp, quoted message
/// and controls stay outside the range selected by the message menu.
class MobileMessageSelection extends InheritedWidget {
  const MobileMessageSelection({
    super.key,
    required this.onFinished,
    required super.child,
  });
  final VoidCallback? onFinished;

  static Widget body(BuildContext context, Widget child) {
    final done = context
        .dependOnInheritedWidgetOfExactType<MobileMessageSelection>()
        ?.onFinished;
    return done == null ? child : _SelectedBody(onFinished: done, child: child);
  }

  @override
  bool updateShouldNotify(MobileMessageSelection old) =>
      onFinished != old.onFinished;
}

class _SelectedBody extends StatefulWidget {
  const _SelectedBody({required this.onFinished, required this.child});
  final VoidCallback onFinished;
  final Widget child;
  @override
  State<_SelectedBody> createState() => _SelectedBodyState();
}

class _SelectedBodyState extends State<_SelectedBody> {
  final _region = GlobalKey<SelectableRegionState>();
  final _focus = FocusNode();
  bool _hadSelection = false, _empty = true;
  @override
  void initState() {
    super.initState();
    _selectBody();
  }

  Future<void> _selectBody() async {
    // Selectable paragraphs register after layout. Nested registrars (such as
    // formatted code) merge their children in the following microtask.
    await WidgetsBinding.instance.endOfFrame;
    await Future<void>.value();
    if (!mounted) return;
    _focus.requestFocus();
    _region.currentState?.selectAll(SelectionChangedCause.toolbar);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextFieldTapRegion(
    onTapOutside: (_) => widget.onFinished(),
    child: SelectableRegion(
      key: _region,
      focusNode: _focus,
      selectionControls: cupertinoTextSelectionHandleControls,
      contextMenuBuilder: (_, state) =>
          CupertinoAdaptiveTextSelectionToolbar.buttonItems(
            anchors: state.contextMenuAnchors,
            buttonItems: [
              for (final item in state.contextMenuButtonItems)
                if (item.kind == ContextMenuButtonKind.copy)
                  item.copyWith(
                    onPressed: () {
                      item.onPressed?.call();
                      state.clearSelection();
                    },
                  )
                else
                  item,
            ],
          ),
      onSelectionChanged: (selection) {
        _empty = selection == null || selection.plainText.isEmpty;
        if (!_empty) {
          _hadSelection = true;
        } else if (_hadSelection) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _empty) widget.onFinished();
          });
        }
      },
      child: widget.child,
    ),
  );
}
