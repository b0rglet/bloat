import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/time_mentions.dart';

/// [time] as the reader's clock shows times: 24-hour or with AM and PM.
String readerClock(BuildContext context, ClockTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  final seconds = time.second == 0 ? '' : ':${two(time.second)}';
  if (bloatUses24HourTime(context)) {
    return '${two(time.hour)}:${two(time.minute)}$seconds';
  }
  final labels = CupertinoLocalizations.of(context);
  final hour = time.hour % 12 == 0 ? 12 : time.hour % 12;
  final meridiem = time.hour < 12
      ? labels.anteMeridiemAbbreviation
      : labels.postMeridiemAbbreviation;
  return '$hour:${two(time.minute)}$seconds $meridiem';
}

/// The note after a stated time with what it is in the reader's zone. Its
/// tooltip, or a dialog when tapped, gives UTC and the offset used. It is not
/// part of the message, so selections and copies leave it out.
class TimeNote extends StatelessWidget {
  const TimeNote({super.key, required this.time, required this.style});

  final StatedTime time;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final description = describeStatedTime(
      time,
      clock: (value) => readerClock(context, value),
      now: DateTime.now(),
    );
    void open() => showBloatDialog<void>(
      context: context,
      builder: (context) => BloatDialog(
        title: const Text('Time'),
        content: Text(description.details),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
    return SelectionContainer.disabled(
      child: Semantics(
        label: '${description.note}. ${description.details}',
        button: true,
        onTap: open,
        child: ExcludeSemantics(
          child: GlassTooltip(
            message: description.details,
            excludeFromSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: open,
                child: Text(' (${description.note})', style: style),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
