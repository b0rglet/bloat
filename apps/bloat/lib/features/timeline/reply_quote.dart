import 'dart:async';

import 'package:flutter/services.dart';

import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../account/user_verification.dart';
import '../media/attachment_view.dart';

class ReplyQuote extends StatefulWidget {
  const ReplyQuote({
    super.key,
    required this.reply,
    required this.messageId,
    required this.room,
    required this.backend,
    required this.controller,
    required this.onJump,
    required this.load,
  });
  final ReplyPreview reply;
  final String messageId;
  final String? room;
  final Object? backend;
  final ChatController? controller;
  final VoidCallback? onJump;
  final Future<void> Function()? load;

  @override
  State<ReplyQuote> createState() => _ReplyQuoteState();
}

class _ReplyQuoteState extends State<ReplyQuote> {
  bool _loading = false;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(ReplyQuote oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.reply.unavailable || oldWidget.load == null) _scheduleLoad();
  }

  void _scheduleLoad() {
    if (widget.reply.unavailable && widget.load != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.reply.unavailable) unawaited(_load());
      });
    }
  }

  Future<void> _load() async {
    final load = widget.load;
    if (load == null || _loading) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      await load();
    } catch (error) {
      if (mounted) {
        _loadError = error is ChatFailure
            ? error.message
            : 'Could not load the original message.';
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final reply = widget.reply, theme = BloatTheme.of(context);
    final colors = theme.colors;
    final sender = reply.senderName.isEmpty ? reply.senderId : reply.senderName;
    final thumbnail = quotedImageFor(
      widget.backend,
      widget.room,
      reply.eventId,
      reply.image,
      autoPreview: theme.preferences.showInlineImages,
    );
    final jump = widget.onJump;
    final text = _ReplyNavigation(
      onActivate:
          jump ?? (reply.unavailable && widget.load != null ? _load : null),
      label: jump == null ? 'Load replied message' : 'Go to replied message',
      child: Padding(
        key: ValueKey('reply-preview-${widget.messageId}'),
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Flexible(
                  child: GlassTooltip(
                    message: reply.senderId.isEmpty
                        ? 'Original message'
                        : reply.senderId,
                    excludeFromSemantics: true,
                    child: Text(
                      sender.isEmpty
                          ? 'In reply to an earlier message'
                          : 'In reply to $sender',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.text.small.copyWith(
                        color: colors.accent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                if (reply.authenticity.warning case final warning?) ...[
                  const SizedBox(width: 4),
                  MessageWarningIcon(
                    message: warning,
                    onPressed: () => showMessageSecurityDetails(
                      context,
                      authenticity: reply.authenticity,
                      senderId: reply.senderId,
                      backend: widget.controller?.accountBackend,
                      controller: widget.controller,
                    ),
                  ),
                ],
              ],
            ),
            Text(
              reply.unavailable
                  ? (_loading
                        ? 'Loading original message…'
                        : _loadError ?? 'Original message unavailable')
                  : reply.emote && sender.isNotEmpty
                  ? '* $sender ${reply.body}'
                  : reply.body,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: (theme.chat.fontSize - 1).clamp(11, 21),
                color: colors.secondaryText,
              ),
            ),
          ],
        ),
      ),
    );
    return Container(
      constraints: const BoxConstraints(maxWidth: 500),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: colors.accent, width: 2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (thumbnail == null)
            text
          else
            LayoutBuilder(
              builder: (context, constraints) => constraints.maxWidth < 200
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [text, thumbnail],
                    )
                  : Row(
                      children: [
                        SizedBox(
                          width: theme.preferences.showInlineImages ? 96 : 36,
                          child: thumbnail,
                        ),
                        const SizedBox(width: 8),
                        Expanded(child: text),
                      ],
                    ),
            ),
          if (reply.unavailable &&
              !_loading &&
              widget.load != null &&
              jump != null)
            Align(
              alignment: Alignment.centerLeft,
              child: BloatTextButton(
                onPressed: _load,
                child: const Text('Retry quote'),
              ),
            ),
        ],
      ),
    );
  }
}

/// Adds keyboard navigation without replacing the quote's selectable content
/// or changing the tap/drag recognizers used by the surrounding selection area.
class _ReplyNavigation extends StatefulWidget {
  const _ReplyNavigation({
    required this.onActivate,
    required this.label,
    required this.child,
  });
  final VoidCallback? onActivate;
  final String label;
  final Widget child;

  @override
  State<_ReplyNavigation> createState() => _ReplyNavigationState();
}

class _ReplyNavigationState extends State<_ReplyNavigation> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final activate = widget.onActivate;
    return Focus(
      debugLabel: 'Replied message',
      canRequestFocus: activate != null,
      onFocusChange: (value) => setState(() => _focused = value),
      onKeyEvent: (_, event) {
        final keyboard = HardwareKeyboard.instance;
        if (activate == null ||
            keyboard.isMetaPressed ||
            keyboard.isControlPressed ||
            keyboard.isAltPressed ||
            keyboard.isShiftPressed ||
            (event.logicalKey != LogicalKeyboardKey.enter &&
                event.logicalKey != LogicalKeyboardKey.space) ||
            event is KeyUpEvent) {
          return KeyEventResult.ignored;
        }
        if (event is KeyDownEvent) activate();
        return KeyEventResult.handled;
      },
      child: Semantics(
        button: activate == null ? null : true,
        label: activate == null ? null : widget.label,
        onTap: activate,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3),
            border: activate != null && _focused
                ? Border.all(
                    color: BloatTheme.of(context).colors.accent,
                    width: 2,
                  )
                : null,
          ),
          child: MouseRegion(
            cursor: activate == null
                ? MouseCursor.defer
                : SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: activate,
              child: activate == null
                  ? widget.child
                  : DefaultSelectionStyle.merge(
                      mouseCursor: MouseCursor.defer,
                      child: widget.child,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
