import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;

import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../rooms/invitation_view.dart';
import '../timeline/conversation_view.dart';
import '../timeline/timeline_layout.dart';
import 'conversation_inspector.dart';

/// Both SDK timelines stay subscribed. Only painted panes report read exposure.
class ConversationPanes extends StatefulWidget {
  const ConversationPanes({
    super.key,
    required this.controller,
    required this.layout,
  });
  final ChatController controller;
  final TimelineLayout layout;
  @override
  State<ConversationPanes> createState() => _ConversationPanesState();
}

class _ConversationPanesState extends State<ConversationPanes> {
  final _threadLayout = TimelineLayout()..resizeUsernameColumn(84);
  double _threadWidth = 400;
  @override
  void dispose() {
    _threadLayout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.controller.threadSidebarOpen,
    builder: (context, open, _) => LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 780;
        widget.controller.inspectorCoversMain = open && compact;
        final width = compact
            ? constraints.maxWidth
            : _threadWidth
                  .clamp(340.0, math.min(580.0, constraints.maxWidth - 365))
                  .toDouble();
        return Stack(
          fit: StackFit.expand,
          children: [
            Padding(
              padding: EdgeInsets.only(right: open && !compact ? width : 0),
              child: TickerMode(
                enabled: !open || !compact,
                child: ExcludeFocus(
                  excluding: open && compact,
                  child: Offstage(
                    offstage: open && compact,
                    child: ListenableBuilder(
                      listenable: Listenable.merge([
                        widget.controller.timeline,
                        widget.controller.invitation,
                      ]),
                      builder: (context, _) {
                        final invite = widget.controller.invitation.value;
                        final state = widget.controller.timeline.value;
                        return invite != null
                            ? InvitationView(
                                controller: widget.controller,
                                invitation: invite,
                              )
                            : ConversationView(
                                key: ValueKey(state.room?.id),
                                controller: widget.controller,
                                state: state,
                                layout: widget.layout,
                                visible: !open || !compact,
                              );
                      },
                    ),
                  ),
                ),
              ),
            ),
            if (open)
              Positioned(
                top: 0,
                bottom: 0,
                right: 0,
                width: width,
                child: ColoredBox(
                  key: const ValueKey('thread-panel'),
                  color: BloatTheme.of(context).colors.surface,
                  child: ConversationInspector(
                    key: ValueKey(widget.controller.selection.value?.id),
                    controller: widget.controller,
                    layout: _threadLayout,
                  ),
                ),
              ),
            if (open && !compact)
              Positioned(
                top: 0,
                bottom: 0,
                right: width - 3,
                width: 6,
                child: MouseRegion(
                  cursor: SystemMouseCursors.resizeColumn,
                  opaque: false,
                  hitTestBehavior: HitTestBehavior.translucent,
                  child: GestureDetector(
                    key: const ValueKey('thread-panel-resize'),
                    supportedDevices: const {
                      PointerDeviceKind.mouse,
                      PointerDeviceKind.touch,
                      PointerDeviceKind.stylus,
                    },
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragUpdate: (event) => setState(() {
                      _threadWidth = (width - event.delta.dx).clamp(
                        340,
                        math.min(580.0, constraints.maxWidth - 365),
                      );
                    }),
                    child: Center(
                      child: SizedBox(
                        width: 1,
                        child: ColoredBox(
                          key: const ValueKey('inspector-divider-line'),
                          color: BloatTheme.of(context).colors.border,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}
