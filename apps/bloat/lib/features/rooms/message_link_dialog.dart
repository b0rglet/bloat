import '../../app/glass_widgets.dart';

import '../../app/native_widgets.dart';

import '../../core/chat_controller.dart';
import '../../core/models.dart';

Future<void> showMessageLinkDialog(
  BuildContext context,
  ChatController controller, {
  VoidCallback? onOpened,
}) async {
  final reveal = controller.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      builder: (_) => _MessageLinkDialog(controller, onOpened),
    );
  } finally {
    reveal();
  }
}

class _MessageLinkDialog extends StatefulWidget {
  const _MessageLinkDialog(this.controller, this.onOpened);
  final ChatController controller;
  final VoidCallback? onOpened;
  @override
  State<_MessageLinkDialog> createState() => _MessageLinkDialogState();
}

class _MessageLinkDialogState extends State<_MessageLinkDialog> {
  final _input = TextEditingController();
  bool _busy = false;
  String? _error;
  Future<void> _open() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final route = ModalRoute.of(context);
    try {
      await widget.controller.openMessageLink(
        _input.text,
        isCurrent: () => mounted && route?.isCurrent == true,
      );
      if (mounted && route?.isCurrent == true) {
        widget.onOpened?.call();
        Navigator.pop(context);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ChatFailure
              ? error.message
              : 'Could not open this message.';
        });
      }
    } finally {
      // Covering this route can cancel navigation without throwing an error.
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Open a Matrix message link'),
    content: SizedBox(
      width: 440,
      child: BloatTextField(
        controller: _input,
        autofocus: true,
        enabled: !_busy,
        label: 'Message link',
        placeholder: 'https://matrix.to/#/…',
        error: _error,
        onSubmitted: (_) => _open(),
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      BloatButton(
        onPressed: _busy ? null : _open,
        child: Text(_busy ? 'Opening…' : 'Open message'),
      ),
    ],
  );
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }
}
