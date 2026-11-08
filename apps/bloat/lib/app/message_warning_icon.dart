import 'native_widgets.dart';

/// A compact message warning whose full reason remains available on hover and
/// to assistive technology without adding a line to every message.
class MessageWarningIcon extends StatelessWidget {
  const MessageWarningIcon({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Semantics(
    label: message,
    image: true,
    child: ExcludeSemantics(
      child: GlassTooltip(
        message: message,
        excludeFromSemantics: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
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
