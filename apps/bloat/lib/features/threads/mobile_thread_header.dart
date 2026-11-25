import 'dart:async';

import '../../app/mobile_side_navigation.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/thread_backend.dart';
import '../../core/maintenance_backend.dart';
import '../search/mobile_search_button.dart';

String mobileThreadBackLabel(ChatController controller) =>
    controller.threadSidebarPage.value == ThreadSidebarPage.overview
    ? 'Back to room'
    : 'All threads';

void mobileThreadBack(ChatController controller) {
  FocusManager.instance.primaryFocus?.unfocus();
  if (controller.threadSidebarPage.value == ThreadSidebarPage.overview) {
    unawaited(controller.closeThread());
  } else {
    controller.showThreads();
  }
}

void openMobileRoomDetails(ChatController controller) {
  FocusManager.instance.primaryFocus?.unfocus();
  controller.showInspector(ConversationInspectorPage.details);
}

String mobileRoomInfoBackLabel(ChatController controller) {
  if (controller.inspectorPage.value != ConversationInspectorPage.details) {
    return 'Back to room details';
  }
  return switch (controller.roomInfoOrigin) {
    ThreadSidebarPage.thread => 'Back to thread',
    ThreadSidebarPage.overview => 'Back to threads',
    null => 'Back to room',
  };
}

class MobileRoomInfoHeader extends StatelessWidget {
  const MobileRoomInfoHeader({
    super.key,
    required this.title,
    required this.controller,
    required this.backInRail,
  });
  final String title;
  final ChatController controller;
  final bool backInRail;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(
      backInRail ? 18 : 8,
      backInRail ? 15 : 5,
      12,
      8,
    ),
    child: Row(
      children: [
        if (!backInRail) ...[
          MobileToolbarButton(
            icon: CupertinoIcons.chevron_back,
            label: mobileRoomInfoBackLabel(controller),
            onPressed: controller.inspectorBusy.value
                ? null
                : controller.backFromRoomInfo,
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Semantics(
            header: true,
            child: Text(title, style: BloatTheme.of(context).text.heading),
          ),
        ),
      ],
    ),
  );
}

/// The shell allocates the buttons; the visible thread owns the actions.
class MobileThreadNavigation extends InheritedWidget {
  const MobileThreadNavigation({
    super.key,
    required this.headerKey,
    required this.bottomInset,
    required this.backInRail,
    required this.moreInRail,
    required this.searchInRail,
    required super.child,
  });

  final GlobalKey<MobileThreadHeaderState> headerKey;
  final bool backInRail, moreInRail, searchInRail;
  final double bottomInset;

  static MobileThreadNavigation? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MobileThreadNavigation>();

  @override
  bool updateShouldNotify(MobileThreadNavigation oldWidget) =>
      bottomInset != oldWidget.bottomInset ||
      headerKey != oldWidget.headerKey ||
      backInRail != oldWidget.backInRail ||
      moreInRail != oldWidget.moreInRail ||
      searchInRail != oldWidget.searchInRail;
}

class MobileThreadHeader extends StatefulWidget {
  const MobileThreadHeader({
    required super.key,
    required this.controller,
    required this.title,
    required this.room,
    required this.onOptions,
  });

  final ChatController controller;
  final String title, room;
  final ValueChanged<BuildContext> onOptions;

  @override
  State<MobileThreadHeader> createState() => MobileThreadHeaderState();
}

class MobileThreadHeaderState extends State<MobileThreadHeader> {
  // Present in the thread's pane, including when invoked from the Duo rail.
  void showOptions() => widget.onOptions(context);

  @override
  Widget build(BuildContext context) {
    final nav = MobileThreadNavigation.maybeOf(context)!;
    final theme = BloatTheme.of(context);
    return MobileConversationHeader(
      back: nav.backInRail
          ? null
          : MobileToolbarButton(
              icon: CupertinoIcons.chevron_back,
              label: mobileThreadBackLabel(widget.controller),
              onPressed: () => mobileThreadBack(widget.controller),
            ),
      title: MobileGlassTitle(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Semantics(
            header: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text.title.copyWith(fontSize: 17),
                ),
                Text(
                  widget.room,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text.small.copyWith(fontSize: 13),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        if (!nav.searchInRail &&
            widget.controller.threadSidebarPage.value ==
                ThreadSidebarPage.thread &&
            widget.controller.backend is CachedSearchBackend)
          if (widget.controller.threadTargetRoot.value case final root?)
            MobileSearchButton(controller: widget.controller, threadRoot: root),
        if (!nav.moreInRail)
          MobileToolbarButton(
            icon: CupertinoIcons.ellipsis,
            label: 'Thread options',
            onPressed: showOptions,
          ),
      ],
    );
  }
}
