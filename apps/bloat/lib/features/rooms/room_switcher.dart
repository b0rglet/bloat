import 'package:flutter/services.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/account_navigation.dart';

class RoomSwitcher extends StatefulWidget {
  const RoomSwitcher({
    super.key,
    required this.rooms,
    required this.showAccounts,
  });

  final List<AccountRoomEntry> rooms;
  final bool showAccounts;

  @override
  State<RoomSwitcher> createState() => _RoomSwitcherState();
}

class _RoomSwitcherState extends State<RoomSwitcher> {
  final _input = TextEditingController();
  final _queryFocus = FocusNode();
  final _scroll = ScrollController();
  int? _highlight;
  int get _selected => _highlight ?? 0;
  String _query = '';
  late List<AccountRoomEntry> _matches = widget.rooms;

  void _filter() {
    if (_query.isEmpty) {
      _matches = widget.rooms;
      return;
    }
    // Names come first, so Return opens a named match rather than a room
    // whose random ID happens to contain the query.
    final named = <AccountRoomEntry>[], identified = <AccountRoomEntry>[];
    for (final entry in widget.rooms) {
      if (entry.room.name.toLowerCase().contains(_query)) {
        named.add(entry);
      } else if (_identifies(entry.room.id.toLowerCase())) {
        identified.add(entry);
      }
    }
    _matches = [...named, ...identified];
  }

  /// Whether the query is part of a room ID's localpart. Localparts are
  /// random, so queries shorter than four characters would match by chance.
  bool _identifies(String id) {
    if (_query.startsWith('!')) return id.startsWith(_query);
    if (_query.length < 4) return false;
    final server = id.indexOf(':');
    return (server < 0 ? id : id.substring(0, server)).contains(_query);
  }

  void _revealSelected(double extent) {
    if (!_scroll.hasClients || _matches.isEmpty) return;
    final view = _scroll.position;
    if (!view.hasContentDimensions) return;
    final top = _selected * extent;
    if (top < view.pixels) {
      _scroll.jumpTo(top);
    } else if (top + extent > view.pixels + view.viewportDimension) {
      _scroll.jumpTo(
        (top + extent - view.viewportDimension).clamp(
          0.0,
          view.maxScrollExtent,
        ),
      );
    }
  }

  (int?, double, double)? _lastHighlight;

  void _keepHighlightVisible(double extent, double height) {
    final geometry = (_highlight, extent, height);
    if (geometry == _lastHighlight) return;
    final hadHighlight = _lastHighlight?.$1 != null;
    _lastHighlight = geometry;
    if (_highlight == null && !hadHighlight) return;
    // Reordering and resizing change scroll bounds during layout. Leave
    // ordinary wheel/trackpad scrolling alone between keyboard moves.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && geometry == _lastHighlight) _revealSelected(extent);
    });
  }

  @override
  void didUpdateWidget(RoomSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.rooms == oldWidget.rooms) return;
    final previous = _highlight;
    final ref = previous == null ? null : _matches[previous].ref;
    _filter();
    if (ref != null) {
      final index = _matches.indexWhere((entry) => entry.ref == ref);
      _highlight = index < 0 ? null : index;
    }
  }

  @override
  void dispose() {
    _input.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final scaler = MediaQuery.textScalerOf(context);
    final extent =
        16 +
        scaler.scale(13) * 1.5 +
        (widget.showAccounts ? scaler.scale(12) * 1.5 : 0);
    final theme = BloatTheme.of(context);

    KeyEventResult navigate(FocusNode node, KeyEvent event) {
      if (_matches.isEmpty || !_input.value.composing.isCollapsed) {
        return KeyEventResult.ignored;
      }
      final key = event.logicalKey;
      int page() => _scroll.hasClients && _scroll.position.hasViewportDimension
          ? (_scroll.position.viewportDimension / extent).floor().clamp(
              1,
              _matches.length,
            )
          : 1;
      final step = switch (key) {
        LogicalKeyboardKey.pageDown => page(),
        LogicalKeyboardKey.pageUp => -page(),
        LogicalKeyboardKey.arrowDown => 1,
        LogicalKeyboardKey.arrowUp => -1,
        _ => 0,
      };
      if (step == 0 ||
          !SingleActivator(key).accepts(event, HardwareKeyboard.instance)) {
        return KeyEventResult.ignored;
      }
      setState(
        () => _highlight = (_selected + step).clamp(0, _matches.length - 1),
      );
      // At an endpoint the selection may already be on this row, while
      // the user has scrolled away from it.
      _lastHighlight = null;
      return KeyEventResult.handled;
    }

    return BloatDialog(
      content: SizedBox(
        width: 480,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Focus(
              canRequestFocus: false,
              onKeyEvent: navigate,
              child: BloatTextField(
                controller: _input,
                focusNode: _queryFocus,
                autofocus: true,
                placeholder: 'Go to a conversation…',
                leading: const Icon(CupertinoIcons.search),
                onChanged: (value) {
                  setState(() {
                    _query = value.trim().toLowerCase();
                    _highlight = null;
                    _filter();
                  });
                  if (_scroll.hasClients) _scroll.jumpTo(0);
                },
                onSubmitted: (_) {
                  if (_matches.isEmpty) {
                    _queryFocus.requestFocus();
                    return;
                  }
                  Navigator.pop(context, _matches[_selected]);
                },
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: _matches.isEmpty
                  ? Center(
                      child: Text(
                        _query.isEmpty
                            ? 'No conversations yet'
                            : 'No matching conversations',
                        style: theme.text.small,
                      ),
                    )
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        _keepHighlightVisible(extent, constraints.maxHeight);
                        return ListView.builder(
                          controller: _scroll,
                          itemExtent: extent,
                          itemCount: _matches.length,
                          itemBuilder: (context, i) {
                            final entry = _matches[i];
                            return Semantics(
                              key: ValueKey(entry.ref),
                              selected: i == selected,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: i == selected
                                      ? theme.colors.selection
                                      : null,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: BloatListRow(
                                  leading: Icon(
                                    entry.room.encrypted
                                        ? CupertinoIcons.lock
                                        : CupertinoIcons.number,
                                    size: 19,
                                  ),
                                  title: Text(
                                    entry.room.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: widget.showAccounts
                                      ? Text(
                                          entry.account.userId,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        )
                                      : null,
                                  onTap: () => Navigator.pop(context, entry),
                                ),
                              ),
                            );
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
