import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'layout.dart';

/// Mount around the mobile shell. Descendants can call [of] to follow changes.
/// Supply [source] to preview a posture or substitute a different provider.
class DuoLayoutScope extends StatelessWidget {
  const DuoLayoutScope({super.key, this.source, required this.child});

  final ValueListenable<DuoLayout>? source;
  final Widget child;

  static DuoLayout of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_LayoutData>()?.layout ??
      DuoLayout.empty;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<DuoLayout>(
    valueListenable: source ?? _platformLayout,
    child: child,
    builder: (context, layout, child) => _LayoutData(layout, child!),
  );
}

class _LayoutData extends InheritedWidget {
  const _LayoutData(this.layout, Widget child) : super(child: child);
  final DuoLayout layout;

  @override
  bool updateShouldNotify(_LayoutData oldWidget) => layout != oldWidget.layout;
}

final _platformLayout = _PlatformLayout();

class _PlatformLayout extends ChangeNotifier
    implements ValueListenable<DuoLayout> {
  static const _channel = EventChannel('duo_ui/layout');
  StreamSubscription<dynamic>? _events;

  @override
  DuoLayout get value => _value;
  DuoLayout _value = DuoLayout.empty;

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      _events ??= _channel.receiveBroadcastStream().listen(
        _onEvent,
        onError: (Object error, StackTrace stack) {
          _update(DuoLayout.empty);
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stack,
              library: 'duo_ui',
            ),
          );
        },
      );
    }
  }

  void _onEvent(dynamic event) {
    final data = event as Map<Object?, Object?>;
    _update(
      DuoLayout(
        viewSize: Size(
          (data['width'] as num).toDouble(),
          (data['height'] as num).toDouble(),
        ),
        supportsReservedRegions: data['supported'] as bool,
        barEdge: DuoBarEdge.values.byName(data['barEdge'] as String),
        hingeStatus: DuoHingeStatus.values.byName(
          data['hingeStatus'] as String? ?? 'unknown',
        ),
        occlusions: _rects(data['occlusions']),
        divisions: _rects(data['divisions']),
      ),
    );
  }

  static Iterable<Rect> _rects(Object? raw) sync* {
    for (final item in raw as List<Object?>) {
      final coords = (item as List<Object?>).cast<num>();
      yield Rect.fromLTWH(
        coords[0].toDouble(),
        coords[1].toDouble(),
        coords[2].toDouble(),
        coords[3].toDouble(),
      );
    }
  }

  void _update(DuoLayout next) {
    if (next == _value) return;
    _value = next;
    notifyListeners();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      unawaited(_events?.cancel());
      _events = null;
      _value = DuoLayout.empty;
    }
  }
}
