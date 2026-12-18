import '../../app/column_resize_handle.dart';
import '../../app/native_widgets.dart';

import 'timeline_layout.dart';

class UsernameColumnHandle extends StatelessWidget {
  const UsernameColumnHandle({
    super.key,
    required this.width,
    required this.maxWidth,
    required this.onResize,
    required this.onReset,
  });

  final double width;
  final double maxWidth;
  final ValueChanged<double> onResize;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) => ColumnResizeHandle(
    label: 'Username column width',
    width: width,
    minWidth: TimelineLayout.minUsernameWidth,
    maxWidth: maxWidth,
    onResize: onResize,
    onReset: onReset,
    lineColor: BloatTheme.of(context).colors.border.withValues(alpha: .35),
  );
}
