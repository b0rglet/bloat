import 'dart:async';

import '../../app/native_widgets.dart';
import '../../core/profile_time_zones.dart';
import '../../core/time_mentions.dart';
import '../../platform/time_zones.dart';
import 'time_note.dart';

/// The tooltip on a sender's name: their name and ID, and while Share my
/// time zone is on, their local time if they share a zone. The zone is read
/// only when the pointer reaches the name.
class SenderTooltip extends StatefulWidget {
  const SenderTooltip({
    super.key,
    required this.name,
    required this.userId,
    required this.backend,
    required this.child,
  });

  final String name, userId;
  final ProfileTimeZoneBackend? backend;
  final Widget child;

  @override
  State<SenderTooltip> createState() => _SenderTooltipState();
}

class _SenderTooltipState extends State<SenderTooltip> {
  String? _localTime;
  int _request = 0;

  bool get _sharing =>
      widget.backend != null &&
      BloatTheme.of(context).preferences.shareTimeZone &&
      timeZoneRules.supported;

  @override
  void didUpdateWidget(SenderTooltip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userId != widget.userId) {
      _request++;
      _localTime = null;
    }
  }

  Future<void> _load() async {
    final backend = widget.backend;
    if (backend == null || !_sharing) return;
    final request = ++_request;
    final zone = await profileTimeZones.lookup(widget.userId, backend);
    if (zone == null || !mounted || request != _request) return;
    final now = DateTime.now();
    final Duration? offset;
    try {
      offset = await timeZoneRules.offsetAt(zone, now);
    } on Object {
      return;
    }
    if (offset == null || !mounted || request != _request || !_sharing) {
      return;
    }
    final theirs = now.toUtc().add(offset);
    final sameDay =
        theirs.year == now.year &&
        theirs.month == now.month &&
        theirs.day == now.day;
    final clock = readerClock(context, (
      hour: theirs.hour,
      minute: theirs.minute,
      second: 0,
    ));
    setState(
      () => _localTime =
          'Local time ${sameDay ? '' : '${weekdayNames[theirs.weekday - 1]} '}'
          '$clock ($zone, ${utcOffsetLabel(offset!)})',
    );
  }

  @override
  Widget build(BuildContext context) {
    final sharing = _sharing;
    final line = sharing ? _localTime : null;
    return MouseRegion(
      onEnter: sharing ? (_) => unawaited(_load()) : null,
      child: GlassTooltip(
        message:
            '${widget.name}\n${widget.userId}${line == null ? '' : '\n$line'}',
        child: widget.child,
      ),
    );
  }
}
