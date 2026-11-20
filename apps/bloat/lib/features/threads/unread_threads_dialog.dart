import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/account_navigation.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';
import 'thread_name_widgets.dart';

typedef UnreadThreadTarget = ({AccountRoomEntry entry, String root});

class UnreadThreadsDialog extends StatelessWidget {
  const UnreadThreadsDialog({
    super.key,
    required this.navigation,
    required this.fallback,
    this.scope,
  });

  final AccountNavigation? navigation;
  final AccountView fallback;
  final AccountRoomRef? scope;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: navigation ?? fallback.controller!.rooms,
    builder: (context, _) {
      final rooms =
          navigation?.allRooms ??
          [
            for (final room in fallback.controller!.rooms.value)
              if (!room.isSpace) AccountRoomEntry(fallback, room),
          ];
      final rows =
          [
            for (final entry in rooms)
              if (scope == null || scope == entry.ref)
                for (final thread in entry.room.unreadThreads)
                  (entry: entry, thread: thread),
          ]..sort((a, b) {
            final mentions = (b.thread.mentions > 0 ? 1 : 0).compareTo(
              a.thread.mentions > 0 ? 1 : 0,
            );
            if (mentions != 0) return mentions;
            final room = a.entry.room.name.compareTo(b.entry.room.name);
            if (room != 0) return room;
            final account = a.entry.account.id.compareTo(b.entry.account.id);
            return account != 0
                ? account
                : a.thread.root.compareTo(b.thread.root);
          });
      return BloatDialog(
        title: const Text('Unread threads'),
        content: SizedBox(
          width: 470,
          child: rows.isEmpty
              ? const Text('You’re caught up.')
              : ListView.builder(
                  shrinkWrap: true,
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    return _ThreadRow(
                      key: ValueKey((
                        row.entry.account.controller,
                        row.entry.room.id,
                        row.thread.root,
                      )),
                      entry: row.entry,
                      thread: row.thread,
                      showAccount: navigation?.multiple == true,
                    );
                  },
                ),
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      );
    },
  );
}

class _ThreadRow extends StatefulWidget {
  const _ThreadRow({
    super.key,
    required this.entry,
    required this.thread,
    required this.showAccount,
  });
  final AccountRoomEntry entry;
  final UnreadThread thread;
  final bool showAccount;

  @override
  State<_ThreadRow> createState() => _ThreadRowState();
}

class _ThreadRowState extends State<_ThreadRow> {
  late final Future<String?>? _preview = _loadPreview();

  Future<String?>? _loadPreview() {
    final backend = widget.entry.account.controller!.accountBackend;
    return backend is ConversationToolsBackend
        ? (backend as ConversationToolsBackend).messagePreview(
            widget.entry.room.id,
            widget.thread.root,
          )
        : null;
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry, thread = widget.thread;
    final details = [
      entry.room.name,
      if (widget.showAccount) entry.account.userId,
      if (thread.unread > 0) '${thread.unread} unread',
      if (thread.mentions > 0)
        '${thread.mentions} ${thread.mentions == 1 ? 'mention' : 'mentions'}',
    ].join(' · ');
    return ThreadNameBuilder(
      names: entry.account.controller!.threadNames,
      roomId: entry.room.id,
      rootId: thread.root,
      builder: (context, name) => BloatListRow(
        title: name.name != null
            ? Text(name.name!, maxLines: 2, overflow: TextOverflow.ellipsis)
            : FutureBuilder<String?>(
                future: _preview,
                builder: (_, preview) => Text(
                  preview.data ??
                      (preview.connectionState == ConnectionState.waiting
                          ? 'Loading thread…'
                          : 'Thread ${thread.root}'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
        subtitle: Text(details),
        trailing: const Icon(CupertinoIcons.chevron_right, size: 14),
        onTap: () => Navigator.pop<UnreadThreadTarget>(context, (
          entry: entry,
          root: thread.root,
        )),
      ),
    );
  }
}
