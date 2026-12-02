import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';

import '../../app/theme.dart';
import '../../app/timestamps.dart';
import '../../platform/mobile_platform.dart';

/// Shared by conversations so changing rooms does not reset the name column.
class TimelineLayout extends ChangeNotifier {
  static const defaultUsernameWidth = 144.0;
  static const minUsernameWidth = 72.0;
  static const maxUsernameWidth = 320.0;
  static const horizontalPadding = 16.0;
  static const verticalPadding = 16.0;
  static const separatorWidth = 14.0;
  static const messageRightPadding = 24.0;
  static const readerGap = 2.0;

  /// The row actions button at the right of every message. The body keeps it
  /// clear, and read receipts sit just to its left.
  static const actionButtonWidth = 20.0;
  static const readerAvatarSize = 16.0;
  static const minMessageWidth = 160.0;

  double _usernameWidth = defaultUsernameWidth;
  double get usernameWidth => _usernameWidth;

  void resizeUsernameColumn(double width) {
    if (!width.isFinite) return;
    final next = width.clamp(minUsernameWidth, maxUsernameWidth);
    if (next == _usernameWidth) return;
    _usernameWidth = next;
    notifyListeners();
  }

  void resetUsernameColumn() => resizeUsernameColumn(defaultUsernameWidth);

  double maxWidthForViewport(
    double width, {
    required double timestampWidth,
    double readerWidth = readerAvatarSize,
  }) =>
      (width -
              horizontalPadding -
              timestampWidth -
              separatorWidth -
              messageRightPadding -
              readerGap -
              readerWidth -
              minMessageWidth)
          .clamp(minUsernameWidth, maxUsernameWidth);

  double widthForViewport(
    double width, {
    required double timestampWidth,
    double readerWidth = readerAvatarSize,
  }) => _usernameWidth.clamp(
    minUsernameWidth,
    maxWidthForViewport(
      width,
      timestampWidth: timestampWidth,
      readerWidth: readerWidth,
    ),
  );
}

/// One measurement shared by the rows, name divider and history control.
/// Narrow panes keep the complete date and time on separate lines.
class TimestampLayout {
  const TimestampLayout({
    required this.width,
    required this.height,
    required this.stacked,
    required this.aboveMessage,
    this.senderAboveBody = false,
    required this.style,
  });

  final double width, height;
  final bool stacked, aboveMessage;
  final bool senderAboveBody;
  final TextStyle style;

  /// Narrow layouts show one receipt avatar per message.
  bool get compactReaders => aboveMessage || stacked;

  factory TimestampLayout.forViewport(
    BuildContext context,
    double width, {
    double usernameWidth = TimelineLayout.minUsernameWidth,
    Iterable<DateTime> timestamps = const [],
  }) {
    final theme = BloatTheme.of(context);
    final dates = theme.preferences.showMessageDates;
    var style = DefaultTextStyle.of(context).style.merge(
      TextStyle(
        fontSize: (theme.chat.fontSize - 3).clamp(10, 19),
        height: 1.35,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    if (MediaQuery.boldTextOf(context)) {
      style = style.copyWith(fontWeight: FontWeight.bold);
    }
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
    );
    Size measure(String text, {double maxWidth = double.infinity}) {
      painter.text = TextSpan(text: text, style: style);
      painter.layout(maxWidth: maxWidth);
      return painter.size;
    }

    // Tabular digits keep the same width; AM and PM labels can differ.
    final samples = [
      DateTime(2000, 12, 30, 11, 59, 59),
      DateTime(2000, 12, 30, 23, 59, 59),
    ];
    var dateLabel = bloatDate(samples.first);
    var dateWidth = measure(dateLabel).width;
    final measuredYears = <int>{samples.first.year};
    if (dates) {
      for (final timestamp in timestamps) {
        final local = timestamp.toLocal();
        if (!measuredYears.add(local.year)) continue;
        final candidate = bloatDate(local);
        final candidateWidth = measure(candidate).width;
        if (candidateWidth > dateWidth) {
          dateLabel = candidate;
          dateWidth = candidateWidth;
        }
      }
    }
    final times = samples.map((date) => bloatTime(context, date)).toList();
    final inlineWidth = times
        .map((time) => measure(dates ? '$dateLabel $time' : time).width)
        .reduce(math.max);
    const gap = 8.0;
    final mobile = mobilePlatform;
    final stacked =
        !mobile &&
        dates &&
        inlineWidth +
                gap +
                TimelineLayout.horizontalPadding +
                usernameWidth +
                TimelineLayout.separatorWidth +
                TimelineLayout.messageRightPadding +
                TimelineLayout.readerAvatarSize +
                TimelineLayout.readerGap +
                TimelineLayout.minMessageWidth >
            width;
    final labels = times
        .map(
          (time) => stacked
              ? '$dateLabel\n$time'
              : dates
              ? '$dateLabel $time'
              : time,
        )
        .toList();
    final columnWidth =
        labels
            .map((label) => measure(label).width)
            .reduce(math.max)
            .ceilToDouble() +
        gap;
    // At large text sizes, use a full-width timestamp instead of squeezing
    // the body below half its usual minimum width or shrinking the text.
    final aboveMessage =
        mobile ||
        columnWidth +
                usernameWidth +
                TimelineLayout.horizontalPadding +
                TimelineLayout.separatorWidth +
                TimelineLayout.messageRightPadding +
                TimelineLayout.minMessageWidth / 2 >
            width;
    final sizes = labels
        .map(
          (label) => measure(
            label,
            maxWidth: aboveMessage
                ? math.max(
                    1,
                    width -
                        TimelineLayout.horizontalPadding -
                        TimelineLayout.messageRightPadding,
                  )
                : double.infinity,
          ),
        )
        .toList();
    painter.dispose();
    return TimestampLayout(
      width: aboveMessage ? 0 : columnWidth,
      height: sizes.map((size) => size.height).reduce(math.max),
      stacked: stacked,
      aboveMessage: aboveMessage,
      senderAboveBody: mobile,
      style: style,
    );
  }
}
