import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import 'image_compression.dart';

typedef CompressImagesChoice = ({bool compress, bool remember});

/// Asks whether to compress the images about to be sent. Null means cancel.
class CompressImagesDialog extends StatefulWidget {
  const CompressImagesDialog({super.key, required this.count});

  final int count;

  @override
  State<CompressImagesDialog> createState() => _CompressImagesDialogState();
}

class _CompressImagesDialogState extends State<CompressImagesDialog> {
  bool _remember = false;

  void _choose(bool compress) => Navigator.pop<CompressImagesChoice>(context, (
    compress: compress,
    remember: _remember,
  ));

  @override
  Widget build(BuildContext context) {
    final one = widget.count == 1;
    return BloatDialog(
      scrollable: true,
      title: Text(one ? 'Compress this image?' : 'Compress these images?'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Compressing scales ${one ? 'it' : 'them'} to at most '
              '$compressedImageMaxEdge pixels on the longest side and removes '
              'metadata such as location. If an image can’t be compressed, '
              'Bloat will ask before sending the original.',
            ),
            const SizedBox(height: 16),
            BloatSwitchTile(
              key: const ValueKey('compress-images-remember'),
              dense: true,
              title: const Text('Don’t ask again'),
              subtitle: const Text(
                'Use this choice from now on. Change it in Settings → '
                'Appearance → Messages.',
              ),
              value: _remember,
              onChanged: (value) => setState(() => _remember = value),
            ),
          ],
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        BloatButton(
          key: const ValueKey('send-original-images'),
          style: GlassButtonStyle.tinted,
          autofocus: true,
          onPressed: () => _choose(false),
          child: const Text('Send original'),
        ),
        BloatButton(
          key: const ValueKey('send-compressed-images'),
          onPressed: () => _choose(true),
          child: const Text('Compress'),
        ),
      ],
    );
  }
}

class SendOriginalDialog extends StatelessWidget {
  const SendOriginalDialog({super.key, required this.name});

  final String name;

  @override
  Widget build(BuildContext context) => BloatDialog(
    scrollable: true,
    title: const Text('Send the original image?'),
    content: SizedBox(
      width: 400,
      child: Text(
        'Bloat couldn’t make a smaller copy of “$name”. '
        'The original may include metadata such as your location.',
      ),
    ),
    actions: [
      BloatButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Cancel'),
      ),
      BloatButton(
        key: const ValueKey('confirm-send-original'),
        style: GlassButtonStyle.tinted,
        onPressed: () => Navigator.pop(context, true),
        child: const Text('Send original'),
      ),
    ],
  );
}
