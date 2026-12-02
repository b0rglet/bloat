import 'dart:async';
import 'dart:math' as math;

import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/member_directory.dart';
import '../../core/read_state.dart';
import '../../core/thread_backend.dart';
import '../../app/mobile_sheet.dart';
import '../../core/thread_names.dart';
import '../../core/thread_overview.dart';
import '../timeline/conversation_view.dart';
import '../rooms/message_link_dialog.dart';
import '../timeline/message_text.dart';
import '../timeline/cached_conversation_view.dart';
import '../account/user_verification.dart';
import '../timeline/timeline_layout.dart';
import 'conversation_sidebar.dart';
import 'mobile_thread_header.dart';
import 'thread_name_widgets.dart';

class ThreadSidebar extends StatefulWidget {
  const ThreadSidebar({
    super.key,
    required this.controller,
    required this.layout,
    this.visible = true,
  });
  final ChatController controller;
  final TimelineLayout layout;
  final bool visible;
  @override
  State<ThreadSidebar> createState() => _ThreadSidebarState();
}

class _ThreadSidebarState extends State<ThreadSidebar> {
  late final ThreadOverviewController _overview;
  @override
  void initState() {
    super.initState();
    _overview = ThreadOverviewController(widget.controller);
    widget.controller.threadSidebarPage.addListener(_pageChanged);
    widget.controller.threadSidebarOpen.addListener(_pageChanged);
    _pageChanged();
  }

