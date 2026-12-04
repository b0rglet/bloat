import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/message_history_backend.dart';
import '../../core/models.dart';
import 'message_text.dart';

/// Whether [controller] can show the earlier versions of [message].
bool canShowEditHistory(ChatController controller, ChatMessage message) =>
    message.edited &&
    message.eventId != null &&
    controller.accountBackend is EditHistoryBackend;

/// Shows every version of [message], the original first.
Future<void> showEditHistory(
  BuildContext context, {
  required ChatController controller,
  required String roomId,
  required ChatMessage message,
}) async {
  if (controller.accountBackend case final EditHistoryBackend backend) {
    final eventId = message.eventId;
    if (eventId == null) return;
    await _show(
      context,
      controller,
      () => backend.editHistory(roomId, eventId),
    );
  }
}

Future<void> _show(
  BuildContext context,
  ChatController controller,
  Future<List<MessageVersion>> Function() load,
) async {
  final restore = controller.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      builder: (_) => EditHistoryDialog(load: load),
    );
  } finally {
    restore();
  }
}

class EditHistoryDialog extends StatefulWidget {
  const EditHistoryDialog({super.key, required this.load});

  final Future<List<MessageVersion>> Function() load;

  @override
  State<EditHistoryDialog> createState() => _EditHistoryDialogState();
}

class _EditHistoryDialogState extends State<EditHistoryDialog> {
  final _scroll = ScrollController();
  List<MessageVersion>? _versions;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _versions = null;
      _error = null;
    });
    try {
      final versions = await widget.load();
      if (mounted) setState(() => _versions = versions);
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _error = error is ChatFailure
            ? error.message
            : 'Could not load the edit history.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final versions = _versions;
    final Widget body;
    if (_error case final error?) {
      body = Text(error, style: TextStyle(color: theme.colors.error));
    } else if (versions == null) {
      body = const Center(child: BloatActivityIndicator());
    } else if (versions.isEmpty) {
      body = const Text('No earlier versions of this message are available.');
    } else {
      body = CupertinoScrollbar(
        controller: _scroll,
        thumbVisibility: true,
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: ListView.separated(
            key: const ValueKey('edit-history-versions'),
            controller: _scroll,
            shrinkWrap: true,
            padding: const EdgeInsets.only(right: 12),
            itemCount: versions.length,
            separatorBuilder: (_, _) => const SizedBox(height: 14),
            itemBuilder: (context, index) {
              final version = versions[index];
              final label = index == 0
                  ? 'Original'
                  : index == versions.length - 1
                  ? 'Current'
                  : 'Edit $index';
              return Column(
                key: ValueKey('edit-history-version-$index'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$label · ${bloatTimestamp(context, version.timestamp)}',
                    style: theme.text.small.copyWith(
                      color: theme.colors.secondaryText,
                    ),
                  ),
                  const SizedBox(height: 2),
                  MessageText(
                    body: version.body,
                    formattedBody: version.formattedBody,
                    style: TextStyle(
                      fontSize: theme.chat.fontSize,
                      height: 1.5,
                      color: theme.colors.text,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      );
    }
    return BloatDialog(
      title: const Text('Edit history'),
      content: SizedBox(
        width: 460,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .6,
          ),
          child: body,
        ),
      ),
      actions: [
        if (_error != null)
          BloatTextButton(onPressed: _load, child: const Text('Retry')),
        BloatButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
