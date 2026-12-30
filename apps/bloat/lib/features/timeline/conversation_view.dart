import '../../core/member_directory.dart';
import '../calls/call_bar.dart';
import '../../core/call_backend.dart';
import '../../core/call_coordinator.dart';
import '../calls/call_video.dart';
import 'member_avatars.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/symbols.dart';
import '../media/attachment_view.dart';
import '../search/cached_search_dialog.dart';
import '../../core/maintenance_backend.dart';

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show ScrollDirection;

import '../../app/native_widgets.dart';
import '../../app/chrome.dart';
import '../../app/mobile_side_navigation.dart';
import '../../platform/call_video_textures.dart';
import '../../platform/mobile_platform.dart';

import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/read_state.dart';
import '../composer/message_composer.dart';
import '../threads/mobile_thread_header.dart';
import '../rooms/room_avatar.dart';
import '../rooms/room_dialogs.dart';
import '../rooms/conversation_tools_dialog.dart';
import '../rooms/message_link_dialog.dart';
import 'irc_message_row.dart';
import 'cached_conversation_view.dart';
import 'poll_card.dart';
import 'timeline_layout.dart';
import 'timeline_position.dart';
import 'timeline_selection.dart';
import 'measured_timeline_row.dart';
import 'message_actions.dart';
import 'windowed_timeline.dart';
import 'username_column_handle.dart';
import '../../platform/desktop_shortcuts.dart';

export 'irc_message_row.dart' show MessageRow;

class ConversationView extends StatefulWidget {
  const ConversationView({
    super.key,
    required this.controller,
    required this.state,
    required this.layout,
    this.composerFocus,
    this.onCloseThread,
    this.onSearch,
    this.visible = true,
    this.showHeader = true,
    this.alignShortHistoryToTop = false,
    this.mobileHeader,
    this.mobileOrigin,
    this.callVideoTextures = const DesktopCallVideoTextures(),
  });
  final ChatController controller;
  final TimelineState state;
  final TimelineLayout layout;
  final Listenable? composerFocus;
  final Widget? mobileHeader;
  final Widget? Function(bool visible)? mobileOrigin;
  final VoidCallback? onCloseThread, onSearch;
  final bool visible, showHeader, alignShortHistoryToTop;

  /// Where call videos are shown; the platform's textures by default.
  final CallVideoTextures callVideoTextures;

  @override
  State<ConversationView> createState() => _ConversationViewState();
}

