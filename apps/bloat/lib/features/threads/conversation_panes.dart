import 'package:flutter/gestures.dart'
    show DragStartBehavior, PointerDeviceKind;

import '../../app/native_widgets.dart';
import '../../app/chrome.dart';
import '../../core/chat_controller.dart';
import '../rooms/invitation_view.dart';
import '../timeline/conversation_view.dart';
import '../timeline/timeline_layout.dart';
import 'conversation_inspector.dart';
import 'mobile_thread_header.dart';

/// Both SDK timelines stay subscribed. Only painted panes report read exposure.
class ConversationPanes extends StatefulWidget {
  static const compactWidth = 780.0;

  const ConversationPanes({
    super.key,
    required this.controller,
    required this.layout,
    this.roomComposerFocus,
    this.onSearch,
    this.showRoomHeader = true,
    this.mobileHeader,
    this.expandInspector = false,
  });
  final ChatController controller;
  final TimelineLayout layout;
  final Listenable? roomComposerFocus;
  final VoidCallback? onSearch;
  final Widget? mobileHeader;
  final bool showRoomHeader, expandInspector;
  @override
  State<ConversationPanes> createState() => _ConversationPanesState();
}

class _ConversationPanesState extends State<ConversationPanes> {
  // Geometry belongs to the shell across account switches. The content leaves
  // below are keyed by their controller so account-owned input is recreated.
  final _threadLayout = TimelineLayout()..resizeUsernameColumn(84);
  double _threadWidth = 400;

  @override
  void didUpdateWidget(ConversationPanes oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.inspectorCoversMain = false;
    }
  }

  @override
  void dispose() {
    widget.controller.inspectorCoversMain = false;
    _threadLayout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.controller.threadSidebarOpen,
    builder: (context, open, _) => LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            widget.expandInspector ||
            constraints.maxWidth < ConversationPanes.compactWidth;
        widget.controller.inspectorCoversMain = open && compact;
        const minWidth = 340.0;
        final maxWidth = constraints.maxWidth - 365;
        final width = compact
            ? constraints.maxWidth
            : _threadWidth.clamp(minWidth, maxWidth);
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
                            ? ColoredBox(
                                color: BloatTheme.of(context).colors.background,
                                child: Padding(
                                  padding: EdgeInsets.only(
                                    bottom:
                                        MobileThreadNavigation.maybeOf(context)
                                            ?.bottomInset ??
                                        0,
                                  ),
                                  child: InvitationView(
                                    key: ValueKey((
                                      widget.controller,
                                      invite.id,
                                    )),
                                    controller: widget.controller,
                                    invitation: invite,
                                  ),
                                ),
                              )
                            : ConversationView(
                                key: ValueKey((
                                  widget.controller,
                                  state.room?.id,
                                )),
                                controller: widget.controller,
                                state: state,
                                layout: widget.layout,
                                composerFocus: widget.roomComposerFocus,
                                visible: !open || !compact,
                                showHeader: widget.showRoomHeader,
                                onSearch: widget.onSearch,
                                mobileHeader: widget.mobileHeader,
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
                  color: BloatChromeScope.isMacOSOf(context)
                      ? CupertinoColors.transparent
                      : BloatTheme.of(context).colors.surface,
                  child: ConversationInspector(
                    key: ValueKey((
                      widget.controller,
                      widget.controller.selection.value?.id,
                    )),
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
                    dragStartBehavior: DragStartBehavior.down,
                    onHorizontalDragStart: (_) => _threadWidth = width,
                    onHorizontalDragUpdate: (event) => setState(() {
                      _threadWidth = (_threadWidth - event.delta.dx).clamp(
                        minWidth,
                        maxWidth,
                      );
                    }),
                    child: Center(
                      child: SizedBox(
                        width: 1,
                        child: ColoredBox(
                          key: const ValueKey('inspector-divider-line'),
                          color: BloatChromeScope.isMacOSOf(context)
                              ? Color.alphaBlend(
                                  BloatTheme.of(context).colors.border
                                      .withValues(alpha: .55),
                                  BloatTheme.of(context).colors.surface,
                                )
                              : BloatTheme.of(context).colors.border,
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
