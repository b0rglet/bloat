import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/maintenance_backend.dart';
import '../../core/models.dart';
import '../timeline/irc_message_row.dart';
import '../timeline/timeline_layout.dart';
import '../timeline/username_column_handle.dart';

class ArchivedMessageDialog extends StatefulWidget {
  const ArchivedMessageDialog({
    super.key,
    required this.archive,
    required this.match,
  });
  final ArchivedHistoryBackend archive;
  final CachedMessageMatch match;
  @override
  State<ArchivedMessageDialog> createState() => _ArchivedMessageDialogState();
}

class _ArchivedMessageDialogState extends State<ArchivedMessageDialog> {
  late Future<List<CachedMessageMatch>> _context = widget.archive.contextFor(
    widget.match,
  );
  final _center = GlobalKey();
  bool _highlight = true;
  final _layout = TimelineLayout();
  @override
  void dispose() {
    _layout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final match = widget.match;
    final theme = BloatTheme.of(context);
    return BloatDialog(
      title: Text(
        match.threadRoot == null
            ? match.roomName
            : 'Thread in ${match.roomName}',
      ),
      content: SizedBox(
        width: 610,
        height: 410,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              [
                widget.archive.userId,
                widget.archive.deviceId,
                if (match.timestampKnown) bloatDate(match.timestamp),
                'Read-only archive',
              ].join(' · '),
              style: theme.text.small,
            ),
            const SizedBox(height: 8),
            Expanded(
              child: FutureBuilder<List<CachedMessageMatch>>(
                future: _context,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: BloatActivityIndicator());
                  }
                  final messages =
                      snapshot.data ?? const <CachedMessageMatch>[];
                  final selected = messages.indexWhere(
                    (m) => m.eventId == match.eventId,
                  );
                  if (selected < 0) {
                    final error = snapshot.error;
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            error is ChatFailure ? error.message : 'This message could not be opened from local history.',
                          ),
                          BloatTextButton(
                            onPressed: () => setState(
                              () => _context = widget.archive.contextFor(match),
                            ),
                            child: const Text('Retry'),
                          ),
                        ],
                      ),
                    );
                  }
                  return LayoutBuilder(
                    builder: (context, constraints) => ListenableBuilder(
                      listenable: _layout,
                      builder: (context, _) {
                        final width = constraints.maxWidth;
                        final timestamps = TimestampLayout.forViewport(
                          context,
                          width,
                          usernameWidth: _layout.usernameWidth,
                          timestamps: messages
                              .where((m) => m.timestampKnown)
                              .map((m) => m.timestamp),
                        );
                        final names = _layout.widthForViewport(
                          width,
                          timestampWidth: timestamps.width,
                        );
                        Widget row(int i) {
                          final item = messages[i];
                          return Semantics(
                            selected: i == selected && _highlight,
                            child: MessageRow(
                              message: ChatMessage(
                                id: item.eventId,
                                eventId: item.eventId,
                                threadRootId: item.threadRoot,
                                senderId: item.senderId,
                                senderName: item.senderId,
                                isOwn: item.senderId == widget.archive.userId,
                                body: item.body,
                                timestamp: item.timestamp,
                                timestampKnown: item.timestampKnown,
                                authenticity: item.authenticity,
                              ),
                              timestampLayout: timestamps,
                              usernameColumnWidth: names,
                              onDismissSearchResult: i == selected && _highlight
                                  ? () => setState(() => _highlight = false)
                                  : null,
                            ),
                          );
                        }

                        return Stack(
                          children: [
                            CustomScrollView(
                              center: _center,
                              anchor: .4,
                              slivers: [
                                SliverList(
                                  delegate: SliverChildBuilderDelegate(
                                    (_, i) => row(selected - i - 1),
                                    childCount: selected,
                                  ),
                                ),
                                SliverList(
                                  key: _center,
                                  delegate: SliverChildBuilderDelegate(
                                    (_, i) => row(selected + i),
                                    childCount: messages.length - selected,
                                  ),
                                ),
                              ],
                            ),
                            if (!timestamps.aboveMessage)
                              Positioned(
                                top: 0,
                                bottom: 0,
                                left:
                                    TimelineLayout.horizontalPadding +
                                    timestamps.width +
                                    names,
                                width: TimelineLayout.separatorWidth,
                                child: UsernameColumnHandle(
                                  width: names,
                                  maxWidth: _layout.maxWidthForViewport(
                                    width,
                                    timestampWidth: timestamps.width,
                                  ),
                                  onResize: _layout.resizeUsernameColumn,
                                  onReset: _layout.resetUsernameColumn,
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        BloatButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
