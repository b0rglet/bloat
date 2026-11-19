import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:glass/glass.dart' show GlassButtonStyle;

import '../../app/loading_overlay.dart';
import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/media_backend.dart';
import '../../core/media_history.dart';
import '../../core/models.dart';
import '../account/user_verification.dart';
import 'attachment_view.dart';
import 'media_page_gestures.dart';

class MediaHistoryView extends StatefulWidget {
  const MediaHistoryView({
    super.key,
    required this.controller,
    required this.room,
    this.history,
  });
  final ChatController controller;
  final ChatRoom room;
  final MediaHistoryController? history;
  @override
  State<MediaHistoryView> createState() => _MediaHistoryViewState();
}

class _MediaHistoryViewState extends State<MediaHistoryView> {
  late final MediaHistoryController _history;
  bool _previews = false;
  @override
  void initState() {
    super.initState();
    _history =
        widget.history ??
        MediaHistoryController(
          widget.controller.backend as MediaHistoryBackend,
          widget.room.id,
        );
    _history.setVisible(true);
    if (_history.page == null && !_history.loading) {
      unawaited(_history.refresh());
    }
  }

  @override
  void dispose() {
    _history.setVisible(false);
    if (widget.history == null) _history.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _history,
    builder: (context, _) {
      final page = _history.page;
      final theme = BloatTheme.of(context);
      return ColoredBox(
        color: theme.colors.surface,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(8, 6, 9, 6),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: theme.colors.border)),
              ),
              child: Row(
                children: [
                  GlassTooltip(
                    message: 'Image previews',
                    child: Semantics(
                      toggled: _previews,
                      child: BloatButton.icon(
                        style: _previews
                            ? GlassButtonStyle.tinted
                            : GlassButtonStyle.plain,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        onPressed: () => setState(() => _previews = !_previews),
                        icon: Icon(
                          _previews
                              ? CupertinoIcons.eye
                              : CupertinoIcons.eye_slash,
                          size: 15,
                        ),
                        label: const Text('Previews'),
                      ),
                    ),
                  ),
                  const Spacer(),
                  BloatIconButton(
                    tooltip: 'Refresh media',
                    onPressed: _history.loading ? null : _history.refresh,
                    icon: const Icon(CupertinoIcons.arrow_clockwise, size: 16),
                  ),
                ],
              ),
            ),
            Expanded(
              child: BloatLoadingOverlay(
                loading: _history.loading,
                label: 'Loading media',
                child: MediaPageGestures(
                  enabled: !_history.loading,
                  onEarlier: _history.canLoadOlder ? _history.older : null,
                  onNewer: _history.canLoadNewer ? _history.newer : null,
                  child: CustomScrollView(
                    // Empty loading geometry must not clamp and overwrite a
                    // saved offset before this page's media has arrived.
                    key: page == null
                        ? null
                        : PageStorageKey((
                            'media-page',
                            widget.controller.backend.userId,
                            widget.room.id,
                            _history.pageNumber,
                          )),
                    scrollCacheExtent: const ScrollCacheExtent.pixels(0),
                    slivers: [
                      if (_history.error case final error?)
                        SliverToBoxAdapter(
                          child: _MediaNotice(
                            icon: CupertinoIcons.exclamationmark_circle,
                            message: error,
                            error: true,
                            action: BloatTextButton(
                              onPressed: _history.loading
                                  ? null
                                  : _history.retry,
                              child: const Text('Retry loading media'),
                            ),
                          ),
                        ),
                      if (page != null && page.missingKeys > 0)
                        const SliverToBoxAdapter(
                          child: _MediaNotice(
                            icon: CupertinoIcons.lock,
                            message:
                                'Some media is waiting for encryption keys.',
                          ),
                        ),
                      if (page != null && page.skippedItems > 0)
                        SliverToBoxAdapter(
                          child: _MediaNotice(
                            icon: CupertinoIcons.exclamationmark_circle,
                            message: page.skippedItems == 1
                                ? '1 item could not be loaded.'
                                : '${page.skippedItems} items could not be loaded.',
                          ),
                        ),
                      if (page == null && _history.loading)
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: SizedBox.shrink(),
                        )
                      else if (page != null && page.items.isEmpty)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: MediaHistoryEmpty(
                            title: page.skippedItems > 0
                                ? 'No media could be loaded'
                                : _history.canLoadOlder ||
                                      _history.pageNumber > 1
                                ? 'No media on this page'
                                : 'No shared media yet',
                            detail: _history.canLoadOlder
                                ? 'Browse earlier history to find more files and images.'
                                : _history.canLoadNewer
                                ? 'Browse newer history to see shared files and images.'
                                : page.skippedItems > 0
                                ? 'Try refreshing this page.'
                                : 'Files and images shared in this room appear here.',
                          ),
                        )
                      else if (page != null)
                        SliverPadding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          sliver: SliverList.builder(
                            itemCount: page.items.length,
                            itemBuilder: (context, index) {
                              final message = page.items[index];
                              return MediaHistoryTile(
                                onShowSecurityDetails: () =>
                                    showMessageSecurityDetails(
                                      context,
                                      authenticity: message.authenticity,
                                      senderId: message.senderId,
                                      backend: widget.controller.accountBackend,
                                      controller: widget.controller,
                                    ),
                                key: ValueKey((
                                  message.eventId,
                                  _history.revision,
                                )),
                                message: message,
                                autoPreview: _previews,
                                load: widget.controller.backend is MediaBackend
                                    ? () => downloadMessageAttachment(
                                        widget.controller.backend
                                            as MediaBackend,
                                        widget.room.id,
                                        message,
                                        eventId: true,
                                      )
                                    : null,
                                stream:
                                    widget.controller.backend
                                        is MediaTransferBackend
                                    ? () =>
                                          (widget.controller.backend
                                                  as MediaTransferBackend)
                                              .downloadAttachmentStream(
                                                widget.room.id,
                                                message.eventId!,
                                                message
                                                    .attachment!
                                                    .contentRevision,
                                              )
                                    : null,
                                onShowMessage: message.eventId == null
                                    ? null
                                    : () {
                                        final root = message.threadRootId;
                                        if (root != null &&
                                            root != message.eventId) {
                                          unawaited(
                                            widget.controller.openThread(
                                              widget.room,
                                              root,
                                              eventId: message.eventId,
                                            ),
                                          );
                                        } else {
                                          unawaited(
                                            widget.controller
                                                .showMessageInConversation(
                                                  widget.room,
                                                  message.eventId!,
                                                ),
                                          );
                                        }
                                      },
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (page != null)
              Container(
                padding: const EdgeInsets.fromLTRB(6, 7, 9, 7),
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: theme.colors.border)),
                ),
                child: Row(
                  children: [
                    BloatTextButton(
                      onPressed: _history.loading || _history.pageNumber == 1
                          ? null
                          : _history.newest,
                      child: const Text('Newest'),
                    ),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          'Page ${_history.pageNumber}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.text.small,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    BloatIconButton(
                      tooltip: 'Newer',
                      onPressed: _history.loading || !_history.canLoadNewer
                          ? null
                          : _history.newer,
                      icon: const Icon(CupertinoIcons.chevron_left, size: 15),
                    ),
                    BloatIconButton(
                      tooltip: 'Earlier',
                      onPressed: _history.loading || !_history.canLoadOlder
                          ? null
                          : _history.older,
                      icon: const Icon(CupertinoIcons.chevron_right, size: 15),
                    ),
                  ],
                ),
              ),
          ],
        ),
      );
    },
  );
}

