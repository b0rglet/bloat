import 'native_widgets.dart';

/// Keeps the content in place while indicating work over its viewport.
class BloatLoadingOverlay extends StatelessWidget {
  const BloatLoadingOverlay({
    super.key,
    required this.loading,
    required this.child,
    this.label = 'Loading',
  });

  final bool loading;
  final Widget child;
  final String label;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.passthrough,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: child,
      ),
      if (loading)
        Positioned.fill(
          child: IgnorePointer(
            child: Center(
              child: Semantics(
                label: label,
                liveRegion: true,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: BloatTheme.of(context).colors.surface,
                    border: Border.all(
                      color: BloatTheme.of(context).colors.border,
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Padding(
                    padding: EdgeInsets.all(12),
                    child: BloatActivityIndicator(radius: 10),
                  ),
                ),
              ),
            ),
          ),
        ),
    ],
  );
}
