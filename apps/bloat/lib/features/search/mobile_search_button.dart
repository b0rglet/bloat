import '../../app/mobile_side_navigation.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import 'cached_search_dialog.dart';

Future<void> showMobileConversationSearch(
  BuildContext pane,
  ChatController controller, {
  String? threadRoot,
}) => showCachedSearch(
  pane,
  controller,
  conversationOnly: true,
  threadRoot: threadRoot,
);

class MobileSearchButton extends StatelessWidget {
  const MobileSearchButton({
    super.key,
    required this.controller,
    this.threadRoot,
  });
  final ChatController controller;
  final String? threadRoot;

  @override
  Widget build(BuildContext context) => MobileToolbarButton(
    icon: CupertinoIcons.search,
    label: threadRoot == null ? 'Search room' : 'Search thread',
    onPressed: () => showMobileConversationSearch(
      context,
      controller,
      threadRoot: threadRoot,
    ),
  );
}
