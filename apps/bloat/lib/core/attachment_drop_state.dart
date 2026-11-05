import 'dart:math';

import 'package:flutter/foundation.dart';

/// App-owned destination for a native drop. The OS sees only context and epoch.
class AttachmentDropDestination {
  const AttachmentDropDestination({
    required this.context,
    required this.epoch,
    required this.target,
  });

  final String context, target;
  final int epoch;
}

/// A new account owner and every destination change invalidate outstanding reads.
class AttachmentDropState extends ChangeNotifier {
  AttachmentDropState({String? context}) : _context = context ?? _newContext();

  static String _newContext() {
    final random = Random.secure();
    return List.generate(
      4,
      (_) => random.nextInt(0x100000000).toRadixString(16).padLeft(8, '0'),
    ).join();
  }

  final String _context;
  int _epoch = 0;
  bool _disposed = false;
  AttachmentDropDestination? _current;
  AttachmentDropDestination? get current => _current;

  void updateTarget(String? target) {
    if (_disposed || target == _current?.target) return;
    _epoch++;
    _current = target == null
        ? null
        : AttachmentDropDestination(
            context: _context,
            epoch: _epoch,
            target: target,
          );
    notifyListeners();
  }

  bool accepts({
    required String target,
    required Object? context,
    required Object? epoch,
  }) =>
      !_disposed &&
      _current != null &&
      _current!.target == target &&
      _current!.context == context &&
      _current!.epoch == epoch;

  /// Synchronous, including when account cleanup must await other owners.
  void invalidate() {
    if (_disposed) return;
    _epoch++;
    _current = null;
    notifyListeners();
  }

  @override
  void dispose() {
    invalidate();
    _disposed = true;
    super.dispose();
  }
}
