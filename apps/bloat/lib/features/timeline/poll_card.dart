import 'package:flutter/foundation.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';

/// Selection is a local draft; all counts and accepted votes come from the SDK.
class PollCard extends StatefulWidget {
  const PollCard({
    super.key,
    required this.controller,
    required this.roomId,
    required this.message,
  });
  final ChatController controller;
  final String roomId;
  final ChatMessage message;
  @override
  State<PollCard> createState() => _PollCardState();
}

class _PollCardState extends State<PollCard> {
  late Set<String> _selection = _accepted;
  bool _dirty = false, _busy = false;
  String? _error;
  ChatPoll get _poll => widget.message.poll!;
  Set<String> get _accepted =>
      _poll.answers.where((a) => a.selected).map((a) => a.id).toSet();

  @override
  void didUpdateWidget(covariant PollCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id || !_dirty || _poll.closed) {
      _selection = _accepted;
      _dirty = false;
    } else {
      _selection.retainAll(_poll.answers.map((a) => a.id));
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (mounted) {
        setState(() {
          _dirty = false;
          _selection = _accepted;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not update this poll. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.controller.messageRequests,
    builder: (context, requests, _) {
      final colors = BloatTheme.of(context).colors;
      final pending = widget.message.pendingChanges
          .where((c) => c.kind == 'vote' || c.kind == 'poll closure')
          .toList();
      final enabled =
          widget.controller.canUsePolls &&
          widget.controller.acceptingSends &&
          !_busy &&
          !requests.contains('${widget.roomId}|${widget.message.id}') &&
          pending.isEmpty;
      final canVote = enabled && _poll.canVote;
      return Container(
        key: ValueKey('poll-${widget.message.id}'),
        constraints: const BoxConstraints(maxWidth: 460),
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colors.mutedSurface,
          border: Border.all(color: colors.border),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _poll.question,
              style: TextStyle(
                fontSize: BloatTheme.of(context).chat.fontSize,
                fontWeight: FontWeight.w600,
                color: colors.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _poll.closed
                  ? 'Poll closed'
                  : _poll.maxSelections == 1
                  ? 'Choose one answer'
                  : 'Choose up to ${_poll.maxSelections} answers',
              style: BloatTheme.of(context).text.small,
            ),
            if (_poll.edited)
              Text('Edited', style: BloatTheme.of(context).text.small),
            const SizedBox(height: 8),
            for (final answer in _poll.answers)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Semantics(
                  selected: _selection.contains(answer.id),
                  child: CupertinoButton(
                    key: ValueKey('poll-answer-${answer.id}'),
                    minimumSize: const Size(0, 32),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 6,
                    ),
                    onPressed: !canVote
                        ? null
                        : () => setState(() {
                            if (_selection.contains(answer.id)) {
                              _selection.remove(answer.id);
                            } else if (_poll.maxSelections == 1) {
                              _selection = {answer.id};
                            } else if (_selection.length <
                                _poll.maxSelections) {
                              _selection.add(answer.id);
                            }
                            _dirty = true;
                          }),
                    child: DefaultSelectionStyle.merge(
                      mouseCursor: MouseCursor.defer,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            _selection.contains(answer.id)
                                ? CupertinoIcons.checkmark_circle_fill
                                : CupertinoIcons.circle,
                            size: 17,
                            color: _selection.contains(answer.id)
                                ? colors.accent
                                : colors.secondaryText,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              answer.text,
                              style: TextStyle(
                                fontSize: 13,
                                color: colors.text,
                              ),
                            ),
                          ),
                          if (_poll.resultsVisible) ...[
                            const SizedBox(width: 8),
                            Text(
                              '${answer.votes}',
                              semanticsLabel: '${answer.votes} votes',
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.secondaryText,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            Text(
              _poll.resultsVisible
                  ? '${_poll.totalVoters} ${_poll.totalVoters == 1 ? 'voter' : 'voters'}'
                  : 'Results hidden until the poll closes',
              style: BloatTheme.of(context).text.small,
            ),
            if (!_poll.closed && (_poll.canVote || _poll.canEnd))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (_poll.canVote)
                      BloatSecondaryButton(
                        onPressed:
                            canVote &&
                                _selection.isNotEmpty &&
                                !setEquals(_selection, _accepted)
                            ? () => _run(
                                () => widget.controller.votePoll(
                                  widget.roomId,
                                  widget.message,
                                  _selection.toList(),
                                ),
                              )
                            : null,
                        child: Text(_accepted.isEmpty ? 'Vote' : 'Update vote'),
                      ),
                    if (_poll.canVote && _accepted.isNotEmpty)
                      BloatTextButton(
                        onPressed: canVote
                            ? () => _run(
                                () => widget.controller.votePoll(
                                  widget.roomId,
                                  widget.message,
                                  const [],
                                ),
                              )
                            : null,
                        child: const Text('Withdraw vote'),
                      ),
                    if (_poll.canEnd)
                      BloatTextButton(
                        onPressed: enabled
                            ? () => _run(
                                () => widget.controller.endPoll(
                                  widget.roomId,
                                  widget.message,
                                ),
                              )
                            : null,
                        child: const Text('Close poll'),
                      ),
                  ],
                ),
              ),
            for (final change in pending)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${change.kind == 'vote' ? 'Vote' : 'Poll closure'} ${change.failed ? 'failed' : 'queued'}',
                      style: TextStyle(
                        fontSize: 12,
                        color: change.failed
                            ? colors.error
                            : colors.secondaryText,
                      ),
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        if (change.failed && change.canRetry)
                          BloatTextButton(
                            onPressed: _busy
                                ? null
                                : () => _run(
                                    () => widget.controller.retryMessage(
                                      widget.roomId,
                                      change.transactionId,
                                    ),
                                  ),
                            child: Text('Retry ${change.kind}'),
                          ),
                        BloatTextButton(
                          onPressed: _busy
                              ? null
                              : () => _run(
                                  () => widget.controller.cancelMessage(
                                    widget.roomId,
                                    change.transactionId,
                                  ),
                                ),
                          child: Text('Cancel ${change.kind}'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (_error != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  _error!,
                  style: TextStyle(color: colors.error, fontSize: 12),
                ),
              ),
          ],
        ),
      );
    },
  );
}
