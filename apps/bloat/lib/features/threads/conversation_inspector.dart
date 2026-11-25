import 'dart:async';

import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/media_backend.dart';
import '../../core/media_history.dart';
import '../media/media_history_view.dart';
import '../account/user_verification.dart';
import '../../core/room_directory_backend.dart';
import '../../core/thread_backend.dart';
import '../rooms/room_dialogs.dart';
import '../rooms/room_directory_dialog.dart';
import '../timeline/timeline_layout.dart';
import 'conversation_sidebar.dart';
import 'thread_sidebar.dart';
import 'mobile_thread_header.dart';

/// One inspector host. Visited pages retain forms, selection and scroll state.
class ConversationInspector extends StatefulWidget {
  const ConversationInspector({
    super.key,
    required this.controller,
    required this.layout,
  });
  final ChatController controller;
  final TimelineLayout layout;
  @override
  State<ConversationInspector> createState() => _ConversationInspectorState();
}

class _ConversationInspectorState extends State<ConversationInspector> {
  final _visited = <ConversationInspectorPage>{};
  String? _room;
  MediaHistoryController? _media;
  @override
  void dispose() {
    _media?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.controller.inspectorPage,
      widget.controller.inspectorBusy,
      widget.controller.selection,
    ]),
    builder: (context, _) {
      final controller = widget.controller,
          page = controller.inspectorPage.value;
      final room = controller.selection.value;
      final mobile = MobileThreadNavigation.maybeOf(context);
      if (room == null) return const SizedBox.shrink();
      if (_room != room.id) {
        _media?.dispose();
        _media = null;
        _visited.clear();
        _room = room.id;
      }
      _visited.add(page);
      if (page == ConversationInspectorPage.media &&
          controller.backend is MediaHistoryBackend) {
        _media ??= MediaHistoryController(
          controller.backend as MediaHistoryBackend,
          room.id,
        );
      }
      return Column(
        children: [
          Expanded(
            child: IndexedStack(
              index: page.index,
              children: [
                for (final section in ConversationInspectorPage.values)
                  if (!_visited.contains(section) ||
                      section == ConversationInspectorPage.media &&
                          page != section)
                    const SizedBox.shrink()
                  else
                    TickerMode(
                      key: ValueKey((room.id, section)),
                      enabled: section == page,
                      child: ExcludeFocus(
                        excluding: section != page,
                        child: section == ConversationInspectorPage.threads
                            ? ThreadSidebar(
                                controller: controller,
                                layout: widget.layout,
                                visible:
                                    page == ConversationInspectorPage.threads,
                              )
                            : ConversationSidebar(
                                title: _sectionTitle(section),
                                mobileHeader: mobile == null
                                    ? null
                                    : MobileRoomInfoHeader(
                                        title: _sectionTitle(section),
                                        controller: controller,
                                        backInRail: mobile.backInRail,
                                      ),
                                subtitle: room.name,
                                leading:
                                    section == ConversationInspectorPage.details
                                    ? null
                                    : BloatIconButton(
                                        tooltip: 'Back to room details',
                                        onPressed:
                                            controller.inspectorBusy.value
                                            ? null
                                            : () => controller.showInspector(
                                                ConversationInspectorPage
                                                    .details,
                                              ),
                                        icon: const Icon(
                                          CupertinoIcons.chevron_left,
                                          size: 17,
                                        ),
                                      ),
                                actions: [
                                  BloatIconButton(
                                    tooltip: 'Close sidebar',
                                    onPressed: controller.inspectorBusy.value
                                        ? null
                                        : () => unawaited(
                                            controller.closeThread(),
                                          ),
                                    icon: const Icon(
                                      CupertinoIcons.xmark,
                                      size: 17,
                                    ),
                                  ),
                                ],
                                child: switch (section) {
                                  ConversationInspectorPage.details =>
                                    RoomDetailsDialog(
                                      controller: controller,
                                      room: room,
                                      embedded: true,
                                      mobile: mobile != null,
                                      onBeginOperation: () => controller
                                          .beginInspectorOperation(room.id),
                                      onThreads: controller.canUseThreadSidebar
                                          ? controller.showThreads
                                          : null,
                                      onMembers: () => controller.showInspector(
                                        ConversationInspectorPage.members,
                                      ),
                                      onMedia: () => controller.showInspector(
                                        ConversationInspectorPage.media,
                                      ),
                                    ),
                                  ConversationInspectorPage.members =>
                                    controller.backend is RoomDirectoryBackend
                                        ? RoomDirectoryDialog(
                                            controller: controller,
                                            backend:
                                                controller.backend
                                                    as RoomDirectoryBackend,
                                            room: room,
                                            embedded: true,
                                            onBeginOperation: () => controller
                                                .beginInspectorOperation(
                                                  room.id,
                                                ),
                                          )
                                        : const Center(
                                            child: Text(
                                              'Member information is unavailable.',
                                            ),
                                          ),
                                  _ =>
                                    controller.backend is MediaHistoryBackend
                                        ? MediaHistoryView(
                                            controller: controller,
                                            room: room,
                                            history: _media,
                                          )
                                        : _SharedMedia(
                                            controller: controller,
                                            room: room,
                                          ),
                                },
                              ),
                      ),
                    ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

String _sectionTitle(ConversationInspectorPage section) => switch (section) {
  ConversationInspectorPage.details => 'Room details',
  ConversationInspectorPage.members => 'People and settings',
  ConversationInspectorPage.media => 'Shared media',
  ConversationInspectorPage.threads => 'Threads',
};

class _SharedMedia extends StatelessWidget {
  const _SharedMedia({required this.controller, required this.room});
  final ChatController controller;
  final ChatRoom room;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      controller.timeline,
      controller.threadPanel,
      if (controller.threadPanel.value != null)
        controller.threadPanel.value!.timeline,
    ]),
    builder: (context, _) {
      final entries = <String, (ChatController, ChatMessage)>{};
      for (final pane in [
        controller,
        if (controller.threadPanel.value != null) controller.threadPanel.value!,
      ]) {
        if (pane.timeline.value.room?.id != room.id) continue;
        for (final message in pane.timeline.value.messages) {
          if (message.attachment != null) {
            entries.putIfAbsent(
              message.eventId ?? message.id,
              () => (pane, message),
            );
          }
        }
      }
      final items = entries.values.toList().reversed.toList();
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              'Files and images in loaded conversation and thread history.',
              style: TextStyle(
                fontSize: 12,
                color: BloatTheme.of(context).colors.secondaryText,
              ),
            ),
          ),
          Expanded(
            child: items.isEmpty
                ? const MediaHistoryEmpty(
                    title: 'No media in loaded history.',
                    detail:
                        'Files and images from this conversation appear here.',
                  )
                : ListView.builder(
                    key: PageStorageKey((
                      'shared-media',
                      controller.backend.userId,
                      room.id,
                    )),
                    itemCount: items.length,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    itemBuilder: (context, index) {
                      final (pane, message) = items[index];
                      return MediaHistoryTile(
                        onShowSecurityDetails: () => showMessageSecurityDetails(
                          context,
                          authenticity: message.authenticity,
                          senderId: message.senderId,
                          backend: pane.accountBackend,
                          controller: pane,
                        ),
                        key: ValueKey(message.eventId ?? message.id),
                        message: message,
                        load: pane.backend is MediaBackend
                            ? () => downloadMessageAttachment(
                                pane.backend as MediaBackend,
                                room.id,
                                message,
                              )
                            : null,
                        onShowMessage: message.eventId == null
                            ? null
                            : () => unawaited(
                                controller.showMessageInConversation(
                                  room,
                                  message.eventId!,
                                ),
                              ),
                      );
                    },
                  ),
          ),
        ],
      );
    },
  );
}
