import 'dart:async';

import 'package:flutter/foundation.dart';

import 'media_backend.dart';
import 'models.dart';

enum _Move { refresh, older, newer, newest }

/// A single metadata page and a bounded cursor trail. No media bytes or Matrix
/// state are stored here; opening the gallery never reports message exposure.
class MediaHistoryController extends ChangeNotifier {
  MediaHistoryController(this.backend, this.roomId);
  final MediaHistoryBackend backend;
  final String roomId;
  final _back = <String?>[];
  String? _current, _retryToken, error;
  _Move _retryMove = _Move.refresh;
  MediaHistoryPage? page;
  bool loading = false, _disposed = false;
  int pageNumber = 1, revision = 0;
  bool _visible = false;
  int _keyAttempts = 0;
  Timer? _keyTimer;
  void setVisible(bool visible) {
    if (_disposed || visible == _visible) return;
    _visible = visible;
    _keyTimer?.cancel();
    if (visible) {
      _keyAttempts = 0;
      if (!loading) _retryKeys();
    }
  }

  void _retryKeys() {
    if (!_visible || (page?.missingKeys ?? 0) == 0 || _keyAttempts >= 3) return;
    final delay = Duration(milliseconds: 500 << _keyAttempts++);
    _keyTimer = Timer(
      delay,
      () => unawaited(_load(_current, _Move.refresh, keyRetry: true)),
    );
  }

  bool get canLoadOlder => page?.nextBatch != null;
  bool get canLoadNewer => _back.isNotEmpty;
  Future<void> refresh() => _load(_current, _Move.refresh);
  Future<void> newest() => _load(null, _Move.newest);
  Future<void> retry() => _load(_retryToken, _retryMove);
  Future<void> older() =>
      !canLoadOlder ? Future.value() : _load(page!.nextBatch, _Move.older);
  Future<void> newer() =>
      !canLoadNewer ? Future.value() : _load(_back.last, _Move.newer);

  Future<void> _load(String? token, _Move move, {bool keyRetry = false}) async {
    if (_disposed || loading) return;
    _keyTimer?.cancel();
    if (!keyRetry) _keyAttempts = 0;
    loading = true;
    error = null;
    _retryToken = token;
    _retryMove = move;
    notifyListeners();
    try {
      final result = await backend.roomMedia(roomId, from: token);
      if (_disposed) return;
      if (result.items.length > 100 ||
          result.scanned > 100 ||
          result.skippedItems < 0 ||
          result.skippedItems > result.scanned ||
          result.nextBatch != null && result.nextBatch == token) {
        throw const ChatFailure(
          'The server returned an invalid media page. Try refreshing.',
        );
      }
      switch (move) {
        case _Move.older:
          _back.add(_current);
          if (_back.length > 64) _back.removeAt(0);
          pageNumber++;
        case _Move.newer:
          _back.removeLast();
          pageNumber--;
        case _Move.newest:
          _back.clear();
          pageNumber = 1;
        case _Move.refresh:
          break;
      }
      _current = token;
      page = result;
      if (!keyRetry) revision++;
      _retryKeys();
    } catch (failure) {
      if (!_disposed) {
        error = failure is ChatFailure
            ? failure.message
            : 'Could not load media history. Try again.';
      }
    } finally {
      if (!_disposed) {
        loading = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _keyTimer?.cancel();
    super.dispose();
  }
}
