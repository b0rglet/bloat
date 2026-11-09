import 'dart:convert';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';

Future<void> showPollDialog(
  BuildContext context,
  ChatController controller,
  String roomId, {
  String? threadRootId,
}) async {
  controller.recordComposerInteraction();
  final reveal = controller.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PollDialog(
        controller: controller,
        roomId: roomId,
        threadRootId: threadRootId,
      ),
    );
  } finally {
    reveal();
  }
}

class PollDialog extends StatefulWidget {
  const PollDialog({
    super.key,
    required this.controller,
    required this.roomId,
    this.threadRootId,
  });
  final ChatController controller;
  final String roomId;
  final String? threadRootId;
  @override
  State<PollDialog> createState() => _PollDialogState();
}

class _PollDialogState extends State<PollDialog> {
  final _question = TextEditingController();
  final _answers = [TextEditingController(), TextEditingController()];
  bool _multiple = false, _hidden = false, _busy = false;
  String? _error;

  Future<void> _create() async {
    if (_busy) return;
    final question = _question.text.trim();
    final answers = _answers.map((c) => c.text.trim()).toList();
    if (question.isEmpty ||
        utf8.encode(question).length > 1024 ||
        answers.any((a) => a.isEmpty || utf8.encode(a).length > 256) ||
        answers.toSet().length != answers.length) {
      setState(
        () => _error = 'Enter a question and distinct, nonempty answers. Shorten any text that is too long.',
      );
      return;
    }
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.createPoll(
        widget.roomId,
        question,
        answers,
        maxSelections: _multiple ? answers.length : 1,
        hideResults: _hidden,
        threadRootId: widget.threadRootId,
      );
      if (mounted) {
        // About can cover the poll while creation is pending.
        if (route?.isCurrent == true) {
          navigator.pop();
        } else if (route?.isActive == true) {
          navigator.removeRoute(route!);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error is ChatFailure ? error.message : 'Could not create the poll. Your question and answers have been kept.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: BloatDialog(
      title: const Text('Create a poll'),
      scrollable: true,
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BloatTextField(
              key: const ValueKey('poll-question'),
              controller: _question,
              autofocus: true,
              enabled: !_busy,
              label: 'Question',
              maxLength: 1024,
              maxLines: 3,
              minLines: 1,
              placeholder: 'What would you like to ask?',
            ),
            const SizedBox(height: 12),
            for (final (index, answer) in _answers.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: BloatTextField(
                        key: ObjectKey(answer),
                        controller: answer,
                        enabled: !_busy,
                        label: 'Answer ${index + 1}',
                        maxLength: 256,
                      ),
                    ),
                    if (_answers.length > 2)
                      BloatIconButton(
                        tooltip: 'Remove answer ${index + 1}',
                        onPressed: _busy
                            ? null
                            : () {
                                setState(() => _answers.remove(answer));
                                // Dispose after the removed field has detached its listeners.
                                WidgetsBinding.instance.addPostFrameCallback(
                                  (_) => answer.dispose(),
                                );
                              },
                        icon: const Icon(CupertinoIcons.minus_circle, size: 18),
                      ),
                  ],
                ),
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: BloatTextButton.icon(
                onPressed: _busy || _answers.length == 20
                    ? null
                    : () =>
                          setState(() => _answers.add(TextEditingController())),
                icon: const Icon(CupertinoIcons.add, size: 16),
                label: const Text('Add answer'),
              ),
            ),
            BloatCheckboxTile(
              value: _multiple,
              title: const Text('Allow multiple answers'),
              onChanged: _busy ? null : (v) => setState(() => _multiple = v!),
            ),
            BloatCheckboxTile(
              value: _hidden,
              title: const Text('Hide results until the poll closes'),
              onChanged: _busy ? null : (v) => setState(() => _hidden = v!),
            ),
            const SizedBox(height: 8),
            Text(
              'Votes are linked to Matrix accounts. You can close your poll at any time.',
              style: BloatTheme.of(context).text.small,
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: BloatTheme.of(context).colors.error,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        BloatButton(
          onPressed: _busy ? null : _create,
          child: Text(_busy ? 'Creating…' : 'Create poll'),
        ),
      ],
    ),
  );

  @override
  void dispose() {
    _question.dispose();
    for (final answer in _answers) {
      answer.dispose();
    }
    super.dispose();
  }
}
