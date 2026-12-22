import 'glass_widgets.dart';
import 'native_widgets.dart';

class BetaNoticeDialog extends StatefulWidget {
  const BetaNoticeDialog({super.key});

  @override
  State<BetaNoticeDialog> createState() => _BetaNoticeDialogState();
}

class _BetaNoticeDialogState extends State<BetaNoticeDialog> {
  bool _hide = false;

  @override
  Widget build(BuildContext context) => BloatDialog(
    scrollable: true,
    title: Row(
      children: [
        Icon(
          CupertinoIcons.exclamationmark_triangle,
          color: BloatTheme.of(context).colors.accent,
          size: 20,
        ),
        const SizedBox(width: 10),
        const Flexible(child: Text('Bloat is in beta')),
      ],
    ),
    content: SizedBox(
      width: 400,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'The stable release will use a different app ID. On sandboxed '
            'systems, it won’t share this beta’s data folder.',
          ),
          const SizedBox(height: 12),
          const Text(
            'When you switch, you’ll need to sign in again. Save any drafts '
            'you want to keep and have your Matrix recovery key ready.',
          ),
          const SizedBox(height: 16),
          BloatSwitchTile(
            dense: true,
            title: const Text('Don’t show again'),
            value: _hide,
            onChanged: (value) => setState(() => _hide = value),
          ),
        ],
      ),
    ),
    actions: [
      BloatButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context, _hide),
        child: const Text('Continue'),
      ),
    ],
  );
}
