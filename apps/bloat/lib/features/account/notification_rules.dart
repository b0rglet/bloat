import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';

class NotificationRulesDialog extends StatefulWidget {
  const NotificationRulesDialog({super.key, required this.backend});
  final ConversationToolsBackend backend;
  @override
  State<NotificationRulesDialog> createState() => _RulesState();
}

class _RulesState extends State<NotificationRulesDialog> {
  List<bool> defaults = const [];
  List<String>? words;
  final input = TextEditingController();
  String? loadError, changeError;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> _run([Future<void> Function()? change]) async {
    if (busy) return;
    setState(() {
      busy = true;
      changeError = null;
      if (change == null) {
        loadError = null;
        defaults = const [];
        words = null;
      }
    });
    try {
      if (change != null) {
        await change();
        return;
      }
      // Either endpoint can fail independently. Keep the available controls
      // usable and offer a reload for the other section.
      final backend = widget.backend;
      await Future.wait([
        () async {
          final loaded = await backend.notificationDefaults();
          if (loaded.length != 4) {
            throw const ChatFailure('Incomplete notification settings.');
          }
          if (mounted) defaults = loaded;
        }(),
        () async {
          final keywords = await backend.notificationKeywords();
          if (mounted) words = [...keywords]..sort();
        }(),
      ]);
    } catch (e) {
      if (mounted) {
        final message = e is ChatFailure
            ? e.message
            : 'Could not update notification rules. Try again.';
        if (change == null) {
          loadError = message;
        } else {
          changeError = message;
        }
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Account notification rules'),
    content: SizedBox(
      width: 430,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Notify for all messages in these conversations. Turn off for mentions and keywords only.',
            ),
            for (final (i, v) in defaults.indexed)
              BloatSwitchTile(
                dense: true,
                title: Text(
                  const [
                    'Unencrypted group rooms',
                    'Unencrypted two-person rooms',
                    'Encrypted group rooms',
                    'Encrypted two-person rooms',
                  ][i],
                ),
                value: v,
                onChanged: busy
                    ? null
                    : (all) => _run(() async {
                        await widget.backend.setNotificationDefault(
                          i >= 2,
                          i.isOdd,
                          all,
                        );
                        if (mounted) defaults = [...defaults]..[i] = all;
                      }),
              ),
            const SizedBox(height: 12),
            BloatTextField(
              controller: input,
              label: 'Personal notification keyword',
              onChanged: (_) => setState(() {}),
            ),
            BloatTextButton(
              onPressed:
                  busy ||
                      words == null ||
                      words!.contains(input.text.trim()) ||
                      input.text.trim().isEmpty
                  ? null
                  : () => _run(() async {
                      final word = input.text.trim();
                      await widget.backend.changeNotificationKeyword(
                        word,
                        true,
                      );
                      if (mounted) {
                        words = {...?words, word}.toList()..sort();
                        if (input.text.trim() == word) input.clear();
                      }
                    }),
              child: const Text('Add keyword'),
            ),
            for (final word in words ?? const <String>[])
              Row(
                children: [
                  Expanded(child: Text(word)),
                  BloatIconButton(
                    tooltip: 'Remove $word',
                    icon: const Icon(CupertinoIcons.minus_circle),
                    onPressed: busy
                        ? null
                        : () => _run(() async {
                            await widget.backend.changeNotificationKeyword(
                              word,
                              false,
                            );
                            if (mounted) words = [...?words]..remove(word);
                          }),
                  ),
                ],
              ),
            if (busy) const CupertinoActivityIndicator(),
            if (changeError != null) Text(changeError!),
            if (loadError != null) Text(loadError!),
            if (loadError != null || changeError != null)
              BloatTextButton(
                onPressed: busy ? null : _run,
                child: const Text('Reload'),
              ),
          ],
        ),
      ),
    ),
    actions: [
      BloatButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
