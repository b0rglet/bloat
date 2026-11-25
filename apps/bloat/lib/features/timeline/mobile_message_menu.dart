import 'dart:math' as math;

import 'package:duo_ui/duo_ui.dart';
import 'package:glass/glass.dart';

import '../../app/mobile_layout.dart';
import '../../app/native_widgets.dart';
import '../../core/models.dart';

/// The row stays in the timeline. Only the controls and the dimming layer
/// animate, so attachments and rich message bodies keep their original state.
class MobileMessageMenu extends PopupRoute<String> {
  MobileMessageMenu({
    required this.rowBounds,
    required this.touch,
    required this.items,
    required this.message,
    required this.reactions,
    required this.reducedMotion,
    required this.barrierLabel,
  });

  final Rect? Function() rowBounds;
  final Offset touch;
  final List<BloatMenuItem<String>> items;
  final ChatMessage message;
  final List<String> reactions;
  final bool reducedMotion;
  @override
  final String barrierLabel;
  @override
  bool get barrierDismissible => true;
  @override
  Color? get barrierColor => null;
  @override
  Duration get transitionDuration =>
      reducedMotion ? Duration.zero : const Duration(milliseconds: 210);
  @override
  Duration get reverseTransitionDuration =>
      reducedMotion ? Duration.zero : const Duration(milliseconds: 145);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final media = MediaQuery.of(context);
    final layout = MobileLayout.resolve(
      media.size,
      media,
      DuoLayoutScope.of(context),
      detailOpen: true,
    );
    final row = rowBounds();
    if (row == null || row.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isCurrent) navigator?.pop();
      });
      return const SizedBox.shrink();
    }
    final pane = layout.detail?.overlaps(row) == true
        ? layout.detail!
        : layout.primary;
    final area = pane.deflate(6);
    if (area.isEmpty) return const SizedBox.shrink();
    final visible = row.intersect(pane);
    final target = visible.isEmpty
        ? Rect.fromCenter(center: touch, width: 1, height: 1)
        : visible;
    final curve = animation.drive(CurveTween(curve: Curves.easeOutCubic));
    Widget appear(Widget child) => FadeTransition(
      opacity: curve,
      child: ScaleTransition(
        scale: curve.drive(Tween(begin: .92, end: 1.0)),
        child: child,
      ),
    );
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: FadeTransition(
              opacity: curve,
              child: CustomPaint(painter: _MessageScrim(visible)),
            ),
          ),
        ),
        Positioned.fromRect(
          rect: area,
          child: CustomMultiChildLayout(
            delegate: _MessageMenuLayout(
              target.shift(-area.topLeft),
              touch.dx - area.left,
            ),
            children: [
              if (reactions.isNotEmpty)
                LayoutId(
                  id: _Slot.reactions,
                  child: appear(
                    _ReactionBar(
                      reactions: reactions,
                      selected: {
                        for (final r in message.reactions)
                          if (r.selected) r.key,
                      },
                    ),
                  ),
                ),
              if (items.isNotEmpty)
                LayoutId(
                  id: _Slot.actions,
                  child: appear(_ActionList(items: items)),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

enum _Slot { reactions, actions }

class _MessageMenuLayout extends MultiChildLayoutDelegate {
  _MessageMenuLayout(this.row, this.touchX);
  final Rect row;
  final double touchX;

  @override
  void performLayout(Size size) {
    const gap = 6.0;
    final hasReactions = hasChild(_Slot.reactions);
    final bar = hasReactions
        ? layoutChild(
            _Slot.reactions,
            BoxConstraints(
              maxWidth: size.width,
              maxHeight: math.min(56, size.height / 2),
            ),
          )
        : Size.zero;
    if (!hasChild(_Slot.actions)) {
      positionChild(
        _Slot.reactions,
        Offset(
          (touchX - bar.width / 2).clamp(0.0, size.width - bar.width),
          (row.top - gap - bar.height).clamp(0.0, size.height - bar.height),
        ),
      );
      return;
    }
    final list = layoutChild(
      _Slot.actions,
      BoxConstraints(
        maxWidth: math.min(244, size.width),
        maxHeight: math.max(
          0,
          size.height - bar.height - (hasReactions ? gap : 0),
        ),
      ),
    );
    final anchorX = (touchX - (hasReactions ? bar.width : list.width) / 2)
        .clamp(0.0, math.max(0, size.width - math.max(bar.width, list.width)))
        .toDouble();
    double fit(double y, double height) =>
        y.clamp(0.0, size.height - height).toDouble();
    var barTop = fit(row.top - gap - bar.height, bar.height);
    var listTop = fit(row.bottom + gap, list.height);
    // Keep the pressed message between the two controls whenever possible.
    // At either edge, stack the controls on the side with room.
    if (row.bottom + gap + list.height > size.height &&
        row.top > size.height - row.bottom) {
      listTop = fit(
        barTop - (hasReactions ? gap : 0) - list.height,
        list.height,
      );
      barTop = math.max(barTop, listTop + list.height + gap);
    } else if (hasReactions && listTop < barTop + bar.height + gap) {
      barTop = fit(listTop - bar.height - gap, bar.height);
      listTop = math.max(listTop, barTop + bar.height + gap);
    }
    if (hasReactions) {
      positionChild(_Slot.reactions, Offset(anchorX, fit(barTop, bar.height)));
    }
    positionChild(_Slot.actions, Offset(anchorX, fit(listTop, list.height)));
  }

  @override
  bool shouldRelayout(_MessageMenuLayout old) =>
      row != old.row || touchX != old.touchX;
}

class _MessageScrim extends CustomPainter {
  _MessageScrim(this.row);
  final Rect row;
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size);
    if (!row.isEmpty) {
      path.addRRect(RRect.fromRectAndRadius(row, const Radius.circular(12)));
    }
    canvas.drawPath(path, Paint()..color = const Color(0x48000000));
  }

  @override
  bool shouldRepaint(_MessageScrim old) => old.row != row;
}

class _ReactionBar extends StatelessWidget {
  const _ReactionBar({required this.reactions, required this.selected});
  final List<String> reactions;
  final Set<String> selected;

  @override
  Widget build(BuildContext context) {
    const names = {
      '👍': 'thumbs up',
      '❤️': 'heart',
      '😂': 'tears of joy',
      '🎉': 'party popper',
      '👀': 'eyes',
      '✅': 'check mark',
    };
    final colors = BloatTheme.of(context).colors;
    return GlassSurface(
      key: const ValueKey('message-reaction-bar'),
      material: GlassMaterial.clear,
      borderRadius: BorderRadius.circular(30),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
      child: SizedBox(
        width: 44.0 * (reactions.length + 1),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final emoji in reactions)
                      Semantics(
                        button: true,
                        selected: selected.contains(emoji),
                        label:
                            '${selected.contains(emoji) ? "Remove" : "React with"} ${names[emoji] ?? emoji}',
                        child: CupertinoButton(
                          key: ValueKey('quick-reaction-$emoji'),
                          minimumSize: const Size.square(44),
                          padding: EdgeInsets.zero,
                          borderRadius: BorderRadius.circular(22),
                          color: selected.contains(emoji)
                              ? colors.selection
                              : null,
                          onPressed: () =>
                              Navigator.pop(context, 'react:$emoji'),
                          child: ExcludeSemantics(
                            child: Text(
                              emoji,
                              style: const TextStyle(fontSize: 25),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            CupertinoButton(
              minimumSize: const Size.square(44),
              padding: EdgeInsets.zero,
              onPressed: () => Navigator.pop(context, 'custom'),
              child: Icon(
                CupertinoIcons.smiley,
                size: 26,
                color: colors.secondaryText,
                semanticLabel: 'Choose emoji',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionList extends StatefulWidget {
  const _ActionList({required this.items});
  final List<BloatMenuItem<String>> items;
  @override
  State<_ActionList> createState() => _ActionListState();
}

class _ActionListState extends State<_ActionList> {
  bool _more = false;
  static const primary = ['reply', 'thread', 'copy', 'select', 'edit', 'retry'];
  static IconData icon(String? action) => switch (action) {
    'copy' => CupertinoIcons.doc_on_doc,
    'select' => CupertinoIcons.selection_pin_in_out,
    'reply' => CupertinoIcons.arrowshape_turn_up_left,
    'thread' => CupertinoIcons.bubble_left_bubble_right,
    'edit' => CupertinoIcons.pencil,
    'forward' => CupertinoIcons.arrowshape_turn_up_right,
    'pins' => CupertinoIcons.pin,
    'member-safety' || 'verify-user' => CupertinoIcons.person,
    'security' => CupertinoIcons.lock,
    'report' => CupertinoIcons.flag,
    'redact' => CupertinoIcons.trash,
    'more' => CupertinoIcons.ellipsis_circle,
    'back' => CupertinoIcons.chevron_back,
    _ =>
      (action ?? '').startsWith('retry')
          ? CupertinoIcons.refresh
          : CupertinoIcons.info_circle,
  };
  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final extra = widget.items
        .where((entry) => !primary.contains(entry.value))
        .toList();
    final main = [
      for (final value in primary)
        ...widget.items.where((entry) => entry.value == value),
    ];
    Widget button(String? value, Widget label, VoidCallback? onPressed) {
      final color = value == 'redact'
          ? colors.error
          : onPressed == null
          ? colors.secondaryText
          : colors.text;
      return CupertinoButton(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
        minimumSize: const Size(0, 44),
        alignment: AlignmentDirectional.centerStart,
        onPressed: onPressed,
        child: Row(
          children: [
            Icon(icon(value), size: 19, color: color),
            const SizedBox(width: 12),
            Expanded(
              child: DefaultTextStyle(
                style: BloatTheme.of(context).text.body
                    .copyWith(fontSize: 16, color: color),
                child: label,
              ),
            ),
          ],
        ),
      );
    }

    return GlassSurface(
      key: const ValueKey('message-action-menu'),
      borderRadius: BorderRadius.circular(23),
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_more)
              button(
                'back',
                const Text('Back'),
                () => setState(() => _more = false),
              ),
            for (final entry in _more || main.isEmpty ? extra : main)
              button(
                entry.value,
                entry.child,
                entry.enabled && entry.value != null
                    ? () => Navigator.pop(context, entry.value)
                    : null,
              ),
            if (!_more && main.isNotEmpty && extra.isNotEmpty)
              button(
                'more',
                const Text('More…'),
                () => setState(() => _more = true),
              ),
          ],
        ),
      ),
    );
  }
}
