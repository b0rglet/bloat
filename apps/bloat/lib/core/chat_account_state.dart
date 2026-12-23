import 'dart:async';

import 'package:flutter/foundation.dart';

import 'attachment_drop_state.dart';
import 'composer_state.dart';
import 'models.dart';
import 'room_management_backend.dart';
import 'room_avatar_cache.dart';
import 'thread_backend.dart';
import 'workspace.dart';
import 'typing_activity.dart';

/// One account's shared state and persistence boundary, independent of panes.
class ChatAccountState {
  ChatAccountState({WorkspaceBackend? persistence, this.roomAvatars})
    : _persistence = persistence,
      _workspace = persistence?.initialWorkspace ?? const WorkspaceSnapshot() {
    composer = ComposerState(
      drafts: _workspace.drafts,
      savedCompositions: _workspace.compositions,
    );
    threadReads = ValueNotifier(_workspace.threadReads);
    shareReadReceipts = ValueNotifier(_workspace.shareReadReceipts);
    sharePresence = ValueNotifier(_workspace.sharePresence);
    typingPreferences = ValueNotifier((
      send: _workspace.sendTyping,
      show: _workspace.showTyping,
    ));
    _writer = WorkspaceWriter((value) async {
      await _persistence?.saveWorkspace(value);
    });
    connection.addListener(_connectionChanged);
    attachmentComposer.addListener(_attachmentDropChanged);
    conversationObscured.addListener(_attachmentDropChanged);
  }

  final RoomAvatarCache? roomAvatars;
  void _connectionChanged() {
    if (connection.value == ConnectionStatus.online) roomAvatars?.reconnected();
  }

  final WorkspaceBackend? _persistence;
  late final ComposerState composer;
  // Ephemeral user intent across both panes, never restored from the workspace.
  int composerEditRevision = 0;
  final typingActivity = TypingActivity();
  final rooms = ValueNotifier<List<ChatRoom>>(const []);
  final sendIssues = ValueNotifier<Map<String, PendingChange>>(const {});
  final connection = ValueNotifier(ConnectionStatus.connecting);
  final roomActions = ValueNotifier<Map<String, RoomActionState>>(const {});
  final messageRequests = ValueNotifier<Set<String>>(const {});
  final selectedSearchResult = ValueNotifier<SearchResultTarget?>(null);
  late final ValueNotifier<Map<String, ThreadReadPosition>> threadReads;
  late final ValueNotifier<bool> shareReadReceipts;
  late final ValueNotifier<bool> sharePresence;
  late final ValueNotifier<({bool send, bool show})> typingPreferences;
  // In-flight receipts may only acknowledge the sharing intent they sent.
  int readReceiptSharingRevision = 0;
  final readWarning = ValueNotifier<String?>(null);
  final conversationObscured = ValueNotifier(false);
  final attachmentComposer = ValueNotifier<String?>(null);
  final attachmentDrops = AttachmentDropState();
  int _overlayDepth = 0;
  final _threadReceiptFrontiers = <String, String>{};
  bool _threadReadsLimited = false;
  String? get threadReadCapacityWarning => _threadReadsLimited
      ? 'Thread read tracking is full. New read positions have not been saved; sync pending progress to continue.'
      : null;

  WorkspaceSnapshot _workspace;
  WorkspaceSnapshot get workspace => _workspace;
  late final WorkspaceWriter _writer;
  ValueListenable<String?> get workspaceWarning => _writer.warning;
  Future<void> flushWorkspace() => _writer.flush();
  Future<void> flushWorkspaceChecked() => _writer.flushChecked();
  Future<void> discardWorkspace() => _writer.close(discard: true);

  bool _disposed = false, _presentationDisposed = false;
  bool get disposed => _disposed;
  bool _preparingShutdown = false, _workspaceFrozen = false;
  bool get preparingShutdown => _preparingShutdown;
  bool get workspaceFrozen => _workspaceFrozen;
  bool get acceptingChanges => !_disposed && !_workspaceFrozen;
  final _workspaceWork = <Future<void>>{};
  final _sendWork = <Future<void>>{};
  final _pausedForShutdown = <StreamSubscription<dynamic>>{};

  void publishWorkspace(WorkspaceSnapshot next) {
    if (!acceptingChanges) return;
    _workspace = admitWorkspacePreferences(next, _workspace);
    if (_persistence != null) _writer.update(_workspace);
  }

