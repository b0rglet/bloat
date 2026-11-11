import 'native_widgets.dart';
import 'glass_widgets.dart';

/// A compact security-details action with a hover reason and accessible label,
/// without adding a line to every message.
class MessageWarningIcon extends StatelessWidget {
  const MessageWarningIcon({super.key, required this.message, this.onPressed});

  final String message;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    void activate() {
      if (onPressed case final callback?) {
        callback();
        return;
      }
      showBloatDialog<void>(
        context: context,
        builder: (context) => BloatDialog(
          title: const Text('Message security'),
          content: Text(message),
          actions: [
            BloatTextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Done'),
            ),
          ],
        ),
      );
    }

    return Semantics(
      label: message,
      button: true,
      onTap: activate,
      child: ExcludeSemantics(
        child: GlassTooltip(
          message: message,
          excludeFromSemantics: true,
          child: CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            minimumSize: Size.zero,
            onPressed: activate,
            child: Icon(
              CupertinoIcons.exclamationmark_triangle,
              size: 14,
              color: BloatTheme.of(context).colors.error,
            ),
          ),
        ),
      ),
    );
  }
}