/// One presentation for paginated media and the loaded-history fallback.
class MediaHistoryTile extends StatelessWidget {
  const MediaHistoryTile({
    super.key,
    required this.message,
    required this.load,
    this.stream,
    this.onShowMessage,
    this.onShowSecurityDetails,
    this.autoPreview = false,
  });
  final ChatMessage message;
  final Future<Uint8List> Function()? load;
  final Stream<Uint8List> Function()? stream;
  final VoidCallback? onShowMessage;
  final VoidCallback? onShowSecurityDetails;
  final bool autoPreview;

  @override
  Widget build(BuildContext context) {
    final timestamp = message.timestampKnown
        ? bloatTimestamp(context, message.timestamp)
        : 'Unknown time';
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: BloatTheme.of(context).colors.border.withValues(alpha: .5),
          ),
        ),
      ),
      child: AttachmentView.sidebar(
        attachment: message.attachment!,
        status: message.status,
        attribution:
            '${message.senderName}${message.threadRootId != null ? ' · Thread' : ''}',
        timestampLabel: timestamp,
        warning: message.authenticity.warning,
        onShowSecurityDetails: onShowSecurityDetails,
        autoPreview: autoPreview,
        load: load,
        stream: stream,
        onShowMessage: onShowMessage,
      ),
    );
  }
}

class MediaHistoryEmpty extends StatelessWidget {
  const MediaHistoryEmpty({
    super.key,
    required this.title,
    required this.detail,
  });
  final String title, detail;
  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              CupertinoIcons.photo_on_rectangle,
              size: 32,
              color: theme.colors.secondaryText,
            ),
            const SizedBox(height: 12),
            Text(title, textAlign: TextAlign.center, style: theme.text.title),
            const SizedBox(height: 6),
            Text(detail, textAlign: TextAlign.center, style: theme.text.small),
          ],
        ),
      ),
    );
  }
}

class _MediaNotice extends StatelessWidget {
  const _MediaNotice({
    required this.icon,
    required this.message,
    this.action,
    this.error = false,
  });
  final IconData icon;
  final String message;
  final Widget? action;
  final bool error;
  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final color = error ? theme.colors.error : theme.colors.secondaryText;
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(14, 12, 14, 0),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: error ? theme.colors.errorSurface : theme.colors.mutedSurface,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 16, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    message,
                    style: theme.text.small.copyWith(color: color),
                  ),
                ),
              ],
            ),
            if (action != null)
              Padding(padding: const EdgeInsets.only(top: 4), child: action),
          ],
        ),
      ),
    );
  }
}