  /// Track the operation through acknowledgement and local draft cleanup.
  /// Explicit user quit excludes pending sends from the final save boundary.
  Future<void> finishBeforeShutdown(
    Future<void> Function() action, {
    bool isSend = false,
  }) {
    if (!acceptingChanges) {
      return Future.error(const ChatFailure('Bloat is preparing to quit.'));
    }
    final operation = Future<void>.sync(action);
    final pending = isSend ? _sendWork : _workspaceWork;
    late final Future<void> settled;
    settled = operation
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() => pending.remove(settled));
    pending.add(settled);
    return operation;
  }

  void pauseIfPreparing(StreamSubscription<dynamic>? subscription) {
    if (_preparingShutdown &&
        subscription != null &&
        _pausedForShutdown.add(subscription)) {
      subscription.pause();
    }
  }

  Future<void> prepareShutdown({
    required Iterable<StreamSubscription<dynamic>?> subscriptions,
    bool waitForSends = true,
  }) async {
    _preparingShutdown = true;
    // Freeze before awaiting anything on user quit, including late send acks.
    if (!waitForSends) _workspaceFrozen = true;
    for (final subscription in subscriptions) {
      pauseIfPreparing(subscription);
    }
    Future<void> settle() async {
      while (_workspaceWork.isNotEmpty ||
          waitForSends && _sendWork.isNotEmpty) {
        await Future.wait([..._workspaceWork, if (waitForSends) ..._sendWork]);
      }
    }

    try {
      await settle().timeout(const Duration(seconds: 45));
    } on TimeoutException {
      throw const ChatFailure(
        'Local work is still being saved. Keep Bloat open and retry quitting.',
      );
    }
  }

  void freezeWorkspace() => _workspaceFrozen = true;

  void cancelShutdown() {
    if (_disposed) return;
    _workspaceFrozen = false;
    _preparingShutdown = false;
    for (final subscription in _pausedForShutdown) {
      subscription.resume();
    }
    _pausedForShutdown.clear();
  }

  String? threadReceiptFrontier(String key) =>
      _threadReceiptFrontiers[key] ?? threadReads.value[key]?.eventId;

  void rememberThreadReceipt(String key, String event) {
    _threadReceiptFrontiers.remove(key);
    _threadReceiptFrontiers[key] = event;
    while (_threadReceiptFrontiers.length > 100) {
      _threadReceiptFrontiers.remove(_threadReceiptFrontiers.keys.first);
    }
  }

  bool recordThreadRead(ThreadReadPosition position) {
    final key = conversationKey(position.roomId, position.rootEventId);
    if (_disposed || threadReads.value[key]?.eventId == position.eventId) {
      return false;
    }
    final next = {...threadReads.value}..remove(key);
    next[key] = position;
    if (next.length > maxThreadReads ||
        threadReadBytes(next) > maxThreadReadBytes) {
      _threadReadsLimited = true;
      return false;
    }
    _threadReadsLimited = false;
    // Publish only admitted frontiers, before synchronous queue listeners run.
    rememberThreadReceipt(key, position.eventId);
    threadReads.value = Map.unmodifiable(next);
    return true;
  }

  bool acknowledgeThreadRead(String key, ThreadReadPosition position) {
    if (_disposed || !identical(threadReads.value[key], position)) return false;
    // A restored pending receipt may be acknowledged before a pane opens.
    rememberThreadReceipt(key, position.eventId);
    _threadReadsLimited = false;
    threadReads.value = Map.unmodifiable(
      Map.of(threadReads.value)..remove(key),
    );
    return true;
  }

  void _attachmentDropChanged() => attachmentDrops.updateTarget(
    _disposed || conversationObscured.value ? null : attachmentComposer.value,
  );

  /// Overlay release can outlive its pane or the entire account.
  VoidCallback obscureConversation() {
    if (_disposed) return () {};
    _overlayDepth++;
    conversationObscured.value = true;
    var active = true;
    return () {
      if (!active) return;
      active = false;
      _overlayDepth--;
      if (!_disposed) conversationObscured.value = _overlayDepth > 0;
    };
  }

  /// Stop late publications before the root starts awaiting owner cleanup.
  void invalidate() {
    if (_disposed) return;
    _disposed = true;
    _workspaceFrozen = true;
    connection.removeListener(_connectionChanged);
    roomAvatars?.dispose();
    attachmentComposer.removeListener(_attachmentDropChanged);
    conversationObscured.removeListener(_attachmentDropChanged);
    attachmentDrops.dispose();
  }

  Future<void> closeWorkspace() async {
    try {
      await _writer.close();
    } catch (error, stack) {
      // Removing an owner must stop retry timers even if its final save failed.
      // Keep the original failure for the controller's retryable cleanup list.
      try {
        await _writer.close(discard: true);
      } catch (_) {}
      Error.throwWithStackTrace(error, stack);
    }
  }

  void dispose() {
    if (_presentationDisposed) return;
    _presentationDisposed = true;
    invalidate();
    _pausedForShutdown.clear();
    composer.dispose();
    rooms.dispose();
    sendIssues.dispose();
    connection.dispose();
    roomActions.dispose();
    messageRequests.dispose();
    selectedSearchResult.dispose();
    threadReads.dispose();
    shareReadReceipts.dispose();
    sharePresence.dispose();
    typingActivity.dispose();
    typingPreferences.dispose();
    readWarning.dispose();
    conversationObscured.dispose();
    attachmentComposer.dispose();
  }
}