class _ConversationViewState extends State<ConversationView> {
  late TimelinePosition _position;
  bool _showJoinsAndLeaves = false;
  List<ChatMessage> get _rows => _showJoinsAndLeaves
      ? widget.state.messagesWithMembership ?? widget.state.messages
      : widget.state.messages;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _showJoinsAndLeaves = BloatTheme.of(context).preferences.showJoinsAndLeaves;
    _position.update(_rows);
  }

  ScrollController get _scroll => _position.scroll;
  bool _awayFromLatest = false;
  final _viewportKey = GlobalKey();
  final _headerKey = GlobalKey(), _composerKey = GlobalKey();
  double _headerHeight = 0, _composerHeight = 0, _scrollTravel = 0;
  bool _headerHidden = false;

  void _measureChrome() {
    if (widget.mobileHeader == null) return;
    final header = _headerKey.currentContext?.size?.height ?? 0;
    final composer = _composerKey.currentContext?.size?.height ?? 0;
    if (header != _headerHeight || composer != _composerHeight) {
      setState(() {
        _headerHeight = header;
        _composerHeight = composer;
      });
    }
  }

  void _trackHeader(ScrollNotification notice) {
    if (widget.mobileHeader == null ||
        notice.depth != 0 ||
        notice.metrics.axisDirection != AxisDirection.up ||
        MediaQuery.accessibleNavigationOf(context)) {
      return;
    }
    final metrics = notice.metrics;
    if (metrics.pixels <= metrics.minScrollExtent + 1) {
      _scrollTravel = 0;
      if (_headerHidden) setState(() => _headerHidden = false);
    } else if (notice is ScrollUpdateNotification &&
        !metrics.outOfRange &&
        (notice.dragDetails != null ||
            _scroll.position.userScrollDirection != ScrollDirection.idle)) {
      final delta = notice.scrollDelta ?? 0;
      if (delta == 0) return;
      _scrollTravel =
          (delta.sign == _scrollTravel.sign ? _scrollTravel : 0) + delta;
      if (_scrollTravel.abs() >= 16 && _headerHidden != (delta > 0)) {
        setState(() => _headerHidden = delta > 0);
      }
    } else if (notice is ScrollEndNotification) {
      _scrollTravel = 0;
    }
  }

  bool _reportPending = false;
  bool _restoring = false, _positionUnavailable = false;
  bool _historyControlReady = false;
  Timer? _historyControlTimer;
  String? _prefetchedBefore;
  int _prefetchAttempts = 0;
  VoidCallback? _restoreReadMenu;
  String? _revealedEvent;
  String? _navigationTarget;
  bool _userMovedSinceNavigation = false;
  Timer? _revealTimer;
  MessageRevealRequest? _handledReveal;
  void _revealMessage() {
    final request = widget.controller.messageReveal.value;
    final event = request?.eventId;
    if (_headerHidden &&
        widget.visible &&
        event != null &&
        event == widget.state.threadRootId &&
        !identical(request, _handledReveal)) {
      _handledReveal = request;
      setState(() => _headerHidden = false);
      return;
    }
    if (!mounted ||
        identical(request, _handledReveal) ||
        !widget.visible ||
        event == null ||
        !widget.state.messages.any((m) => m.eventId == event)) {
      return;
    }
    _handledReveal = request;
    _revealTimer?.cancel();
    setState(() {
      _revealedEvent = event;
      _navigationTarget = event;
      _userMovedSinceNavigation = false;
      _headerHidden = false;
      _position.reveal(event);
      _restoring = true;
    });
    _revealTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _revealedEvent = null);
    });
  }

  void _closeReadMenu() {
    _restoreReadMenu?.call();
    _restoreReadMenu = null;
  }

  @override
  void initState() {
    super.initState();
    widget.controller.messageReveal.addListener(_revealMessage);
    widget.controller.showLatestReply.addListener(_showLatestReply);
    _resetPosition();
    _revealMessage();
    _reportVisible();
  }

  void _showLatestReply() {
    if (!mounted || !widget.visible || !widget.state.isThread) return;
    _position.latest();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    if (_restoring) setState(() => _restoring = false);
  }

  void _scrollChanged() {
    if (!mounted || !_scroll.hasClients) return;
    final away = _scroll.offset > 120;
    if (away != _awayFromLatest) setState(() => _awayFromLatest = away);
    _reportVisible();
  }

  void _resetPosition() {
    _historyControlTimer?.cancel();
    _historyControlTimer = null;
    _historyControlReady = false;
    _revealTimer?.cancel();
    _revealedEvent = null;
    _headerHidden = false;
    _scrollTravel = 0;
    _navigationTarget = widget.state.focusEventId;
    _userMovedSinceNavigation = false;
    _position = TimelinePosition(
      widget.controller,
      widget.state.draftKey,
      onLayout: _reportVisible,
      focusEventId: widget.state.preservePosition
          ? null
          : widget.state.focusEventId,
    );
    _position.update(_rows);
    _restoring = _position.restoring;
    _positionUnavailable = false;
    _prefetchedBefore = null;
    _prefetchAttempts = 0;
    _awayFromLatest = false;
    _scroll.addListener(_scrollChanged);
    _reportVisible();
  }

  @override
  void didUpdateWidget(covariant ConversationView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.visible && widget.visible) _headerHidden = false;
    if (oldWidget.state.navigationId != widget.state.navigationId) {
      final previous = _position;
      previous.scroll.removeListener(_scrollChanged);
      _resetPosition();
      // Let the old lazy viewport detach before disposing its controller.
      WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    } else {
      _position.update(_rows);
      final target = _navigationTarget;
      if (!_userMovedSinceNavigation &&
          target != null &&
          oldWidget.state.messages
                  .where((m) => m.eventId == target)
                  .firstOrNull
                  ?.kind ==
              MessageKind.missingKeys &&
          widget.state.messages.any(
            (m) => m.eventId == target && m.kind != MessageKind.missingKeys,
          )) {
        // Placeholder rows can grow dramatically when the SDK receives keys.
        // Complete the requested reveal using the decrypted geometry, unless
        // the reader has deliberately moved elsewhere in the meantime.
        _position.reveal(target);
        _restoring = true;
      }
    }
    _revealMessage();
    _prepareHistoryControl();
    _reportVisible();
  }

  void _prepareHistoryControl() {
    if (_historyControlReady) return;
    final state = widget.state;
    if (!widget.visible ||
        state.loading ||
        state.awaitingHistory ||
        state.loadingEarlier ||
        state.loadingNewer ||
        _rows.isEmpty ||
        !state.canLoadEarlier ||
        _restoring) {
      _historyControlTimer?.cancel();
      _historyControlTimer = null;
      return;
    }
    // Cached rows paint immediately. Give initial layout, restoration and
    // automatic prefetch time to settle before offering manual pagination.
    // Once offered, keep the control stable for the rest of this navigation.
    _historyControlTimer ??= Timer(const Duration(milliseconds: 180), () {
      _historyControlTimer = null;
      if (mounted) setState(() => _historyControlReady = true);
    });
  }

  void _reportVisible() {
    if (_reportPending) return;
    _reportPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportPending = false;
      if (!mounted) return;
      if (!widget.visible) {
        widget.controller.visibility.value = const ConversationVisibility();
        widget.controller.viewAtLiveEnd.value = false;
        return;
      }
      _measureChrome();
      if (widget.state.room == null ||
          widget.state.loading ||
          widget.state.awaitingHistory) {
        return;
      }
      final controller = widget.controller;
      final wasRestoring = _restoring;
      final visibleRows = _position.afterLayout();
      _position.extents.publishMeasurements();
      if (_position.restoring && !_position.targetLoaded) {
        if (!widget.state.loadingEarlier) {
          if (!widget.state.isHistorical &&
              widget.state.canLoadEarlier &&
              widget.state.error == null) {
            unawaited(controller.loadEarlier());
          } else {
            _position.abandonRestore();
          }
        }
      }
      if (_restoring != _position.restoring ||
          _positionUnavailable != _position.unavailable) {
        setState(() {
          _restoring = _position.restoring;
          _positionUnavailable = _position.unavailable;
        });
      }
      final away = _scroll.hasClients && _scroll.offset > 120;
      if (away != _awayFromLatest) setState(() => _awayFromLatest = away);
      _prepareHistoryControl();
      // A restore that settled during this layout is still transparent in the
      // frame just painted. Report exposure only after the revealed frame.
      if (_position.settling || wasRestoring) {
        controller.visibility.value = const ConversationVisibility();
        controller.viewAtLiveEnd.value = false;
        return;
      }
      final atLiveEnd =
          !widget.state.isHistorical &&
          !widget.state.canLoadNewer &&
          ((widget.state.isThread &&
                  widget.state.messages.isEmpty &&
                  widget.state.error == null) ||
              (_scroll.hasClients && _scroll.offset <= 2));
      final viewport = _viewportKey.currentContext?.findRenderObject();
      if (viewport is! RenderBox || !viewport.hasSize) {
        controller.visibility.value = const ConversationVisibility();
        controller.viewAtLiveEnd.value = false;
        return;
      }
      final origin = viewport.localToGlobal(Offset.zero);
      // A message underneath a floating control has not been fully seen.
      final header = _headerKey.currentContext?.findRenderObject();
      final coveredTop = header is RenderBox && header.hasSize
          ? math.max(
              0.0,
              header.localToGlobal(Offset(0, header.size.height)).dy -
                  origin.dy,
            )
          : 0.0;
      final clip = Rect.fromLTRB(
        0,
        coveredTop,
        viewport.size.width,
        viewport.size.height - _composerHeight - (_awayFromLatest ? 48 : 0),
      );
      if (!origin.isFinite || !clip.isFinite || clip.isEmpty) {
        controller.visibility.value = const ConversationVisibility();
        controller.viewAtLiveEnd.value = false;
        return;
      }
      controller.viewAtLiveEnd.value = atLiveEnd;
      final slices = <MessageVisibility>[];
      for (final row in visibleRows) {
        final message = row.message;
        final id = message.eventId;
        if (id == null) continue;
        final rect = Offset(0, row.top) & row.size;
        if (!rect.isFinite || rect.isEmpty) continue;
        final top = math.max(rect.top, clip.top),
            bottom = math.min(rect.bottom, clip.bottom);
        if (bottom <= top ||
            rect.right <= clip.left ||
            rect.left >= clip.right) {
          continue;
        }
        slices.add(
          MessageVisibility(
            id,
            ((top - rect.top) / rect.height).clamp(0, 1),
            ((bottom - rect.top) / rect.height).clamp(0, 1),
            Object.hash(
              message.body,
              message.kind,
              rect.width.round(),
              rect.height.round(),
            ),
            content: Object.hash(message.body, message.kind),
          ),
        );
      }
      controller.visibility.value = ConversationVisibility(
        roomId: widget.state.room!.id,
        generation: controller.timelineGeneration,
        messages: slices,
      );
      _prefetchEarlier();
    });
  }

  void _prefetchEarlier() {
    final state = widget.state;
    // At the edge of a full window, prefetch switches to a historical
    // timeline. Centering a notification there is not a request to page back.
    if (!_userMovedSinceNavigation &&
        widget.controller.messageReveal.value is NotificationRevealRequest) {
      return;
    }
    if (state.loading ||
        state.loadingEarlier ||
        state.loadingNewer ||
        state.isHistorical && !state.isThread ||
        !state.canLoadEarlier ||
        state.error != null ||
        _rows.isEmpty ||
        !_scroll.hasClients) {
      return;
    }
    final position = _scroll.position;
    // Start before the reader reaches the loaded edge. Existing rows remain
    // visible and anchored while the SDK fetches/decrypts the next page.
    if (position.maxScrollExtent - position.pixels >
        position.viewportDimension) {
      return;
    }
    final boundary = _rows.first.id;
    // A page can hold only events the timeline hides: memberships, or
    // reactions and edits folded into messages already shown. Page past a few
    // of those, but never in a loop: Load history remains for longer runs.
    if (_prefetchedBefore != boundary) {
      _prefetchedBefore = boundary;
      _prefetchAttempts = 0;
    }
    if (_prefetchAttempts >= 5) return;
    _prefetchAttempts++;
    unawaited(widget.controller.loadEarlier());
  }

  @override
  void dispose() {
    _historyControlTimer?.cancel();
    _revealTimer?.cancel();
    widget.controller.messageReveal.removeListener(_revealMessage);
    widget.controller.showLatestReply.removeListener(_showLatestReply);
    _closeReadMenu();
    _position.dispose();
    super.dispose();
  }

  Widget _buildTimeline(
    BuildContext context, [
    EdgeInsets overlay = EdgeInsets.zero,
  ]) {
    final state = widget.state;
    final room = state.room!;
    final source = widget.controller.accountBackend;
    final members = source is MemberDirectoryBackend
        ? (source as MemberDirectoryBackend).members
        : null;
    final colors = BloatTheme.of(context).colors;
    if (state.loading || state.awaitingHistory) {
      return Padding(
        padding: overlay,
        child: CachedConversationView(
          controller: widget.controller,
          layout: widget.layout,
          room: room.id,
          thread: state.threadRootId,
          focus: state.focusEventId,
          showOriginal:
              !widget.controller.isThreadPane ||
              !widget.controller.timeline.value.messages.any(
                (m) => m.eventId == state.threadRootId,
              ),
        ),
      );
    }
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.layout,
        widget.controller.selectedSearchResult,
        widget.controller.unreadDivider,
      ]),
      builder: (context, _) => LayoutBuilder(
        builder: (context, constraints) {
          final timestamps = TimestampLayout.forViewport(
            context,
            constraints.maxWidth,
            timestamps: _rows
                .where((message) => message.timestampKnown)
                .map((message) => message.timestamp),
          );
          final maxReaders = state.messages.fold<int>(
            0,
            (count, message) => math.max(count, message.readers.length),
          );
          final readerWidth = MessageReaders.width(
            maxReaders,
            timestamps.aboveMessage || timestamps.stacked,
          );
          final nameWidth = widget.layout.widthForViewport(
            constraints.maxWidth,
            timestampWidth: timestamps.width,
            readerWidth: readerWidth,
          );
          final reversed = _position.reversedMessages;
          _position.viewportHeight = constraints.maxHeight;
          _position.overlay = overlay;
          final firstUnread = widget.controller.unreadDivider.value;
          final hit = widget.controller.selectedSearchResult.value;
          final selectedEvent = hit?.roomId == room.id ? hit?.eventId : null;
          final chat = BloatTheme.of(context).chat;
          final shape = Object.hash(
            chat.fontSize,
            chat.rowPadding,
            constraints.maxWidth,
            nameWidth,
            MediaQuery.textScalerOf(context),
            BloatTheme.of(context).text.body,
            MediaQuery.boldTextOf(context),
            Directionality.of(context),
            timestamps.width,
            timestamps.stacked,
            timestamps.aboveMessage,
            BloatTheme.of(context).preferences.showMessageDates,
            BloatTheme.of(context).preferences.showInlineImages,
            BloatTheme.of(context).preferences.showMessageSeconds,
            BloatTheme.of(context).preferences.clockFormat,
            bloatUses24HourTime(context),
            Localizations.localeOf(context),
          );
          if (!_position.extents.hasShape(shape)) _position.preserve();
          // Leave scrolling room to reveal an endpoint between the floating controls.
          final visibleHeight = math.max(
            0.0,
            constraints.maxHeight - overlay.vertical,
          );
          final endPadding = state.isHistorical
              ? visibleHeight / 2
              : TimelineLayout.verticalPadding;
          final topPadding = overlay.top + endPadding,
              bottomPadding = overlay.bottom + endPadding;
          _position.extents.configure(
            reversed,
            shape,
            (timestamps.aboveMessage
                    ? timestamps.height +
                          3 +
                          MediaQuery.textScalerOf(context)
                                  .scale(chat.fontSize) *
                              1.5
                    : math.max(
                        MediaQuery.textScalerOf(context).scale(chat.fontSize) *
                            1.5,
                        timestamps.height,
                      )) +
                chat.rowPadding * 2,
            bottomPadding: bottomPadding,
          );
          final request = widget.controller.messageReveal.value;
          final notificationIndex =
              !state.isHistorical &&
                  request is NotificationRevealRequest &&
                  _navigationTarget == request.eventId &&
                  !_userMovedSinceNavigation
              ? reversed.indexWhere((m) => m.eventId == request.eventId)
              : -1;
          final padding = notificationIndex >= 0
              ? _position.extents.paddingToCenter(
                  notificationIndex,
                  constraints.maxHeight,
                  coveredTop: overlay.top,
                  coveredBottom: overlay.bottom,
                )
              : (top: topPadding, bottom: bottomPadding);
          _reportVisible();
          return SizedBox(
            key: _viewportKey,
            child: NotificationListener<Notification>(
              onNotification: (notification) {
                if (notification is ScrollNotification) {
                  _trackHeader(notification);
                }
                if (notification is SizeChangedLayoutNotification) {
                  _position.preserve();
                  _reportVisible();
                } else if (notification is UserScrollNotification &&
                    notification.direction != ScrollDirection.idle) {
                  _userMovedSinceNavigation = true;
                }
                return false;
              },
              child: Stack(
                key: const ValueKey('timeline-viewport'),
                children: [
                  if (reversed.isEmpty)
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            state.loadingEarlier
                                ? 'Loading history…'
                                : state.isHistorical
                                ? 'No messages loaded.'
                                : state.isThread
                                ? 'Be the first to reply.'
                                : 'Start the conversation.',
                            style: TextStyle(color: colors.secondaryText),
                          ),
                          if (!state.loadingEarlier && state.canLoadEarlier)
                            BloatTextButton(
                              onPressed: widget.controller.loadEarlier,
                              child: const Text('Load history'),
                            ),
                        ],
                      ),
                    )
                  else
                    Opacity(
                      key: const ValueKey('timeline-content'),
                      opacity: _restoring ? 0 : 1,
                      child: TimelineSelectionArea(
                        key: ValueKey((
                          'selection-${room.id}',
                          state.navigationId,
                        )),
                        child: WindowedTimeline(
                          key: ValueKey((
                            'timeline-${room.id}',
                            state.navigationId,
                          )),
                          controller: _scroll,
                          messages: reversed,
                          shrinkWrap: widget.alignShortHistoryToTop,
                          extents: _position.extents,
                          revision: (
                            _rows,
                            firstUnread,
                            nameWidth,
                            _revealedEvent,
                            state.focusEventId,
                            selectedEvent,
                            shape,
                          ),
                          padding: EdgeInsets.fromLTRB(
                            TimelineLayout.horizontalPadding,
                            padding.top,
                            TimelineLayout.messageRightPadding - 20,
                            padding.bottom,
                          ),
                          history:
                              widget.alignShortHistoryToTop &&
                                  !state.canLoadEarlier
                              ? const SizedBox.shrink()
                              : SelectionContainer.disabled(
                                  child: _historyControl(
                                    context,
                                    nameWidth,
                                    timestamps.width,
                                  ),
                                ),
                          itemBuilder: (context, index) {
                            final message = reversed[index];
                            return TimelineSelectionRow(
                              key: ValueKey(message.id),
                              messageId: message.id,
                              child: MeasuredTimelineRow(
                                key: ValueKey(message.id),
                                id: message.id,
                                rows: _position.rows,
                                onHeight: _position.extents.record,
                                child: SizeChangedLayoutNotifier(
                                  child: MessageActions(
                                    controller: widget.controller,
                                    roomId: room.id,
                                    draftKey: state.draftKey,
                                    message: message,
                                    receiptsInset: MessageReaders.inset(
                                      message.readers.length,
                                      timestamps.compactReaders,
                                    ),
                                    child: MessageRow(
                                      roomId: room.id,
                                      members: members,
                                      controller: widget.controller,
                                      onDismissSearchResult:
                                          selectedEvent != null &&
                                              message.eventId == selectedEvent
                                          ? widget
                                                .controller
                                                .clearSearchHighlight
                                          : null,
                                      targeted:
                                          message.eventId != null &&
                                          message.eventId ==
                                              (_revealedEvent ??
                                                  state.focusEventId),
                                      onJumpToReply: message.reply == null
                                          ? null
                                          : () => unawaited(
                                              widget.controller.navigateToEvent(
                                                room,
                                                message.reply!.eventId,
                                              ),
                                            ),
                                      onOpenThread:
                                          !state.isThread &&
                                              widget.controller.canUseThreads &&
                                              message.eventId != null
                                          ? () => unawaited(
                                              _act(
                                                () => widget.controller
                                                    .openThread(
                                                      room,
                                                      message.threadRootId ??
                                                          message.eventId!,
                                                    ),
                                              ),
                                            )
                                          : null,
                                      onMessageLink: (link) => unawaited(
                                        followTimelineLink(
                                          context,
                                          widget.controller,
                                          link,
                                        ),
                                      ),
                                      firstUnread:
                                          firstUnread != null &&
                                          firstUnread == message.eventId,
                                      message: message,
                                      pollView: message.poll == null
                                          ? null
                                          : PollCard(
                                              key: ValueKey(
                                                'poll-card-${message.id}',
                                              ),
                                              controller: widget.controller,
                                              roomId: room.id,
                                              message: message,
                                            ),
                                      attachmentView: attachmentViewFor(
                                        widget.controller.backendForMessage(
                                          message,
                                        ),
                                        room.id,
                                        message,
                                        account:
                                            widget.controller.accountBackend,
                                        onForward:
                                            message.attachment != null &&
                                                widget.controller
                                                    .canForwardMessage(message)
                                            ? () => showConversationTool(
                                                context,
                                                widget.controller,
                                                room,
                                                RoomTool.forwarding,
                                                message: message,
                                              )
                                            : null,
                                        autoPreview: BloatTheme.of(context)
                                            .preferences
                                            .showInlineImages,
                                      ),
                                      usernameColumnWidth: nameWidth,
                                      timestampLayout: timestamps,
                                      onReaction:
                                          widget.controller.canActOnMessages &&
                                              message.canReact
                                          ? (key) => unawaited(
                                              _act(
                                                () => widget.controller
                                                    .toggleReaction(
                                                      room.id,
                                                      message,
                                                      key,
                                                    ),
                                              ),
                                            )
                                          : null,
                                      onLoadReply:
                                          widget.controller.canActOnMessages &&
                                              message.eventId != null
                                          ? () => widget.controller
                                                .fetchReplyDetails(
                                                  room.id,
                                                  message,
                                                )
                                          : null,
                                      onRetry:
                                          message.status == SendStatus.failed &&
                                              message.transactionId != null
                                          ? () => unawaited(_retry(message))
                                          : null,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  if (_restoring)
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const BloatActivityIndicator(),
                          const SizedBox(height: 12),
                          BloatTextButton(
                            onPressed: () {
                              if (state.isHistorical) {
                                unawaited(widget.controller.returnToLive());
                                return;
                              }
                              _position.latest();
                              widget.controller.clearSearchHighlight();
                              setState(() => _restoring = false);
                              if (_scroll.hasClients) _scroll.jumpTo(0);
                            },
                            child: const Text('Go to latest messages'),
                          ),
                        ],
                      ),
                    ),
                  if (reversed.isNotEmpty && !timestamps.aboveMessage)
                    Positioned(
                      top: 0,
                      bottom: 0,
                      left:
                          TimelineLayout.horizontalPadding +
                          timestamps.width +
                          nameWidth,
                      width: TimelineLayout.separatorWidth,
                      child: UsernameColumnHandle(
                        key: const ValueKey('username-column-resize'),
                        width: nameWidth,
                        maxWidth: widget.layout.maxWidthForViewport(
                          constraints.maxWidth,
                          timestampWidth: timestamps.width,
                          readerWidth: readerWidth,
                        ),
                        onResize: widget.layout.resizeUsernameColumn,
                        onReset: widget.layout.resetUsernameColumn,
                      ),
                    ),
                  if (_awayFromLatest)
                    Positioned(
                      bottom: 8 + overlay.bottom,
                      right: 20,
                      child: _latestButton(context, state),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Touch layouts match the round glass controls around the composer; the
  /// desktop keeps its labelled button.
  Widget _latestButton(BuildContext context, TimelineState state) {
    void latest() {
      if (state.isHistorical) {
        unawaited(widget.controller.returnToLive());
        return;
      }
      _position.latest();
      widget.controller.clearSearchHighlight();
      if (MediaQuery.disableAnimationsOf(context)) {
        _scroll.jumpTo(0);
      } else {
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    }

    if (mobilePlatform) {
      return MobileToolbarButton(
        key: const ValueKey('timeline-latest'),
        icon: CupertinoIcons.chevron_down,
        label: 'Latest messages',
        onPressed: latest,
      );
    }
    return BloatSecondaryButton.icon(
      key: const ValueKey('timeline-latest'),
      onPressed: latest,
      icon: const Icon(CupertinoIcons.arrow_down, size: 16),
      label: const Text('Latest messages'),
    );
  }

  Widget _historyControl(
    BuildContext context,
    double nameWidth,
    double timestampWidth,
  ) => Padding(
    padding: EdgeInsets.only(
      left: timestampWidth + nameWidth + TimelineLayout.separatorWidth,
      top: 8,
      bottom: 8,
    ),
    child: Align(
      alignment: Alignment.centerLeft,
      child: widget.state.canLoadEarlier
          ? Visibility(
              visible: _historyControlReady,
              maintainState: true,
              maintainAnimation: true,
              maintainSize: true,
              // Loading shows in place of the label, so a press is answered
              // at once even when the page takes a moment.
              child: BloatTextButton(
                key: const ValueKey('load-earlier'),
                onPressed: widget.state.loadingEarlier
                    ? null
                    : widget.controller.loadEarlier,
                child: widget.state.loadingEarlier
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          BloatActivityIndicator(radius: 5),
                          SizedBox(width: 6),
                          Text(
                            'Loading earlier messages…',
                            style: TextStyle(fontSize: 12),
                          ),
                        ],
                      )
                    : const Text(
                        'Load earlier messages',
                        style: TextStyle(fontSize: 12),
                      ),
              ),
            )
          : const SizedBox(height: 4),
    ),
  );

  void _showDetails() => unawaited(
    showRoomDetails(context, widget.controller, widget.state.room!),
  );

  Future<void> _retry(ChatMessage message) async {
    try {
      await recoverMessageFromShortcut(
        context,
        widget.controller,
        widget.state.room!.id,
        message.transactionId!,
        retry: true,
      );
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not retry this message.',
        );
      }
    }
  }

  Future<void> _act(
    Future<void> Function() action, {
    String failureMessage = 'Could not change this message. Try again.',
  }) async {
    try {
      await action();
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure ? error.message : failureMessage,
        );
      }
    }
  }

  /// This room's call bar and video stage, under its header.
  List<Widget> _callWidgets() {
    final calls = widget.controller.calls;
    final room = widget.state.room;
    if (calls == null ||
        room == null ||
        widget.state.isThread ||
        room.isSpace) {
      return const [];
    }
    final directory = switch (widget.controller.accountBackend) {
      final MemberDirectoryBackend source => source.members,
      _ => null,
    };
    return [
      CallBar(
        calls: calls,
        roomId: room.id,
        joinable: room.encrypted,
        directory: directory,
      ),
      CallStage(
        calls: calls,
        roomId: room.id,
        textures: widget.callVideoTextures,
        directory: directory,
      ),
    ];
  }

  Widget _mobileTimeline(BuildContext context, Widget composer) {
    final calls = widget.controller.calls;
    if (calls == null) return _mobileTimelineIn(context, composer, false);
    // The header stays while this device is in this room's call, so its
    // controls stay in reach.
    return ValueListenableBuilder<ActiveCall?>(
      valueListenable: calls.active,
      builder: (context, active, _) => _mobileTimelineIn(
        context,
        composer,
        active != null && active.roomId == widget.state.room?.id,
      ),
    );
  }

  Widget _mobileTimelineIn(BuildContext context, Widget composer, bool inCall) {
    final hidden =
        _headerHidden && !inCall && !MediaQuery.accessibleNavigationOf(context);
    final inset = MobileThreadNavigation.maybeOf(context)!.bottomInset;
    final heading = AnimatedSlide(
      offset: hidden ? const Offset(0, -1) : Offset.zero,
      duration: GlassTheme.reduceMotionOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      onEnd: _reportVisible,
      child: SizeChangedLayoutNotifier(
        child: Column(
          key: _headerKey,
          mainAxisSize: MainAxisSize.min,
          children: [
            widget.mobileHeader!,
            ..._callWidgets(),
            ?widget.mobileOrigin?.call(!hidden),
          ],
        ),
      ),
    );
    _reportVisible();
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _reportVisible();
        return false;
      },
      child: ClipRect(
        child: ColoredBox(
          color: BloatTheme.of(context).windowFill,
          child: Stack(
            children: [
              Positioned.fill(
                child: _buildTimeline(
                  context,
                  EdgeInsets.only(
                    top: hidden ? 0 : _headerHeight,
                    bottom: _composerHeight,
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: hidden,
                  child: ExcludeFocus(
                    excluding: hidden,
                    child: ExcludeSemantics(excluding: hidden, child: heading),
                  ),
                ),
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: SizeChangedLayoutNotifier(
                  child: Padding(
                    key: _composerKey,
                    padding: EdgeInsets.only(bottom: math.max(4, inset)),
                    child: composer,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final state = widget.state;
    final room = state.room;
    if (room == null) {
      return ColoredBox(
        color: BloatTheme.of(context).windowFill,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const BloatMark(size: 64),
              const SizedBox(height: 27),
              Text(
                'A place for your conversations.',
                style: BloatTheme.of(context).text.heading
                    .copyWith(fontWeight: FontWeight.w500, letterSpacing: -.4),
              ),
              const SizedBox(height: 12),
              Text(
                'Choose a room to get started.',
                style: TextStyle(color: colors.secondaryText, fontSize: 13),
              ),
              const SizedBox(height: 28),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  border: Border.all(color: colors.border),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '${desktopShortcutLabel('K')}   Quick switcher',
                  style: TextStyle(fontSize: 11, color: colors.secondaryText),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final composer = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SendQueueBanner(controller: widget.controller, room: room),
        MessageComposer(
          key: ValueKey('composer-${state.draftKey}'),
          focusRequests: widget.composerFocus,
          draftKey: state.draftKey,
          active: widget.visible,
          threadRootId: state.threadRootId,
          controller: widget.controller,
          room: room,
        ),
      ],
    );
    return Column(
      children: [
        if (widget.showHeader)
          BloatChromeSurface(
            role: BloatChromeRole.toolbar,
            child: Container(
              key: const ValueKey('conversation-toolbar'),
              height: math.max(
                44,
                MediaQuery.textScalerOf(context).scale(13) * 1.5 +
                    (!state.isThread && room.topic.isEmpty
                        ? 0
                        : MediaQuery.textScalerOf(context).scale(11) * 1.5) +
                    4,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              color: BloatChromeScope.isMacOSOf(context)
                  ? null
                  : GlassTheme.of(context).palette.material,
              foregroundDecoration: BloatChromeScope.isMacOSOf(context)
                  ? null
                  : BoxDecoration(
                      border: Border(bottom: BorderSide(color: colors.border)),
                    ),
              child: Row(
                children: [
                  if (!state.isThread && room.avatar != null) ...[
                    SizedBox.square(
                      key: const ValueKey('conversation-room-avatar'),
                      dimension: 28,
                      child: roomAvatar(
                        widget.controller,
                        room,
                        size: 28,
                        fallback: const SizedBox.shrink(),
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          state.isThread ? 'Thread' : room.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (state.isThread || room.topic.isNotEmpty)
                          Text(
                            state.isThread ? room.name : room.topic,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.5,
                              color: colors.secondaryText,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    key: const ValueKey('conversation-toolbar-actions'),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!state.isThread &&
                            !room.isSpace &&
                            room.encrypted &&
                            widget.controller.calls?.canJoin == true)
                          CallButton(
                            calls: widget.controller.calls!,
                            roomId: room.id,
                          ),
                        if (!state.isThread &&
                            widget.controller.backend is ReadStateBackend)
                          BloatMenuButton<String>(
                            tooltip: 'Read status',
                            onOpened: () {
                              _restoreReadMenu = widget.controller
                                  .obscureConversation();
                            },
                            onCanceled: _closeReadMenu,
                            icon: const BloatSymbolIcon(
                              BloatSymbol.more,
                              size: 17,
                            ),
                            onSelected: (_) {
                              _closeReadMenu();
                              unawaited(
                                _act(
                                  () => widget.controller.markUnread(room),
                                  failureMessage: 'Could not mark this room unread. Try again.',
                                ),
                              );
                            },
                            itemBuilder: (_) => const [
                              BloatMenuItem(
                                value: 'unread',
                                child: Text('Mark unread for later'),
                              ),
                            ],
                          ),
                        if (!state.isThread &&
                            widget.controller.canUseThreadSidebar)
                          BloatIconButton(
                            tooltip: 'Threads',
                            onPressed: widget.controller.showThreads,
                            icon: const Icon(
                              CupertinoIcons.bubble_left_bubble_right,
                              size: 17,
                            ),
                          ),
                        if (!state.isThread &&
                            widget.controller.backend is CachedSearchBackend)
                          BloatIconButton(
                            tooltip:
                                'Search messages (${desktopShortcutLabel('F')})',
                            onPressed:
                                widget.onSearch ??
                                () => showCachedSearch(
                                  context,
                                  widget.controller,
                                ),
                            icon: const BloatSymbolIcon(
                              BloatSymbol.search,
                              size: 16,
                            ),
                          ),
                        if (!state.isThread)
                          BloatIconButton(
                            tooltip: 'Room details',
                            onPressed: _showDetails,
                            icon: const BloatSymbolIcon(
                              BloatSymbol.info,
                              size: 16,
                            ),
                          ),
                        if (widget.onCloseThread != null)
                          BloatIconButton(
                            tooltip: 'Close thread',
                            onPressed: widget.onCloseThread,
                            icon: const Icon(CupertinoIcons.xmark, size: 16),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: ColoredBox(
            color: BloatChromeScope.isMacOSOf(context)
                ? BloatTheme.of(context).windowFill
                : CupertinoColors.transparent,
            child: Column(
              children: [
                if (widget.mobileHeader == null) ..._callWidgets(),
                ValueListenableBuilder<ConnectionStatus>(
                  valueListenable: widget.controller.connection,
                  builder: (context, status, _) =>
                      status == ConnectionStatus.reconnecting ||
                          status == ConnectionStatus.expired
                      ? Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            vertical: 10,
                            horizontal: 28,
                          ),
                          color: colors.warningSurface.withValues(alpha: .35),
                          child: status == ConnectionStatus.expired
                              ? Row(
                                  children: [
                                    const Expanded(
                                      child: Text(
                                        'Sync is paused. If retrying fails, sign in again.',
                                        style: TextStyle(fontSize: 12),
                                      ),
                                    ),
                                    BloatTextButton(
                                      onPressed:
                                          widget.controller.retryRoomSync,
                                      child: const Text('Retry connection'),
                                    ),
                                  ],
                                )
                              : const Text(
                                  'Reconnecting. Messages will stay queued until sync resumes.',
                                  style: TextStyle(fontSize: 12),
                                ),
                        )
                      : const SizedBox.shrink(),
                ),
                if (state.error != null)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        state.error!,
                        style: TextStyle(color: colors.error, fontSize: 12),
                      ),
                    ),
                  ),
                if (!state.isHistorical && !state.loading)
                  ValueListenableBuilder<MessageRevealRequest?>(
                    valueListenable: widget.controller.messageReveal,
                    builder: (context, request, _) {
                      if (request is! NotificationRevealRequest ||
                          identical(request, _handledReveal) ||
                          state.messages.any(
                            (m) => m.eventId == request.eventId,
                          )) {
                        return const SizedBox.shrink();
                      }
                      return Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                request.preview ??
                                    'Message from an earlier notification',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                            BloatTextButton(
                              onPressed: () => unawaited(
                                widget.controller.showMessageInConversation(
                                  room,
                                  request.eventId,
                                ),
                              ),
                              child: const Text('View in history'),
                            ),
                            BloatIconButton(
                              tooltip: 'Dismiss notification reference',
                              icon: const Icon(CupertinoIcons.xmark, size: 14),
                              onPressed: () =>
                                  widget.controller.messageReveal.value = null,
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                if (_positionUnavailable && state.error == null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.only(left: 20, right: 8),
                    color: colors.mutedSurface,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            state.isHistorical
                                ? 'This message could not be located.'
                                : 'Your previous position is outside the available history.',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        BloatIconButton(
                          tooltip: 'Dismiss',
                          icon: const Icon(CupertinoIcons.xmark, size: 16),
                          onPressed: () => setState(() {
                            _position.unavailable = false;
                            _positionUnavailable = false;
                          }),
                        ),
                      ],
                    ),
                  ),
                if (state.isThread && widget.onCloseThread == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 4,
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          CupertinoIcons.bubble_left_bubble_right,
                          size: 16,
                        ),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text('Thread', style: TextStyle(fontSize: 12)),
                        ),
                        BloatTextButton(
                          onPressed: () => widget.controller.selectRoom(room),
                          child: const Text('Back to room'),
                        ),
                      ],
                    ),
                  ),
                if (state.isHistorical)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 4,
                    ),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final compact = constraints.maxWidth < 560;
                        return Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          children: [
                            const Text(
                              'Message history',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12),
                            ),
                            if (state.canLoadNewer)
                              GlassTooltip(
                                message: 'Load newer messages',
                                child: BloatTextButton(
                                  onPressed:
                                      state.loadingNewer || state.loadingEarlier
                                      ? null
                                      : widget.controller.loadNewer,
                                  child: Text(
                                    state.loadingNewer
                                        ? 'Loading…'
                                        : compact
                                        ? 'Newer'
                                        : 'Load newer messages',
                                  ),
                                ),
                              ),
                            GlassTooltip(
                              message: 'Latest messages',
                              child: BloatTextButton(
                                onPressed: widget.controller.returnToLive,
                                child: Text(
                                  compact ? 'Latest' : 'Latest messages',
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                if (widget.mobileHeader != null)
                  Expanded(child: _mobileTimeline(context, composer))
                else ...[
                  Expanded(
                    child: ColoredBox(
                      color: BloatTheme.of(context).windowFill,
                      child: _buildTimeline(context),
                    ),
                  ),
                  composer,
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}
