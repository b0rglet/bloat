import 'dart:async';

import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/thread_names.dart';

class ThreadNameBuilder extends StatefulWidget {
  const ThreadNameBuilder({
    super.key,
    required this.names,
    required this.roomId,
    required this.rootId,
    required this.builder,
    this.active = true,
  });
  final ThreadNamesController names;
  final String? roomId, rootId;
  final bool active;
  final Widget Function(BuildContext, ThreadName) builder;

  @override
  State<ThreadNameBuilder> createState() => _ThreadNameBuilderState();
}

class _ThreadNameBuilderState extends State<ThreadNameBuilder> {
  VoidCallback? _release;
  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  void _subscribe() {
    widget.names.addListener(_changed);
    if (widget.active && widget.roomId != null && widget.rootId != null) {
      _release = widget.names.retain(widget.roomId!, widget.rootId!);
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(ThreadNameBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.names != widget.names ||
        oldWidget.roomId != widget.roomId ||
        oldWidget.rootId != widget.rootId ||
        oldWidget.active != widget.active) {
      oldWidget.names.removeListener(_changed);
      _release?.call();
      _release = null;
      _subscribe();
    }
  }

  @override
  void dispose() {
    widget.names.removeListener(_changed);
    _release?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(
    context,
    widget.active && widget.roomId != null && widget.rootId != null
        ? widget.names.state(widget.roomId!, widget.rootId!)
        : const ThreadName(),
  );
}

Future<void> showThreadNameDialog(
  BuildContext context,
  ChatController controller,
  String room,
  String root,
) async {
  final reveal = controller.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ThreadNameDialog(
        names: controller.threadNames,
        room: room,
        root: root,
      ),
    );
  } finally {
    reveal();
  }
}

class _ThreadNameDialog extends StatefulWidget {
  const _ThreadNameDialog({
    required this.names,
    required this.room,
    required this.root,
  });
  final ThreadNamesController names;
  final String room, root;
  @override
  State<_ThreadNameDialog> createState() => _ThreadNameDialogState();
}

class _ThreadNameDialogState extends State<_ThreadNameDialog> {
  late final _input = TextEditingController(
    text: widget.names.state(widget.room, widget.root).name ?? '',
  );
  bool _busy = false;
  String? _error;
  bool _edited = false;
  String? _displayedName;
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _run(
    Future<void> Function() action, {
    bool close = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final navigator = Navigator.of(context), route = ModalRoute.of(context);
    try {
      await action();
      if (mounted && close) {
        if (route?.isCurrent == true) {
          navigator.pop();
        } else if (route?.isActive == true) {
          navigator.removeRoute(route!);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not change the thread name. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ThreadNameBuilder(
    names: widget.names,
    roomId: widget.room,
    rootId: widget.root,
    builder: (context, state) {
      final enabled = widget.names.enabled;
      final queued = state.pendingName != null;
      final canSave = enabled && state.canRename && !queued && !_busy;
      if (!_edited && state.error == null && state.name != _displayedName) {
        _displayedName = state.name;
        _input.text = state.name ?? '';
      }
      return PopScope(
        canPop: !_busy,
        child: BloatDialog(
          title: const Text('Thread name'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BloatTextField(
                  key: const ValueKey('thread-name-input'),
                  controller: _input,
                  enabled: canSave,
                  onChanged: (_) => _edited = true,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  placeholder: 'Name this thread',
                  onSubmitted: canSave
                      ? (_) => unawaited(
                          _run(
                            () => widget.names.rename(
                              widget.room,
                              widget.root,
                              _input.text,
                            ),
                            close: true,
                          ),
                        )
                      : null,
                ),
                const SizedBox(height: 12),
                const Text(
                  'Up to 100 characters. Leave empty to use the original message preview.',
                ),
                if (!enabled) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Thread names are disabled in Experimental settings.',
                  ),
                ],
                if (state.error != null) ...[
                  const SizedBox(height: 12),
                  Text(state.error!),
                  BloatTextButton(
                    onPressed: _busy || !enabled
                        ? null
                        : () => widget.names.refresh(widget.room, widget.root),
                    child: const Text('Reload name'),
                  ),
                ],
                if (queued) ...[
                  const SizedBox(height: 12),
                  Text(
                    state.sendFailed
                        ? 'The name could not be sent.'
                        : 'Thread name queued…',
                  ),
                  Text(
                    state.pendingName!.isEmpty
                        ? 'Clear name'
                        : state.pendingName!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Wrap(
                    spacing: 12,
                    children: [
                      if (state.sendFailed)
                        BloatTextButton(
                          onPressed: _busy || !enabled
                              ? null
                              : () => unawaited(
                                  _run(
                                    () => widget.names.updateSend(
                                      widget.room,
                                      widget.root,
                                      retry: true,
                                    ),
                                  ),
                                ),
                          child: const Text('Retry sending'),
                        ),
                      BloatTextButton(
                        onPressed: _busy || !enabled
                            ? null
                            : () => unawaited(
                                _run(
                                  () => widget.names.updateSend(
                                    widget.room,
                                    widget.root,
                                    retry: false,
                                  ),
                                ),
                              ),
                        child: const Text('Cancel queued name'),
                      ),
                    ],
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(
                      color: BloatTheme.of(context).colors.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            BloatButton(
              onPressed: _busy ? null : () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            BloatButton(
              key: const ValueKey('save-thread-name'),
              onPressed: canSave
                  ? () => unawaited(
                      _run(
                        () => widget.names.rename(
                          widget.room,
                          widget.root,
                          _input.text,
                        ),
                        close: true,
                      ),
                    )
                  : null,
              child: _busy
                  ? const BloatActivityIndicator()
                  : const Text('Save'),
            ),
          ],
        ),
      );
    },
  );
}