  void _pageChanged() => _overview.setVisible(
    widget.visible &&
        widget.controller.threadSidebarOpen.value &&
        widget.controller.threadSidebarPage.value == ThreadSidebarPage.overview,
  );
  @override
  void didUpdateWidget(ThreadSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) _pageChanged();
  }

  @override
  void dispose() {
    widget.controller.threadSidebarPage.removeListener(_pageChanged);
    widget.controller.threadSidebarOpen.removeListener(_pageChanged);
    _overview.dispose();
    super.dispose();
  }

  String? _renameAction(ThreadName name, String? room, String? root) {
    if (!widget.controller.threadNames.enabled ||
        room == null ||
        root == null) {
      return null;
    }
    if (name.pendingName != null) {
      return name.sendFailed
          ? 'Thread name failed to send'
          : 'Thread name queued';
    }
    if (name.error != null) return 'Reload thread name';
    return name.canRename ? 'Name thread' : null;
  }

  Future<void> _showOptions(BuildContext anchor, ThreadName name) async {
    final controller = widget.controller;
    final room = controller.selection.value;
    if (room == null) return;
    final page = controller.threadSidebarPage.value;
    final root = controller.threadTargetRoot.value;
    final overview = page == ThreadSidebarPage.overview;
    final rename = _renameAction(name, room.id, root);
    final restore = controller.obscureConversation();
    final action = await showBloatActionSheet<VoidCallback>(
      context: anchor,
      builder: (sheet) {
        Widget option(
          String label,
          IconData icon,
          VoidCallback run, {
          bool? selected,
        }) => MobileSheetAction(
          label,
          icon: icon,
          selected: selected,
          onPressed: () => Navigator.pop(sheet, run),
        );
        return MobileChoiceSheet(
          title: overview ? 'Threads in ${room.name}' : 'Thread options',
          actions: [
            if (overview) ...[
              for (final sort in ThreadSort.values)
                option(
                  'Sort by ${sort.label.toLowerCase()}',
                  sort == ThreadSort.creationDate
                      ? CupertinoIcons.calendar
                      : CupertinoIcons.clock,
                  () => unawaited(_overview.setSort(sort)),
                  selected: sort == _overview.sort,
                ),
              if (!_overview.loading)
                option(
                  'Refresh threads',
                  CupertinoIcons.refresh,
                  () => unawaited(_overview.refresh()),
                ),
            ] else ...[
              if (rename != null && root != null)
                option(
                  rename,
                  CupertinoIcons.pencil,
                  () => unawaited(
                    showThreadNameDialog(context, controller, room.id, root),
                  ),
                ),
              if (root != null)
                option(
                  'Show original in conversation',
                  CupertinoIcons.chat_bubble,
                  () => unawaited(
                    controller.showMessageInConversation(room, root),
                  ),
                ),
              option(
                'Back to room',
                CupertinoIcons.chevron_back,
                () => unawaited(controller.closeThread()),
              ),
            ],
            option(
              'Room details',
              CupertinoIcons.info_circle,
              () => controller.showInspector(ConversationInspectorPage.details),
            ),
          ],
        );
      },
    ).whenComplete(restore);
    if (!mounted ||
        !widget.visible ||
        !controller.threadSidebarOpen.value ||
        controller.selection.value?.id != room.id ||
        controller.threadSidebarPage.value != page ||
        controller.threadTargetRoot.value != root) {
      return;
    }
    action?.call();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.controller.threadSidebarPage,
      widget.controller.threadPanel,
      widget.controller.threadTargetRoot,
      widget.controller.selection,
      widget.controller.threadWarning,
      if (widget.controller.threadPanel.value != null)
        widget.controller.threadPanel.value!.timeline,
      _overview,
    ]),
    builder: (context, _) {
      final controller = widget.controller;
      final isOverview =
          controller.threadSidebarPage.value == ThreadSidebarPage.overview;
      final pane = controller.threadPanel.value;
      final roomId = controller.selection.value?.id;
      final rootId = controller.threadTargetRoot.value;
      final mobile = MobileThreadNavigation.maybeOf(context);
      final sender = !isOverview && mobile != null && rootId != null
          ? pane?.timeline.value.messages
                .where((m) => m.eventId == rootId)
                .firstOrNull
                ?.senderName
          : null;
      return ThreadNameBuilder(
        names: controller.threadNames,
        roomId: roomId,
        rootId: rootId,
        active: widget.visible && !isOverview,
        builder: (context, name) {
          final header = mobile == null
              ? null
              : MobileThreadHeader(
                  key: mobile.headerKey,
                  controller: controller,
                  title: isOverview
                      ? 'Threads'
                      : name.name ??
                            (sender == null ? 'Thread' : 'Replies to $sender'),
                  room: controller.selection.value?.name ?? '',
                  onOptions: (anchor) => unawaited(_showOptions(anchor, name)),
                );
          final floating =
              header != null &&
              !isOverview &&
              pane != null &&
              pane.timeline.value.threadRootId == rootId;
          return ConversationSidebar(
            mobileHeader: header,
            floatingHeader: floating,
            title: isOverview ? 'Threads' : name.name ?? 'Thread',
            subtitle: controller.selection.value?.name ?? '',
            leading: isOverview
                ? BloatIconButton(
                    tooltip: 'Back to room details',
                    onPressed: controller.inspectorBusy.value
                        ? null
                        : () => controller.showInspector(
                            ConversationInspectorPage.details,
                          ),
                    icon: const Icon(CupertinoIcons.chevron_left, size: 17),
                  )
                : GlassTooltip(
                    message: 'All threads',
                    child: BloatTextButton.icon(
                      onPressed: controller.showThreads,
                      icon: const Icon(CupertinoIcons.chevron_left, size: 14),
                      label: const Text(
                        'All threads',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
            actions: [
              if ((!isOverview ? _renameAction(name, roomId, rootId) : null)
                  case final label?)
                BloatIconButton(
                  tooltip: label,
                  onPressed: () => unawaited(
                    showThreadNameDialog(context, controller, roomId!, rootId!),
                  ),
                  icon: Icon(
                    name.error != null || name.sendFailed
                        ? CupertinoIcons.exclamationmark_circle
                        : name.pendingName != null
                        ? CupertinoIcons.clock
                        : CupertinoIcons.pencil,
                    size: 17,
                  ),
                ),
              if (isOverview)
                BloatMenuButton<ThreadSort>(
                  key: const ValueKey('thread-sort'),
                  tooltip: 'Sort threads',
                  icon: const Icon(
                    CupertinoIcons.arrow_up_arrow_down,
                    size: 17,
                  ),
                  onSelected: (sort) => unawaited(_overview.setSort(sort)),
                  itemBuilder: (_) => [
                    for (final sort in ThreadSort.values)
                      BloatMenuItem(
                        value: sort,
                        searchLabel: sort.label,
                        child: Semantics(
                          selected: sort == _overview.sort,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 22,
                                child: sort == _overview.sort
                                    ? const Icon(
                                        CupertinoIcons.check_mark,
                                        size: 14,
                                      )
                                    : null,
                              ),
                              Text(sort.label),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              if (isOverview)
                BloatIconButton(
                  tooltip: 'Refresh threads',
                  onPressed: _overview.loading
                      ? null
                      : () => unawaited(_overview.refresh()),
                  icon: _overview.loading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: BloatActivityIndicator(),
                        )
                      : const Icon(CupertinoIcons.arrow_clockwise, size: 17),
                ),
              BloatIconButton(
                tooltip: 'Close sidebar',
                onPressed: () => unawaited(controller.closeThread()),
                icon: const Icon(CupertinoIcons.xmark, size: 17),
              ),
            ],
            child: IndexedStack(
              index: isOverview ? 0 : 1,
              children: [
                TickerMode(
                  enabled: isOverview,
                  child: ExcludeFocus(
                    excluding: !isOverview,
                    child: _ThreadOverview(
                      controller: controller,
                      overview: _overview,
                      onOpen: (entry) {
                        final room = controller.selection.value;
                        if (room != null) {
                          unawaited(
                            controller.openThread(room, entry.root.eventId),
                          );
                        }
                      },
                    ),
                  ),
                ),
                if (pane != null &&
                    pane.timeline.value.threadRootId ==
                        controller.threadTargetRoot.value)
                  TickerMode(
                    enabled: widget.visible && !isOverview,
                    child: ExcludeFocus(
                      excluding: isOverview,
                      child: ValueListenableBuilder<TimelineState>(
                        valueListenable: pane.timeline,
                        builder: (context, state, _) {
                          final root = state.messages
                              .where((m) => m.eventId == state.threadRootId)
                              .firstOrNull;
                          final replies = state.messages
                              .where((m) => m.eventId != state.threadRootId)
                              .toList(growable: false);
                          Widget? origin(bool show) => root == null
                              ? null
                              : _ThreadOrigin(
                                  key: ValueKey(root.eventId),
                                  message: root,
                                  controller: pane,
                                  visible:
                                      show &&
                                      widget.visible &&
                                      !isOverview &&
                                      !state.awaitingThreadHistory,
                                  onShow: () {
                                    if (state.room != null &&
                                        root.eventId != null) {
                                      unawaited(
                                        controller.showMessageInConversation(
                                          state.room!,
                                          root.eventId!,
                                        ),
                                      );
                                    }
                                  },
                                );
                          return Column(
                            children: [
                              if (mobile == null && root != null) origin(true)!,
                              Expanded(
                                child: ConversationView(
                                  key: ValueKey(pane),
                                  controller: pane,
                                  state: state.copyWith(
                                    messages: replies,
                                    error: state.error,
                                  ),
                                  layout: widget.layout,
                                  showHeader: false,
                                  alignShortHistoryToTop: mobile != null,
                                  mobileHeader: mobile == null
                                      ? null
                                      : floating
                                      ? header
                                      : const SizedBox.shrink(),
                                  mobileOrigin: mobile != null && root != null
                                      ? origin
                                      : null,
                                  visible: widget.visible && !isOverview,
                                  onCloseThread: () =>
                                      unawaited(controller.closeThread()),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  )
                else if (!isOverview &&
                    roomId != null &&
                    rootId != null &&
                    controller.threadWarning.value == null)
                  CachedConversationView(
                    controller: controller,
                    layout: widget.layout,
                    room: roomId,
                    thread: rootId,
                    focus: controller.requestedThreadFocus,
                  )
                else
                  TickerMode(
                    enabled: !isOverview,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: controller.threadWarning.value == null
                            ? const BloatActivityIndicator()
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    controller.threadWarning.value!,
                                    style: TextStyle(
                                      color: BloatTheme.of(context)
                                          .colors
                                          .secondaryText,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  BloatTextButton(
                                    onPressed: () {
                                      final room = controller.selection.value;
                                      final root =
                                          controller.threadTargetRoot.value;
                                      if (room != null && root != null) {
                                        unawaited(
                                          controller.openThread(room, root),
                                        );
                                      }
                                    },
                                    child: const Text('Retry opening thread'),
                                  ),
                                ],
                              ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    },
  );
}

class _ThreadOverview extends StatefulWidget {
  const _ThreadOverview({
    required this.overview,
    required this.onOpen,
    required this.controller,
  });
  final ChatController controller;
  final ThreadOverviewController overview;
  final ValueChanged<ThreadOverviewEntry> onOpen;
  @override
  State<_ThreadOverview> createState() => _ThreadOverviewState();
}

class _ThreadOverviewState extends State<_ThreadOverview> {
  final _scroll = ScrollController();
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.overview,
        items = model.items,
        colors = BloatTheme.of(context).colors;
    return Column(
      key: const ValueKey('thread-overview'),
      children: [
        if (model.error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    model.error!,
                    style: TextStyle(fontSize: 12, color: colors.secondaryText),
                  ),
                ),
                BloatTextButton(
                  onPressed: () => unawaited(model.refresh()),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        if (!model.online)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              'Offline · showing available threads',
              style: TextStyle(fontSize: 12, color: colors.secondaryText),
            ),
          ),
        Expanded(
          child: items.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: model.loading
                        ? const BloatActivityIndicator()
                        : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                CupertinoIcons.bubble_left_bubble_right,
                                size: 28,
                                color: colors.secondaryText,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                !model.online || model.error != null
                                    ? 'No threads loaded'
                                    : 'No threads yet',
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Reply in a thread from a message’s menu.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: colors.secondaryText,
                                ),
                              ),
                            ],
                          ),
                  ),
                )
              : ListView.separated(
                  key: model.hasServerPage
                      ? PageStorageKey((
                          widget.controller.threadOverviewScrollScope,
                          model.sort,
                          widget.controller.selection.value?.id,
                        ))
                      : null,
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  separatorBuilder: (_, _) => const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: BloatDivider(height: 1),
                  ),
                  itemCount: items.length + (model.hasMore ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index == items.length) {
                      return Padding(
                        padding: const EdgeInsets.all(12),
                        child: BloatTextButton(
                          onPressed: model.loading
                              ? null
                              : () => unawaited(model.loadMore()),
                          child: Text(
                            model.loading &&
                                    model.sort == ThreadSort.creationDate
                                ? 'Loading threads by creation date…'
                                : model.loading
                                ? 'Loading…'
                                : 'Load more threads',
                          ),
                        ),
                      );
                    }
                    final entry = items[index];
                    return _ThreadOverviewRow(
                      key: ValueKey('thread-summary-${entry.root.eventId}'),
                      controller: widget.controller,
                      entry: entry,
                      time: model.sort.timeOf(entry),
                      onOpen: () => widget.onOpen(entry),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _ThreadOverviewRow extends StatelessWidget {
  const _ThreadOverviewRow({
    super.key,
    required this.controller,
    required this.entry,
    required this.time,
    required this.onOpen,
  });

  final ChatController controller;
  final ThreadOverviewEntry entry;
  final DateTime? time;
  final VoidCallback onOpen;

  static final _whitespace = RegExp(r'\s+');
  static String _excerpt(String text) =>
      text.replaceAll(_whitespace, ' ').trim();

  Widget _withWarning(
    BuildContext context,
    ThreadMessagePreview message,
    Widget label,
  ) {
    final warning = message.authenticity.warning;
    if (warning == null) return label;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: label),
        const SizedBox(width: 4),
        MessageWarningIcon(
          message: warning,
          onPressed: () => showMessageSecurityDetails(
            context,
            authenticity: message.authenticity,
            senderId: message.senderId,
            backend: controller.accountBackend,
            controller: controller,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final root = entry.root, latest = entry.latest;
    final mentions = entry.mentionCount ?? 0, unread = entry.unreadCount ?? 0;
    final status = mentions > 0
        ? '$mentions ${mentions == 1 ? 'mention' : 'mentions'}'
        : unread > 0
        ? '$unread unread'
        : null;
    final mobile = MobileThreadNavigation.maybeOf(context) != null;
    final detailStyle = theme.text.small.copyWith(fontSize: mobile ? 13 : 11);
    return BloatListRow(
      onTap: onOpen,
      padding: EdgeInsets.symmetric(
        horizontal: mobile ? 12 : 10,
        vertical: mobile ? 13 : 10,
      ),
      trailing: mobile
          ? Icon(
              CupertinoIcons.chevron_forward,
              size: 15,
              color: theme.colors.secondaryText,
            )
          : null,
      title: LayoutBuilder(
        builder: (context, constraints) => Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ThreadNameBuilder(
                names: controller.threadNames,
                roomId: controller.selection.value?.id,
                rootId: root.eventId,
                active:
                    controller.threadSidebarPage.value ==
                    ThreadSidebarPage.overview,
                builder: (_, name) => Text(
                  _excerpt(name.name ?? root.body),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text.title.copyWith(
                    height: 1.3,
                    fontSize: mobile ? 16 : null,
                  ),
                ),
              ),
            ),
            if (status != null) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth * .42,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    color: mentions > 0
                        ? theme.colors.selection
                        : theme.colors.mutedSurface,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  child: Text(
                    status,
                    semanticsLabel: mentions > 0 && unread > 0
                        ? '$status, $unread unread'
                        : null,
                    style: detailStyle.copyWith(
                      color: theme.colors.text,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (latest != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    CupertinoIcons.arrow_turn_down_right,
                    size: 13,
                    color: theme.colors.secondaryText,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: _withWarning(
                      context,
                      latest,
                      latest.senderName.endsWith(' (${latest.senderId})')
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  latest.senderName,
                                  style: theme.text.small,
                                ),
                                Text(
                                  _excerpt(latest.body),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            )
                          : Text(
                              '${latest.senderName}: ${_excerpt(latest.body)}',
                              style: mobile
                                  ? theme.text.small.copyWith(fontSize: 14)
                                  : null,
                              semanticsLabel:
                                  'Latest reply from ${latest.senderName}: ${latest.body}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                    ),
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: DefaultTextStyle(
              style: detailStyle,
              child: Wrap(
                spacing: 12,
                runSpacing: 3,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _withWarning(context, root, Text('By ${root.senderName}')),
                  Text(
                    '${entry.replyCount} ${entry.replyCount == 1 ? 'reply' : 'replies'}',
                  ),
                  Text(
                    time != null
                        ? bloatTimestamp(context, time!)
                        : 'Unknown time',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ThreadOrigin extends StatefulWidget {
  const _ThreadOrigin({
    super.key,
    required this.message,
    required this.controller,
    required this.visible,
    required this.onShow,
  });
  final ChatMessage message;
  final ChatController controller;
  final bool visible;
  final VoidCallback onShow;
  @override
  State<_ThreadOrigin> createState() => _ThreadOriginState();
}

class _ThreadOriginState extends State<_ThreadOrigin> {
  final _viewport = GlobalKey(), _body = GlobalKey();
  final _scroll = ScrollController();
  bool _scheduled = false;
  bool _revealed = false;
  Timer? _revealTimer;
  MessageRevealRequest? _handledReveal;
  void _reveal() {
    final request = widget.controller.messageReveal.value;
    if (!widget.visible ||
        identical(request, _handledReveal) ||
        request?.eventId != widget.message.eventId) {
      return;
    }
    _handledReveal = request;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _revealTimer?.cancel();
    setState(() => _revealed = true);
    _revealTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _revealed = false);
    });
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_report);
    widget.controller.messageReveal.addListener(_reveal);
    _reveal();
  }

  @override
  void didUpdateWidget(_ThreadOrigin oldWidget) {
    super.didUpdateWidget(oldWidget);
    _reveal();
  }

  void _report() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final controller = widget.controller;
      final viewport = _viewport.currentContext?.findRenderObject(),
          body = _body.currentContext?.findRenderObject();
      if (!widget.visible ||
          viewport is! RenderBox ||
          body is! RenderBox ||
          !body.hasSize ||
          !viewport.hasSize ||
          body.size.height <= 0) {
        controller.reportSupplementalVisibility(const ConversationVisibility());
        return;
      }
      final rect = body.localToGlobal(Offset.zero) & body.size;
      final clip = viewport.localToGlobal(Offset.zero) & viewport.size;
      final intersection = rect.intersect(clip);
      final event = widget.message.eventId;
      if (event == null || intersection.isEmpty || !intersection.isFinite) {
        controller.reportSupplementalVisibility(const ConversationVisibility());
        return;
      }
      controller.reportSupplementalVisibility(
        ConversationVisibility(
          roomId: controller.selection.value?.id,
          generation: controller.timelineGeneration,
          messages: [
            MessageVisibility(
              event,
              ((intersection.top - rect.top) / rect.height).clamp(0, 1),
              ((intersection.bottom - rect.top) / rect.height).clamp(0, 1),
              Object.hash(
                widget.message.body,
                widget.message.kind,
                rect.width.round(),
                rect.height.round(),
              ),
              content: Object.hash(widget.message.body, widget.message.kind),
            ),
          ],
        ),
      );
    });
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    widget.controller.messageReveal.removeListener(_reveal);
    widget.controller.reportSupplementalVisibility(
      const ConversationVisibility(),
    );
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _report();
    final backend = widget.controller.accountBackend;
    final colors = BloatTheme.of(context).colors;
    final mobile = MobileThreadNavigation.maybeOf(context) != null;
    final timestamp = widget.message.timestampKnown
        ? bloatTimestamp(context, widget.message.timestamp)
        : 'Unknown message time';
    return Container(
      key: const ValueKey('thread-original'),
      margin: mobile ? const EdgeInsets.fromLTRB(18, 8, 16, 8) : null,
      width: double.infinity,
      decoration: BoxDecoration(
        color: mobile ? colors.background : colors.mutedSurface,
        border: mobile
            ? Border(left: BorderSide(color: colors.accent, width: 2))
            : null,
      ),
      foregroundDecoration: _revealed
          ? BoxDecoration(
              border: Border(
                left: BorderSide(color: colors.secondaryText, width: 2),
              ),
            )
          : null,
      constraints: BoxConstraints(
        maxHeight: math.min(210, MediaQuery.sizeOf(context).height * .3),
      ),
      child: NotificationListener<ScrollNotification>(
        onNotification: (_) {
          _report();
          return false;
        },
        child: SingleChildScrollView(
          key: _viewport,
          controller: _scroll,
          padding: mobile
              ? const EdgeInsets.fromLTRB(10, 2, 2, 2)
              : const EdgeInsets.fromLTRB(16, 8, 12, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!mobile)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Original message',
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.secondaryText,
                        ),
                      ),
                    ),
                    BloatIconButton(
                      tooltip: 'Show original in conversation',
                      onPressed: widget.onShow,
                      icon: const Icon(CupertinoIcons.arrow_up_left, size: 14),
                    ),
                  ],
                ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Flexible(
                    child: Text(
                      widget.message.senderName,
                      style: TextStyle(
                        fontSize: mobile ? 13 : 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (widget.message.authenticity.warning
                      case final warning?) ...[
                    const SizedBox(width: 4),
                    MessageWarningIcon(
                      message: warning,
                      onPressed: () => showMessageSecurityDetails(
                        context,
                        authenticity: widget.message.authenticity,
                        senderId: widget.message.senderId,
                        backend: widget.controller.accountBackend,
                        controller: widget.controller,
                      ),
                    ),
                  ],
                  if (mobile) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        timestamp,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.secondaryText,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (!mobile) const SizedBox(height: 3),
              if (!mobile)
                Text(
                  timestamp,
                  style: TextStyle(fontSize: 11, color: colors.secondaryText),
                ),
              const SizedBox(height: 4),
              if (widget.message.senderName.endsWith(
                ' (${widget.message.senderId})',
              ))
                Text(
                  widget.message.senderId,
                  style: TextStyle(fontSize: 11, color: colors.secondaryText),
                ),
              BloatSelectionArea(
                child: MessageText(
                  body: widget.message.body,
                  roomId: widget.controller.timeline.value.room?.id,
                  members: backend is MemberDirectoryBackend
                      ? (backend as MemberDirectoryBackend).members
                      : null,
                  formattedBody: widget.message.formattedBody,
                  edited: widget.message.edited,
                  key: _body,
                  onMessageLink: (link) => unawaited(
                    followTimelineLink(context, widget.controller, link),
                  ),
                  leading: widget.message.emote
                      ? TextSpan(
                          text: '* ${widget.message.senderName} ',
                          style: const TextStyle(
                            fontStyle: FontStyle.normal,
                            fontWeight: FontWeight.w500,
                          ),
                        )
                      : null,
                  style: TextStyle(
                    fontSize: mobile ? 15 : 13,
                    height: 1.4,
                    fontStyle: widget.message.emote
                        ? FontStyle.italic
                        : FontStyle.normal,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
