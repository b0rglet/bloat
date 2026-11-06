import 'composition_draft.dart';
import 'attachment_drop_state.dart';

import 'dart:convert';

import 'appearance.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'chat_backend.dart';
import 'thread_backend.dart';
import 'account_backend.dart';
import 'event_navigation_backend.dart';
import 'models.dart';
import 'workspace.dart';
import 'room_management_backend.dart';
import 'room_directory_backend.dart';
import 'read_state.dart';
import 'scroll_anchor.dart';
import 'message_actions_backend.dart';

class ChatController {
  ChatController(this.backend) : _parent = null {
    _initialize();
  }
  ChatController._view(this.backend, this._parent) {
    _initialize();
  }
  final ChatController? _parent;
  bool get isThreadPane => _parent != null;

  void _initialize() {
    _workspace =
        _parent?.workspace ??
        (backend is WorkspaceBackend
            ? (backend as WorkspaceBackend).initialWorkspace
            : const WorkspaceSnapshot());
    rooms = _parent?.rooms ?? ValueNotifier<List<ChatRoom>>(const []);
    connection =
        _parent?.connection ?? ValueNotifier(ConnectionStatus.connecting);
    roomActions =
        _parent?.roomActions ??
        ValueNotifier<Map<String, RoomActionState>>(const {});
    messageRequests =
        _parent?.messageRequests ?? ValueNotifier<Set<String>>(const {});
    threadReads = _parent?.threadReads ?? ValueNotifier(_workspace.threadReads);
    shareReadReceipts =
        _parent?.shareReadReceipts ??
        ValueNotifier(_workspace.shareReadReceipts);
    readWarning = _parent?.readWarning ?? ValueNotifier<String?>(null);
    conversationObscured =
        _parent?.conversationObscured ?? ValueNotifier(false);
    attachmentDrops = _parent?.attachmentDrops ?? AttachmentDropState();
    if (_parent == null) {
      attachmentComposer.addListener(_attachmentDropChanged);
      conversationObscured.addListener(_attachmentDropChanged);
      selection.addListener(_refreshInspectorBusy);
    }
    _drafts = _parent?._drafts ?? Map.of(_workspace.drafts);
    _editDrafts = _parent?._editDrafts ?? {};
    compositions =
        _parent?.compositions ??
        ValueNotifier(
          Map.unmodifiable(
            _workspace.compositions.map((room, draft) {
              if (draft.kind == CompositionKind.edit) {
                _editDrafts[room] = draft.text;
              }
              return MapEntry(room, draft.restore());
            }),
          ),
        );
    selectedSpace.value = _workspace.selectedSpaceId;
    // Each rendered pane has its own coverage/order. Thread coverage must not
    // replace the room's window or advance its fully-read frontier.
    reads = ReadTracker(_parent == null ? _workspace.readProgress : {});
    _workspaceWriter = WorkspaceWriter((value) async {
      if (_parent == null && backend is WorkspaceBackend) {
        await (backend as WorkspaceBackend).saveWorkspace(value);
      }
    });
    if (_parent == null) {
      reads.addListener(_readChanged);
    }
  }

  final ChatBackend backend;
  late final ValueNotifier<List<ChatRoom>> rooms;
  final verificationOffers = ValueNotifier<List<DeviceVerificationOffer>>(
    const [],
  );
  StreamSubscription<List<DeviceVerificationOffer>>? _verificationSubscription;
  late final ValueNotifier<Map<String, ThreadReadPosition>> threadReads;
  final _threadReceiptFrontiers = <String, String>{};
  late final AttachmentDropState attachmentDrops;
  void _attachmentDropChanged() => attachmentDrops.updateTarget(
    _disposed || conversationObscured.value ? null : attachmentComposer.value,
  );
  void recordThreadRead(String room, String root, String event) {
    if (_disposed) return;
    if (!threadReadFits(ThreadReadPosition(room, root, event))) {
      readWarning.value = 'This message has an unsupported identifier; its thread read position has not been saved.';
      return;
    }
    final key = conversationKey(room, root);
    if (timeline.value.room?.id == room &&
        timeline.value.threadRootId == root) {
      final messages = timeline.value.messages;
      final message = messages.where((m) => m.eventId == event).firstOrNull;
      if (message == null) return;
      _parent?.reads.recordThreadViewed(room, message);
      // The account retains ordering beyond pane disposal and acknowledgement.
      // Pending workspace positions also seed this fence after process restore.
      final owner = _parent ?? this;
      final frontiers = owner._threadReceiptFrontiers;
      final previous = frontiers[key] ?? owner.threadReads.value[key]?.eventId;
      final nextIndex = messages.indexWhere((m) => m.eventId == event);
      final previousIndex = messages.indexWhere((m) => m.eventId == previous);
      if (previous == event ||
          previous != null &&
              (event == root ||
                  previous != root &&
                      previousIndex < 0 &&
                      timeline.value.isHistorical ||
                  previousIndex >= 0 && nextIndex < previousIndex)) {
        return;
      }
      frontiers.remove(key);
      frontiers[key] = event;
      while (frontiers.length > 100) {
        frontiers.remove(frontiers.keys.first);
      }
    }
    if (_parent != null) {
      _parent.recordThreadRead(room, root, event);
      return;
    }
    if (_disposed || threadReads.value[key]?.eventId == event) return;
    final next = {...threadReads.value}..remove(key);
    next[key] = ThreadReadPosition(room, root, event);
    while (next.length > maxThreadReads ||
        threadReadBytes(next) > maxThreadReadBytes) {
      next.remove(next.keys.first);
    }
    threadReads.value = Map.unmodifiable(next);
    _saveWorkspace();
  }

  void acknowledgeThreadRead(String key, ThreadReadPosition position) {
    if (_parent != null) {
      _parent.acknowledgeThreadRead(key, position);
      return;
    }
    if (_disposed || !identical(threadReads.value[key], position)) return;
    // A restored pending receipt can be sent before any pane is opened. Keep
    // its accepted frontier when removing the durable pending position too.
    _threadReceiptFrontiers.remove(key);
    _threadReceiptFrontiers[key] = position.eventId;
    while (_threadReceiptFrontiers.length > 100) {
      _threadReceiptFrontiers.remove(_threadReceiptFrontiers.keys.first);
    }
    threadReads.value = Map.unmodifiable(
      Map.of(threadReads.value)..remove(key),
    );
    _saveWorkspace();
  }

  final selectedSpace = ValueNotifier<String?>(null);
  bool get canUseThreads => backend is ThreadBackend;

  void selectSpace(String? id, {bool userInitiated = true}) {
    if (_disposed ||
        (id != null && !rooms.value.any((r) => r.id == id && r.isSpace))) {
      return;
    }
    if (userInitiated) _navigationIntent++;
    selectedSpace.value = id;
    _saveWorkspace();
  }

  List<ChatRoom> get visibleRooms => roomsInSpace(selectedSpace.value);

  List<ChatRoom> roomsInSpace(String? id) {
    if (id == null) return rooms.value.where((r) => !r.isSpace).toList();
    final byId = {for (final room in rooms.value) room.id: room};
    final visited = <String>{};
    final pending = [id];
    while (pending.isNotEmpty) {
      final next = pending.removeLast();
      if (!visited.add(next)) continue;
      final room = byId[next];
      if (room?.isSpace == true) pending.addAll(room!.spaceChildren);
    }
    return rooms.value
        .where((r) => !r.isSpace && visited.contains(r.id))
        .toList();
  }

  final invitations = ValueNotifier<List<RoomInvitation>>(const []);
  final invitation = ValueNotifier<RoomInvitation?>(null);
  late final ValueNotifier<Map<String, RoomActionState>> roomActions;
  final Map<String, Future<void>> _roomRequests = {};
  int _minimumRoomRevision = 0;
  int _overlayDepth = 0;
  bool get canManageRooms => backend is RoomManagementBackend;
  RoomManagementBackend get _roomBackend {
    if (backend is! RoomManagementBackend) {
      throw const ChatFailure('Sign in to Matrix to manage conversations.');
    }
    return backend as RoomManagementBackend;
  }

  late final ReadTracker reads;
  late final ValueNotifier<bool> shareReadReceipts;
  late final ValueNotifier<String?> readWarning;
  final visibility = ValueNotifier(const ConversationVisibility());
  final supplementalVisibility = ValueNotifier(const ConversationVisibility());
  void reportSupplementalVisibility(ConversationVisibility report) {
    if (!_disposed) supplementalVisibility.value = report;
  }

  int get timelineGeneration => _generation;
  List<ChatRoom> _rawRooms = const [];
  int _lastRoomSequence = -1;
  final selection = ValueNotifier<ChatRoom?>(null);
  late final ValueNotifier<ConnectionStatus> connection;
  final timeline = ValueNotifier(const TimelineState());
  // Set only after the live end has actually been laid out by the conversation.
  final viewAtLiveEnd = ValueNotifier(false);
  final notificationEvent = ValueNotifier<String?>(null);
  late final ValueNotifier<bool> conversationObscured;
  late final Map<String, String> _drafts;
  late final ValueNotifier<Map<String, MessageComposition>> compositions;
  late final ValueNotifier<Set<String>> messageRequests;
  late final Map<String, String> _editDrafts;
  bool get canActOnMessages => backend is MessageActionsBackend;
  MessageActionsBackend get _messageBackend {
    if (backend is! MessageActionsBackend) {
      throw const ChatFailure('Sign in to Matrix to change messages.');
    }
    return backend as MessageActionsBackend;
  }

  bool _threadOriginFromParent = false;

  /// A root added from the main pane keeps that pane's opaque action handle.
  /// Never resolve it against the independently numbered thread timeline.
  ChatBackend backendForMessage(ChatMessage message) =>
      _parent != null &&
          _threadOriginFromParent &&
          message.eventId == timeline.value.threadRootId
      ? _parent.backend
      : backend;

  MessageActionsBackend _actionsFor(ChatMessage message) {
    final owner = backendForMessage(message);
    if (owner is! MessageActionsBackend) {
      throw const ChatFailure('Sign in to Matrix to change messages.');
    }
    return owner as MessageActionsBackend;
  }

  MessageComposition? compositionFor(String room) => compositions.value[room];
  String composerTextFor(String room) =>
      compositionFor(room)?.kind == CompositionKind.edit
      ? _editDrafts[room] ?? ''
      : draftFor(room);

  void _checkComposition(String key, MessageComposition next, String text) {
    if (!CompositionDraft.acceptsTarget(next.target)) {
      throw const ChatFailure(
        'This message has an unsupported identifier and cannot be replied to or edited.',
      );
    }
    if (utf8.encode(text).length > maxDraftBytes) {
      throw const ChatFailure('This edit is too large to save locally.');
    }
    final captured = {...compositions.value, key: next}.map(
      (room, value) => MapEntry(
        room,
        CompositionDraft.capture(
          value,
          room == key ? text : composerTextFor(room),
        ).toJson(),
      ),
    );
    if (captured.length > maxDrafts ||
        utf8.encode(text).length > maxDraftBytes ||
        utf8.encode(jsonEncode(captured)).length > maxCompositionStorageBytes) {
      throw const ChatFailure(
        'Finish or cancel an existing reply or edit before starting another; saved composition storage is full.',
      );
    }
  }

  void beginReply(String room, ChatMessage message) {
    if (_disposed || !canActOnMessages || !message.canReply) return;
    if (!compositions.value.containsKey(room) &&
        compositions.value.length >= maxDrafts) {
      throw const ChatFailure(
        'Finish or cancel an existing reply or edit before starting another.',
      );
    }
    _checkComposition(
      room,
      MessageComposition(CompositionKind.reply, message),
      '',
    );
    _editDrafts.remove(room);
    compositions.value = {
      ...compositions.value,
      room: MessageComposition(CompositionKind.reply, message),
    };
    _saveWorkspace();
  }

  void beginEdit(String room, ChatMessage message) {
    if (_disposed || !canActOnMessages || !message.canEdit) return;
    if (!compositions.value.containsKey(room) &&
        compositions.value.length >= maxDrafts) {
      throw const ChatFailure(
        'Finish or cancel an existing reply or edit before starting another.',
      );
    }
    if (compositionFor(room)?.kind == CompositionKind.edit &&
        compositionFor(room)?.target.id == message.id) {
      return;
    }
    _checkComposition(
      room,
      MessageComposition(CompositionKind.edit, message),
      message.body,
    );
    _editDrafts[room] = message.body;
    compositions.value = {
      ...compositions.value,
      room: MessageComposition(CompositionKind.edit, message),
    };
    _saveWorkspace();
  }

  void cancelComposition(String room) {
    if (_disposed ||
        _workspaceOwner._workspaceFrozen ||
        !compositions.value.containsKey(room)) {
      return;
    }
    _editDrafts.remove(room);
    compositions.value = Map.unmodifiable(
      Map.of(compositions.value)..remove(room),
    );
    _saveWorkspace();
  }

  bool saveComposerText(String room, String body) {
    if (_workspaceOwner._workspaceFrozen) return false;
    if (compositionFor(room)?.kind == CompositionKind.edit) {
      if (utf8.encode(body).length > maxDraftBytes) return false;
      final captured = compositions.value.map(
        (key, value) => MapEntry(
          key,
          CompositionDraft.capture(
            value,
            key == room ? body : composerTextFor(key),
          ).toJson(),
        ),
      );
      if (utf8.encode(jsonEncode(captured)).length >
          maxCompositionStorageBytes) {
        return false;
      }
      _editDrafts[room] = body;
      _saveWorkspace();
      return true;
    }
    return saveDraft(room, body);
  }

  Future<void> submitMessage(
    String room,
    String body, {
    String? draftKey,
    String? threadRootId,
  }) => finishBeforeShutdown(
    () => _submitMessage(
      room,
      body,
      draftKey: draftKey,
      threadRootId: threadRootId,
    ),
    isSend: true,
  );

  Future<void> _submitMessage(
    String room,
    String body, {
    String? draftKey,
    String? threadRootId,
  }) async {
    final key = draftKey ?? room;
    final composition = compositionFor(key);
    final generation = _generation;
    if (composition == null) {
      if (threadRootId == null) return sendText(room, body);
      if (backend is! ThreadBackend) {
        throw const ChatFailure('Threads require a Matrix account.');
      }
      await (backend as ThreadBackend).sendThreadText(room, threadRootId, body);
      if (draftFor(key) == body) {
        saveDraft(key, '');
        await flushLocalState();
      }
      return;
    }
    if (!composition.targetLoaded) {
      throw const ChatFailure(
        'Load the original message before sending this composition.',
      );
    }
    if (composition.kind == CompositionKind.edit &&
            !composition.target.canEdit ||
        composition.kind == CompositionKind.reply &&
            !composition.target.canReply) {
      throw const ChatFailure(
        'This message can no longer be changed. Your draft has been kept.',
      );
    }
    if (roomActions.value[room]?.busy == true) {
      throw const ChatFailure(
        'Wait for this room action to finish before sending.',
      );
    }
    if (composition.kind == CompositionKind.edit) {
      await _actionsFor(composition.target)
          .editMessage(room, composition.target.id, body);
    } else if (_threadOriginFromParent &&
        composition.target.eventId == timeline.value.threadRootId) {
      // The root may be outside the side window. Its stable identity is known
      // by that thread owner; sending through the main owner loses threading.
      await _messageBackend.replyMessage(
        room,
        composition.target.eventId!,
        body,
      );
    } else {
      await _actionsFor(composition.target)
          .replyMessage(room, composition.target.id, body);
    }
    if (_disposed) return;
    if (identical(composition.intent, compositionFor(key)?.intent) &&
        composerTextFor(key) == body) {
      if (composition.kind == CompositionKind.reply) saveDraft(key, '');
      cancelComposition(key);
      await flushLocalState();
    }
    if (composition.kind == CompositionKind.reply) {
      await revealQueuedMessages(room, generation: generation);
    }
  }

  Future<void> runMessageAction(
    String room,
    String id,
    Future<void> Function() action,
  ) async {
    final owner = _workspaceOwner;
    if (_disposed ||
        owner._disposed ||
        messageRequests.value.contains('$room|$id')) {
      return;
    }
    final key = '$room|$id';
    messageRequests.value = {...messageRequests.value, key};
    try {
      await action();
    } finally {
      // A closed thread pane still shares this guard with its live owner.
      if (!owner._disposed) {
        messageRequests.value = Set.unmodifiable(
          Set.of(messageRequests.value)..remove(key),
        );
      }
    }
  }

  Future<void> toggleReaction(String room, ChatMessage message, String key) =>
      runMessageAction(
        room,
        message.id,
        () => _actionsFor(message).toggleReaction(room, message.id, key),
      );
  Future<void> redactMessage(String room, ChatMessage message) =>
      runMessageAction(
        room,
        message.id,
        () => _actionsFor(message).redactMessage(room, message.id),
      );
  Future<void> cancelMessage(String room, String transactionId) =>
      runMessageAction(
        room,
        transactionId,
        () => _messageBackend.cancelMessage(room, transactionId),
      );
  Future<void> retryMessage(String room, String transactionId) =>
      runMessageAction(
        room,
        transactionId,
        () => backend.retryMessage(room, transactionId),
      );
  Future<void> fetchReplyDetails(String room, ChatMessage message) =>
      runMessageAction(
        room,
        message.id,
        () => _actionsFor(message).fetchReplyDetails(room, message.id),
      );
  late WorkspaceSnapshot _workspace;
  late final WorkspaceWriter _workspaceWriter;
  WorkspaceSnapshot get workspace => _parent?.workspace ?? _workspace;
  ValueListenable<String?> get workspaceWarning =>
      _parent?.workspaceWarning ?? _workspaceWriter.warning;
  Future<void> flushLocalState() =>
      _parent?.flushLocalState() ?? _workspaceWriter.flush();
  Future<void> flushLocalStateChecked() =>
      _parent?.flushLocalStateChecked() ?? _workspaceWriter.flushChecked();
  Future<void> discardLocalState() =>
      _workspaceOwner._workspaceWriter.close(discard: true);

  final _workspaceWork = <Future<void>>{};
  final _sendWork = <Future<void>>{};
  final _pausedForShutdown = <StreamSubscription<dynamic>>{};
  bool _workspacePreparing = false, _workspaceFrozen = false;
  ChatController get _workspaceOwner => _parent?._workspaceOwner ?? this;
  bool get preparingShutdown => _workspaceOwner._workspacePreparing;
  bool get acceptingSends =>
      !_disposed &&
      !_workspaceOwner._disposed &&
      !_workspaceOwner._workspaceFrozen;

  /// Include the whole state-changing operation, including its acknowledgement
  /// and draft cleanup, in the account's final persistence boundary. Sends can
  /// be excluded from that boundary by explicit user quit.
  Future<void> finishBeforeShutdown(
    Future<void> Function() action, {
    bool isSend = false,
  }) {
    final owner = _workspaceOwner;
    if (owner._workspaceFrozen || owner._disposed) {
      return Future.error(const ChatFailure('Bloat is preparing to quit.'));
    }
    final operation = Future<void>.sync(action);
    final pending = isSend ? owner._sendWork : owner._workspaceWork;
    late final Future<void> settled;
    settled = operation
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() => pending.remove(settled));
    pending.add(settled);
    return operation;
  }

  // Navigation, history and server-reconciled room actions must not hold the
  // process open. Publication is frozen at the final persistence boundary;
  // owner disposal makes their late completions inert.
  Future<void> _whileOpen(Future<void> Function() action) {
    final owner = _workspaceOwner;
    if (_disposed || owner._disposed || owner._workspaceFrozen) {
      return Future.value();
    }
    return Future<void>.sync(action);
  }

  void _pauseForShutdown(StreamSubscription<dynamic>? subscription) {
    final owner = _workspaceOwner;
    if (owner._workspacePreparing &&
        subscription != null &&
        owner._pausedForShutdown.add(subscription)) {
      subscription.pause();
    }
  }

  Future<void> prepareWorkspaceShutdown({bool waitForSends = true}) async {
    final owner = _workspaceOwner;
    if (owner != this) {
      return owner.prepareWorkspaceShutdown(waitForSends: waitForSends);
    }
    _workspacePreparing = true;
    // User quit saves the current draft snapshot. A late send acknowledgement
    // cannot clear it while local persistence is running.
    if (!waitForSends) _workspaceFrozen = true;
    _pauseForShutdown(_roomSubscription);
    _pauseForShutdown(_timelineSubscription);
    threadPanel.value?._pauseForShutdown(
      threadPanel.value?._timelineSubscription,
    );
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

  void freezeWorkspaceForShutdown() => _workspaceOwner._workspaceFrozen = true;

  void cancelWorkspaceShutdown() {
    final owner = _workspaceOwner;
    owner._workspaceFrozen = false;
    owner._workspacePreparing = false;
    for (final subscription in owner._pausedForShutdown) {
      subscription.resume();
    }
    owner._pausedForShutdown.clear();
  }

  StreamSubscription<RoomListUpdate>? _roomSubscription;
  StreamSubscription<TimelineBatch>? _timelineSubscription;
  int _generation = 0;
  int _lastSequence = -1;
  bool _disposed = false;
  Future<void>? _disposal;
  final _disposalSteps = <Future<void> Function()>[];
  bool _presentationDisposed = false;

  void start() {
    if (backend is IncomingVerificationBackend) {
      _verificationSubscription ??= (backend as IncomingVerificationBackend)
          .watchVerificationOffers()
          .listen(
            (offers) {
              if (!_disposed) verificationOffers.value = offers;
            },
            onError: (Object _) {
              if (!_disposed) verificationOffers.value = const [];
            },
          );
    }
    _roomSubscription ??= backend.watchRooms().listen(
      (update) {
        if (_disposed) return;
        if (update.sequence != null && update.sequence! <= _lastRoomSequence) {
          return;
        }
        if (update.sequence != null) _lastRoomSequence = update.sequence!;
        connection.value = update.status;
        // A snapshot emitted before a completed membership command cannot undo
        // that command while its newer cached snapshot is crossing the bridge.
        if (update.actionRevision < _minimumRoomRevision) return;
        _rawRooms = List.unmodifiable(update.rooms);
        if (update.status == ConnectionStatus.online) {
          if (selectedSpace.value != null &&
              !_rawRooms.any((r) => r.isSpace && r.id == selectedSpace.value)) {
            selectedSpace.value = null;
            _saveWorkspace();
          }
          final joined = _rawRooms.map((room) => room.id).toSet();
          for (final id
              in reads.progress.keys
                  .where((id) => !joined.contains(id))
                  .toList()) {
            reads.forget(id);
          }
        }
        for (final room in _rawRooms) {
          reads.roomUpdate(room);
        }
        rooms.value = List.unmodifiable(_rawRooms.map(reads.project));
        invitations.value = List.unmodifiable(update.invitations);
        final selected = selection.value;
        if (selected != null) {
          final current = rooms.value
              .where((room) => room.id == selected.id)
              .firstOrNull;
          if (current == null) {
            unawaited(_clearTimeline());
          } else {
            selection.value = current;
            final state = timeline.value;
            timeline.value = state.withRoom(current);
          }
        }
        _reconcileInvitation();
        if (selection.value == null &&
            _navigationIntent == 0 &&
            _workspace.selectedRoomId != null) {
          final room = update.rooms
              .where((room) => room.id == _workspace.selectedRoomId)
              .firstOrNull;
          if (room != null) unawaited(selectRoom(room, userInitiated: false));
        }
      },
      onError: (Object error) {
        if (_disposed) return;
        connection.value = switch (error) {
          ChatFailure(
            kind: ChatFailureKind.sessionExpired ||
                ChatFailureKind.authentication,
          ) =>
            ConnectionStatus.expired,
          ChatFailure(kind: ChatFailureKind.network) =>
            ConnectionStatus.reconnecting,
          _ => ConnectionStatus.stopped,
        };
        readWarning.value = error is ChatFailure
            ? error.message
            : 'The Matrix connection stopped. Reopen the account to reconnect.';
      },
    );
  }

  String? _readCapacityWarning;
  void _readChanged() {
    if (_disposed) return;
    final previous = _readCapacityWarning;
    _readCapacityWarning = reads.capacityWarning;
    if (_readCapacityWarning != null || readWarning.value == previous) {
      readWarning.value = _readCapacityWarning;
    }
    _saveWorkspace();
    unawaited(flushLocalState());
    _projectRooms();
  }

  void _projectRooms() {
    if (_disposed || _parent != null) return;
    rooms.value = List.unmodifiable(_rawRooms.map(reads.project));
    final selected = selection.value;
    if (selected != null) {
      final current = rooms.value
          .where((room) => room.id == selected.id)
          .firstOrNull;
      if (current != null) {
        selection.value = current;
        timeline.value = timeline.value.withRoom(current);
      }
    }
  }

  void setPublicReadReceipts(bool value) {
    if (_disposed || shareReadReceipts.value == value) return;
    shareReadReceipts.value = value;
    reads.sharePreferenceChanged();
    _saveWorkspace();
  }

  Future<void> markUnread(ChatRoom room) async {
    reads.remind(room.id);
    if (selection.value?.id == room.id) await _clearTimeline();
    await flushLocalState();
  }

  String draftFor(String roomId) => _drafts[roomId] ?? '';

  bool saveDraft(String roomId, String text) {
    if (_disposed ||
        _workspaceOwner._disposed ||
        _workspaceOwner._workspaceFrozen) {
      return false;
    }
    final next = Map.of(_drafts);
    if (text.isEmpty) {
      next.remove(roomId);
    } else {
      next[roomId] = text;
    }
    if (!draftsFit(next)) return false;
    if (text.isEmpty) {
      _drafts.remove(roomId);
    } else {
      _drafts[roomId] = text;
    }
    _saveWorkspace();
    return true;
  }

  void saveLayout({double? usernameWidth, double? sidebarWidth}) {
    if (_parent != null) return;
    final next = WorkspaceSnapshot(
      appearance: _workspace.appearance,
      threadReads: threadReads.value,
      compositions: _workspace.compositions,
      drafts: Map.unmodifiable(_drafts),
      selectedSpaceId: selectedSpace.value,
      selectedRoomId: _workspace.selectedRoomId,
      usernameWidth: usernameWidth ?? _workspace.usernameWidth,
      sidebarWidth: sidebarWidth ?? _workspace.sidebarWidth,
      readProgress: reads.progress,
      shareReadReceipts: shareReadReceipts.value,
      scrollAnchors: _workspace.scrollAnchors,
    );
    _publishWorkspace(next);
  }

  void saveScrollAnchor(String roomId, ScrollAnchor? anchor) {
    if (_workspaceOwner._workspaceFrozen) return;
    if (_parent != null) {
      _parent.saveScrollAnchor(roomId, anchor);
      return;
    }
    if (_disposed) return;
    if (anchor?.isPersistable == false) anchor = null;
    if (_workspace.scrollAnchors[roomId] == anchor) return;
    final anchors = Map.of(_workspace.scrollAnchors)..remove(roomId);
    if (anchor != null) anchors[roomId] = anchor;
    while (anchors.length > maxScrollAnchors ||
        scrollAnchorBytes(anchors) > maxScrollAnchorBytes) {
      anchors.remove(anchors.keys.first);
    }
    final next = WorkspaceSnapshot(
      appearance: _workspace.appearance,
      threadReads: threadReads.value,
      compositions: _workspace.compositions,
      drafts: _workspace.drafts,
      selectedSpaceId: selectedSpace.value,
      selectedRoomId: _workspace.selectedRoomId,
      usernameWidth: _workspace.usernameWidth,
      sidebarWidth: _workspace.sidebarWidth,
      readProgress: _workspace.readProgress,
      shareReadReceipts: _workspace.shareReadReceipts,
      scrollAnchors: Map.unmodifiable(anchors),
    );
    _publishWorkspace(next);
  }

  void saveAppearance(AppearancePreferences preferences) =>
      _saveWorkspace(appearance: preferences);

  void _saveWorkspace({
    String? selectedRoom,
    bool clearSelection = false,
    AppearancePreferences? appearance,
  }) {
    if (_parent != null) {
      _parent._saveWorkspace(appearance: appearance);
      return;
    }
    final next = WorkspaceSnapshot(
      appearance: appearance ?? _workspace.appearance,
      threadReads: threadReads.value,
      compositions: Map.unmodifiable(
        compositions.value.map(
          (room, value) => MapEntry(
            room,
            CompositionDraft.capture(value, composerTextFor(room)),
          ),
        ),
      ),
      drafts: Map.unmodifiable(_drafts),
      selectedSpaceId: selectedSpace.value,
      selectedRoomId: clearSelection
          ? null
          : selectedRoom ?? _workspace.selectedRoomId,
      usernameWidth: _workspace.usernameWidth,
      sidebarWidth: _workspace.sidebarWidth,
      readProgress: reads.progress,
      shareReadReceipts: shareReadReceipts.value,
      scrollAnchors: _workspace.scrollAnchors,
    );
    _publishWorkspace(next);
  }

  void _publishWorkspace(WorkspaceSnapshot next) {
    if (_workspaceOwner._workspaceFrozen) return;
    _workspace = admitWorkspacePreferences(next, _workspace);
    if (backend is WorkspaceBackend) _workspaceWriter.update(_workspace);
  }

  int _navigationIntent = 0;
  int get navigationIntent => _navigationIntent;

  Future<void> selectRoom(ChatRoom room, {bool userInitiated = true}) async {
    if (room.isSpace) {
      selectSpace(room.id);
      return;
    }
    if (userInitiated) _navigationIntent++;
    if (_disposed ||
        timeline.value.room?.id == room.id &&
            !timeline.value.isReadContext &&
            timeline.value.error == null) {
      return;
    }
    await _openTimeline(room);
  }

  Future<void> navigateToCachedEvent(ChatRoom room, String eventId) async {
    if (_parent != null) return _parent.navigateToCachedEvent(room, eventId);
    _navigationIntent++;
    if (_disposed || eventId.isEmpty) return;
    final navigation = _navigationIntent,
        beforeThread = _threadIntent,
        beforeGeneration = _generation;
    final opening = _openTimeline(room, eventId: eventId);
    final thread =
        _generation != beforeGeneration &&
            timeline.value.focusEventId == eventId
        ? _threadIntent
        : beforeThread;
    await opening;
    _uncoverConversation(room, thread, navigation);
  }

  Future<void> navigateToEvent(ChatRoom room, String eventId) async {
    _navigationIntent++;
    if (_parent != null) _parent._navigationIntent++;
    if (_disposed || eventId.isEmpty) return;
    if (_parent != null &&
        selection.value?.id == room.id &&
        timeline.value.messages.any((m) => m.eventId == eventId)) {
      messageReveal.value = MessageRevealRequest(eventId);
      return;
    }
    if (_parent != null) {
      final root = _parent._threadTargets[(room.id, eventId)];
      if (root != timeline.value.threadRootId) {
        await _parent.showMessageInConversation(room, eventId);
        return;
      }
    }
    await _openTimeline(
      room,
      eventId: eventId,
      threadRootId: timeline.value.room?.id == room.id
          ? timeline.value.threadRootId
          : null,
    );
  }

  // A narrow inspector occupies the main pane's space. Revealing the original
  // hides that inspector while retaining the SDK thread, draft and anchor.
  bool inspectorCoversMain = false;
  Future<void> showMessageInConversation(ChatRoom room, String eventId) async {
    final beforeThread = _threadIntent, beforeGeneration = _generation;
    final opening = navigateToEvent(room, eventId);
    final navigation = _navigationIntent;
    final intent =
        _generation != beforeGeneration &&
            timeline.value.focusEventId == eventId
        ? _threadIntent
        : beforeThread;
    await opening;
    _uncoverConversation(room, intent, navigation);
  }

  void _uncoverConversation(ChatRoom room, int intent, int navigation) {
    if (_disposed ||
        intent != _threadIntent ||
        navigation != _navigationIntent ||
        !inspectorCoversMain ||
        selection.value?.id != room.id) {
      return;
    }
    final pane = threadPanel.value;
    pane?.reportSupplementalVisibility(const ConversationVisibility());
    if (pane != null) pane.visibility.value = const ConversationVisibility();
    threadSidebarOpen.value = false;
    attachmentComposer.value = room.id;
  }

  final threadSidebarOpen = ValueNotifier(false);
  final inspectorPage = ValueNotifier(ConversationInspectorPage.threads);
  final inspectorBusy = ValueNotifier(false);
  final _inspectorOperations = <Object, String>{};

  /// A completion belongs to its original room and operation, even when the
  /// inspector has since rebuilt for another room or started another request.
  VoidCallback beginInspectorOperation(String roomId) {
    if (_disposed) return () {};
    final token = Object();
    _inspectorOperations[token] = roomId;
    _refreshInspectorBusy();
    return () {
      if (_inspectorOperations.remove(token) != null) _refreshInspectorBusy();
    };
  }

  void _refreshInspectorBusy() {
    if (!_disposed) {
      inspectorBusy.value = _inspectorOperations.containsValue(
        selection.value?.id,
      );
    }
  }

  void showInspector(ConversationInspectorPage page) {
    if (_disposed || inspectorBusy.value || selection.value == null) return;
    if (page == ConversationInspectorPage.threads) {
      showThreads();
      return;
    }
    ++_threadIntent;
    ++_navigationIntent;
    inspectorPage.value = page;
    threadSidebarOpen.value = true;
    final pane = threadPanel.value;
    if (pane != null) {
      pane.visibility.value = const ConversationVisibility();
      pane.reportSupplementalVisibility(const ConversationVisibility());
    }
  }

  final threadSidebarPage = ValueNotifier(ThreadSidebarPage.overview);
  final threadPanel = ValueNotifier<ChatController?>(null);
  final threadTargetRoot = ValueNotifier<String?>(null);
  final _attachmentComposer = ValueNotifier<String?>(null);
  ValueNotifier<String?> get attachmentComposer =>
      _parent?.attachmentComposer ?? _attachmentComposer;
  void focusAttachmentComposer(String key) {
    if (!_disposed && _parent?._disposed != true) {
      attachmentComposer.value = key;
    }
  }

  final messageReveal = ValueNotifier<MessageRevealRequest?>(null);
  bool get canUseThreadSidebar => backend is ConcurrentTimelineBackend;
  void showThreads() {
    if (_disposed ||
        inspectorBusy.value ||
        !canUseThreadSidebar ||
        selection.value == null) {
      return;
    }
    ++_threadIntent;
    ++_navigationIntent;
    inspectorPage.value = ConversationInspectorPage.threads;
    threadSidebarOpen.value = true;
    threadSidebarPage.value = ThreadSidebarPage.overview;
    final pane = threadPanel.value;
    if (pane != null) {
      pane.visibility.value = const ConversationVisibility();
      pane.reportSupplementalVisibility(const ConversationVisibility());
      pane.viewAtLiveEnd.value = false;
    }
  }

  final threadWarning = ValueNotifier<String?>(null);
  int _threadIntent = 0;
  Future<void> _openingThread = Future.value();
  Future<void> _closingThread = Future.value();

  Future<void> openThread(
    ChatRoom room,
    String rootEventId, {
    String? eventId,
  }) => _whileOpen(() => _openThread(room, rootEventId, eventId: eventId));

  Future<void> _openThread(
    ChatRoom room,
    String rootEventId, {
    String? eventId,
  }) async {
    if (_disposed || inspectorBusy.value || !canUseThreads) return;
    _navigationIntent++;
    if (_parent != null || backend is! ConcurrentTimelineBackend) {
      await _openTimeline(room, threadRootId: rootEventId, eventId: eventId);
      return;
    }
    if (selection.value?.id != room.id) {
      final switching = selectRoom(room);
      final navigation = _navigationIntent;
      await switching;
      if (_disposed ||
          navigation != _navigationIntent ||
          selection.value?.id != room.id) {
        return;
      }
    }
    if (_disposed) return;
    threadSidebarOpen.value = true;
    inspectorPage.value = ConversationInspectorPage.threads;
    threadSidebarPage.value = ThreadSidebarPage.thread;
    threadTargetRoot.value = rootEventId;
    final previousPane = threadPanel.value;
    if (previousPane != null &&
        previousPane.timeline.value.threadRootId != rootEventId) {
      previousPane.visibility.value = const ConversationVisibility();
      previousPane.reportSupplementalVisibility(const ConversationVisibility());
    }
    final intent = ++_threadIntent;
    threadWarning.value = null;
    final operation = _openSideThread(
      room,
      rootEventId,
      intent,
      _openingThread,
      eventId,
    );
    _openingThread = operation;
    await operation;
  }

  Future<void> _openSideThread(
    ChatRoom room,
    String rootEventId,
    int intent,
    Future<void> previous,
    String? eventId,
  ) async {
    try {
      await previous;
      await _closingThread;
      if (_disposed ||
          intent != _threadIntent ||
          selection.value?.id != room.id) {
        return;
      }
      final existing = threadPanel.value;
      if (existing != null) {
        if (existing.timeline.value.threadRootId == rootEventId &&
            existing.timeline.value.error == null) {
          if (eventId == null) return;
          if (existing.timeline.value.messages.any(
            (m) => m.eventId == eventId,
          )) {
            existing.messageReveal.value = MessageRevealRequest(eventId);
            return;
          }
        }
        if (existing.timeline.value.threadRootId != rootEventId ||
            existing.timeline.value.focusEventId != eventId ||
            existing.timeline.value.error != null) {
          await existing._openTimeline(
            room,
            threadRootId: rootEventId,
            eventId: eventId,
          );
        }
        return;
      }
      final view = await (backend as ConcurrentTimelineBackend)
          .createTimelineView();
      if (_disposed ||
          intent != _threadIntent ||
          selection.value?.id != room.id) {
        await view.shutdown();
        return;
      }
      final pane = ChatController._view(view, this);
      threadPanel.value = pane;
      await pane._openTimeline(
        room,
        threadRootId: rootEventId,
        eventId: eventId,
      );
    } catch (error) {
      if (!_disposed && intent == _threadIntent) {
        threadWarning.value = error is ChatFailure
            ? error.message
            : 'Could not open this thread. Try again.';
      }
    }
  }

  Future<void> closeThread({bool keepSidebar = false}) async {
    if (_parent != null) return _parent.closeThread(keepSidebar: keepSidebar);
    ++_threadIntent;
    threadSidebarOpen.value = keepSidebar;
    threadSidebarPage.value = ThreadSidebarPage.overview;
    final pane = threadPanel.value;
    threadPanel.value = null;
    threadTargetRoot.value = null;
    attachmentComposer.value = selection.value?.id;
    threadWarning.value = null;
    final previous = _closingThread;
    _closingThread = () async {
      await previous;
      try {
        await pane?.dispose();
      } catch (error) {
        if (!_disposed) {
          threadWarning.value = error is ChatFailure ? error.message : 'The thread could not finish closing. You can open another thread.';
        }
      }
    }();
    await _closingThread;
  }

  Future<void> returnToLive() async {
    final room = timeline.value.room;
    if (room == null) return;
    saveScrollAnchor(timeline.value.draftKey, null);
    if (timeline.value.threadRootId case final root?) {
      await openThread(room, root);
    } else {
      await selectRoom(room);
    }
  }

  Future<void> openMessageLink(String link, {bool Function()? isCurrent}) =>
      _whileOpen(() => _openMessageLink(link, isCurrent: isCurrent));

  Future<void> _openMessageLink(
    String link, {
    bool Function()? isCurrent,
  }) async {
    if (_disposed) return;
    if (_parent != null) {
      final generation = _generation;
      return _parent.openMessageLink(
        link,
        isCurrent: () =>
            !_disposed &&
            generation == _generation &&
            _parent.threadPanel.value == this &&
            isCurrent?.call() != false,
      );
    }
    if (backend is! EventNavigationBackend) {
      throw const ChatFailure('Message links require a Matrix account.');
    }
    final intent = ++_navigationIntent;
    final target = await (backend as EventNavigationBackend).resolveMessageLink(
      link,
    );
    if (_disposed ||
        intent != _navigationIntent ||
        isCurrent?.call() == false) {
      return;
    }
    final room = rooms.value
        .where((room) => room.id == target.roomId)
        .firstOrNull;
    if (room == null) {
      throw const ChatFailure('Join this room before opening its messages.');
    }
    await showMessageInConversation(room, target.eventId);
  }

  final _threadTargets = <(String, String), String>{};
  void _rememberThreadTargets(String room, List<ChatMessage> messages) {
    final owner = _parent ?? this;
    for (final message in messages) {
      if (message.eventId != null &&
          message.threadRootId != null &&
          message.eventId != message.threadRootId) {
        final key = (room, message.eventId!);
        owner._threadTargets.remove(key);
        owner._threadTargets[key] = message.threadRootId!;
      }
    }
    while (owner._threadTargets.length > 1000) {
      owner._threadTargets.remove(owner._threadTargets.keys.first);
    }
  }

  Future<void> _openTimeline(
    ChatRoom room, {
    String? eventId,
    String? threadRootId,
    bool preservePosition = false,
  }) => _whileOpen(
    () => _openTimelineWork(
      room,
      eventId: eventId,
      threadRootId: threadRootId,
      preservePosition: preservePosition,
    ),
  );

  Future<void> _openTimelineWork(
    ChatRoom room, {
    String? eventId,
    String? threadRootId,
    bool preservePosition = false,
  }) async {
    if (_parent == null && selection.value?.id != room.id) {
      // Switching the main room must not wait for side-view teardown.
      // A later side open waits for its bounded view slot separately.
      unawaited(
        closeThread(
          keepSidebar:
              threadSidebarOpen.value &&
              threadSidebarPage.value == ThreadSidebarPage.overview,
        ),
      );
    }
    if (_parent == null &&
        eventId != null &&
        threadRootId == null &&
        backend is ConcurrentTimelineBackend) {
      final target = timeline.value.messages
          .where((m) => m.eventId == eventId)
          .firstOrNull;
      if ((target?.threadRootId ?? _threadTargets[(room.id, eventId)])
          case final root?) {
        if (root != eventId) {
          await openThread(room, root, eventId: eventId);
          return;
        }
      }
    }
    final draftKey = conversationKey(room.id, threadRootId);
    if (_parent == null &&
        selectedSpace.value != null &&
        !visibleRooms.any((r) => r.id == room.id)) {
      selectSpace(null, userInitiated: false);
    }
    final previousId = _generation;
    final generation = ++_generation;
    messageReveal.value = null;
    invitation.value = null;
    viewAtLiveEnd.value = false;
    visibility.value = const ConversationVisibility();
    supplementalVisibility.value = const ConversationVisibility();
    selection.value = room;
    if (_parent == null) attachmentComposer.value = room.id;
    _saveWorkspace(selectedRoom: room.id);
    _lastSequence = -1;
    final previousSubscription = _timelineSubscription;
    _timelineSubscription = null;
    timeline.value = TimelineState(
      room: room,
      loading: true,
      focusEventId: eventId,
      threadRootId: threadRootId,
      navigationId: generation,
      preservePosition: preservePosition,
      canLoadNewer: eventId != null && backend is EventNavigationBackend,
    );
    // Cancellation need not wait for a slow native open to finish.
    if (previousSubscription != null) {
      unawaited(
        previousSubscription.cancel().catchError((Object _, StackTrace _) {
          if (!_disposed && generation == _generation) {
            readWarning.value =
                'Could not stop the previous conversation stream.';
          }
        }),
      );
    }
    try {
      await backend.closeTimeline(previousId);
    } catch (error) {
      if (!_disposed && generation == _generation) {
        timeline.value = timeline.value.copyWith(
          loading: false,
          canLoadEarlier: false,
          canLoadNewer: false,
          error: error is ChatFailure
              ? error.message
              : 'Could not switch conversations. Retry opening this room.',
        );
      }
      return;
    }
    if (_disposed || generation != _generation) return;
    final updates = threadRootId != null && backend is ThreadBackend
        ? (backend as ThreadBackend).watchThread(
            room.id,
            generation,
            threadRootId,
            eventId: eventId,
          )
        : eventId != null && backend is EventNavigationBackend
        ? (backend as EventNavigationBackend).watchEvent(
            room.id,
            generation,
            eventId,
          )
        : backend.watchTimeline(room.id, generation);
    _timelineSubscription = updates.listen(
      (batch) {
        if (_disposed ||
            generation != _generation ||
            batch.subscriptionId != generation ||
            batch.sequence <= _lastSequence) {
          return;
        }
        _lastSequence = batch.sequence;
        _rememberThreadTargets(room.id, batch.messages);
        if (_parent == null &&
            eventId != null &&
            threadRootId == null &&
            backend is ConcurrentTimelineBackend) {
          final target = batch.messages
              .where((m) => m.eventId == eventId)
              .firstOrNull;
          if (target?.threadRootId case final root?) {
            if (root != eventId) {
              unawaited(_redirectThreadLink(room, root, eventId));
              return;
            }
          }
        }
        final messages = threadRootId == null
            ? batch.messages
            : _threadMessages(batch.messages, threadRootId);
        final composition = compositionFor(draftKey);
        if (composition != null) {
          final target = messages
              .where(
                (message) => composition.target.eventId != null
                    ? message.eventId == composition.target.eventId
                    : composition.target.transactionId != null
                    ? message.transactionId == composition.target.transactionId
                    : composition.targetLoaded &&
                          message.id == composition.target.id,
              )
              .firstOrNull;
          var targetFits = true;
          if (target != null) {
            try {
              _checkComposition(
                draftKey,
                MessageComposition(composition.kind, target),
                composerTextFor(draftKey),
              );
            } on ChatFailure {
              targetFits = false;
            }
          }
          if (target != null && !targetFits) {
            if (composition.targetLoaded) {
              compositions.value = {
                ...compositions.value,
                draftKey: MessageComposition(
                  composition.kind,
                  composition.target,
                  intent: composition.intent,
                  targetLoaded: false,
                ),
              };
            }
          } else if (target != null &&
              (!composition.targetLoaded ||
                  target.id != composition.target.id ||
                  target.eventId != composition.target.eventId ||
                  target.transactionId != composition.target.transactionId ||
                  target.body != composition.target.body ||
                  target.kind != composition.target.kind ||
                  target.canReply != composition.target.canReply ||
                  target.canEdit != composition.target.canEdit)) {
            compositions.value = {
              ...compositions.value,
              draftKey: MessageComposition(
                composition.kind,
                target,
                intent: composition.intent,
              ),
            };
          }
        }
        final previous = timeline.value;
        timeline.value = TimelineState(
          room: selection.value ?? room,
          messages: List.unmodifiable(
            threadRootId == null
                ? messages.where(
                    (message) =>
                        message.threadRootId == null ||
                        message.threadRootId == message.eventId,
                  )
                : messages,
          ),
          readEventId: batch.readEventId,
          fullyReadEventId: batch.fullyReadEventId,
          readStartKnown: batch.readStartKnown,
          focusEventId: eventId,
          threadRootId: threadRootId,
          navigationId: generation,
          preservePosition: preservePosition,
          loadingNewer: previous.loadingNewer,
          canLoadNewer:
              previous.canLoadNewer &&
              (batch.messages.length < 500 ||
                  threadRootId != null && backend is EventNavigationBackend),
          loadingEarlier: previous.loadingEarlier,
          canLoadEarlier:
              previous.canLoadEarlier &&
              (batch.messages.length < 500 ||
                  threadRootId != null && backend is EventNavigationBackend),
        );
        reads.timelineUpdate(timeline.value);
        if (_parent == null) _refreshThreadOrigin();
        _projectRooms();
        if (batch.sequence == 0 &&
            eventId != null &&
            !batch.messages.any((m) => m.eventId == eventId)) {
          timeline.value = timeline.value.copyWith(
            error: 'This message is unavailable. You can return to the latest messages.',
            canLoadEarlier: false,
            canLoadNewer: false,
          );
        }
        if (eventId == null && batch.sequence == 0) {
          if (threadRootId != null) {
            unawaited(_loadThreadHistory(generation));
          } else if (batch.messages.isEmpty) {
            unawaited(loadEarlier());
          }
        }
      },
      onError: (Object error) {
        if (_disposed || generation != _generation) return;
        timeline.value = timeline.value.copyWith(
          loading: false,
          loadingEarlier: false,
          loadingNewer: false,
          canLoadEarlier: false,
          canLoadNewer: false,
          error: error is ChatFailure
              ? error.message
              : 'Could not open this conversation.',
        );
      },
    );
    _pauseForShutdown(_timelineSubscription);
  }

  Future<void> _redirectThreadLink(ChatRoom room, String root, String event) =>
      _whileOpen(() => _redirectThreadLinkWork(room, root, event));

  Future<void> _redirectThreadLinkWork(
    ChatRoom room,
    String root,
    String event,
  ) async {
    final intent = _navigationIntent;
    await _openTimeline(room);
    if (!_disposed &&
        intent == _navigationIntent &&
        selection.value?.id == room.id) {
      await openThread(room, root, eventId: event);
    }
  }

  List<ChatMessage> _threadMessages(List<ChatMessage> messages, String root) {
    _threadOriginFromParent = false;
    if (_parent == null || messages.any((m) => m.eventId == root)) {
      return messages;
    }
    final origin = _parent.timeline.value.messages
        .where((m) => m.eventId == root)
        .firstOrNull;
    if (origin == null) return messages;
    _threadOriginFromParent = true;
    return [
      origin,
      ...messages.skip(messages.length > 499 ? messages.length - 499 : 0),
    ];
  }

  void _refreshThreadOrigin() {
    final pane = threadPanel.value;
    if (pane == null || pane._disposed) return;
    final root = pane.timeline.value.threadRootId;
    if (root == null) return;
    final fresh = timeline.value.messages
        .where((m) => m.eventId == root)
        .firstOrNull;
    final old = pane.timeline.value.messages
        .where((m) => m.eventId == root)
        .firstOrNull;
    if (fresh == null ||
        old == null ||
        fresh.body == old.body &&
            fresh.kind == old.kind &&
            fresh.senderName == old.senderName &&
            fresh.authenticity == old.authenticity &&
            fresh.attachment?.contentRevision ==
                old.attachment?.contentRevision) {
      return;
    }
    pane.timeline.value = pane.timeline.value.copyWith(
      messages: [
        for (final message in pane.timeline.value.messages)
          if (message.eventId == root)
            pane._threadOriginFromParent ? fresh : fresh.copyWith(id: old.id)
          else
            message,
      ],
      error: pane.timeline.value.error,
    );
    pane.reads.timelineUpdate(pane.timeline.value);
  }

  Future<void> loadEarlier() => _paginate(newer: false);
  Future<void> loadNewer() => _paginate(newer: true);

  Future<void> _loadThreadHistory(int generation) =>
      _whileOpen(() => _loadThreadHistoryWork(generation));

  Future<void> _loadThreadHistoryWork(int generation) async {
    // A thread initially contains only cached replies. Fill its existing
    // bounded window without making the reader click once per SDK page.
    // Event-link contexts keep their requested position. Bound attempts too,
    // since filtered/undecryptable pages need not add visible messages.
    // Leave the initial stream callback before a backend can publish a page.
    await Future<void>.delayed(Duration.zero);
    for (var page = 0; page < 20; page++) {
      final state = timeline.value;
      if (_disposed ||
          generation != _generation ||
          !state.isThread ||
          state.focusEventId != null ||
          state.loading ||
          state.loadingEarlier ||
          !state.canLoadEarlier ||
          state.error != null) {
        return;
      }
      if (state.messages.length >= 500) return;
      await loadEarlier();
      // Allow native stream snapshots to catch up with the pagination reply.
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> _paginate({required bool newer}) =>
      _whileOpen(() => _paginateWork(newer: newer));

  Future<void> _paginateWork({required bool newer}) async {
    final state = timeline.value;
    if (state.room == null ||
        state.loading ||
        state.loadingEarlier ||
        state.loadingNewer ||
        (newer ? !state.canLoadNewer : !state.canLoadEarlier)) {
      return;
    }
    final generation = _generation;
    if (state.isThread &&
        state.messages.length >= 500 &&
        backend is EventNavigationBackend) {
      final candidates = state.messages
          .where((m) => m.eventId != null && m.eventId != state.threadRootId)
          .toList();
      if (candidates.isNotEmpty) {
        final saved = workspace.scrollAnchors[state.draftKey]?.eventId;
        final target =
            saved != null && candidates.any((m) => m.eventId == saved)
            ? saved
            : (newer ? candidates.last : candidates.first).eventId!;
        await _openTimeline(
          state.room!,
          threadRootId: state.threadRootId,
          eventId: target,
          preservePosition: true,
        );
        return;
      }
    }
    timeline.value = state.copyWith(
      loadingEarlier: !newer,
      loadingNewer: newer,
    );
    try {
      final end = newer
          ? await (backend as EventNavigationBackend).loadNewer(generation)
          : await backend.loadEarlier(generation);
      if (_disposed || generation != _generation) return;
      final current = timeline.value;
      timeline.value = current.copyWith(
        loadingEarlier: false,
        loadingNewer: false,
        canLoadEarlier: newer
            ? current.canLoadEarlier
            : !end &&
                  (current.messages.length < 500 ||
                      current.isThread && backend is EventNavigationBackend),
        canLoadNewer: newer
            ? !end &&
                  (current.messages.length < 500 ||
                      current.isThread && backend is EventNavigationBackend)
            : current.canLoadNewer,
      );
      reads.timelineUpdate(timeline.value);
      _projectRooms();
    } catch (error) {
      if (_disposed || generation != _generation) return;
      timeline.value = timeline.value.copyWith(
        loadingEarlier: false,
        loadingNewer: false,
        error: error is ChatFailure
            ? error.message
            : 'Could not load more messages.',
      );
    }
  }

  Future<void> sendText(String roomId, String body) async {
    await finishBeforeShutdown(() => _sendText(roomId, body), isSend: true);
  }

  Future<void> _sendText(String roomId, String body) async {
    if (roomActions.value[roomId]?.busy == true) {
      throw const ChatFailure(
        'Wait for this room action to finish before sending.',
      );
    }
    final generation = _generation;
    await backend.sendText(roomId, body);
    if (draftFor(roomId) == body) {
      saveDraft(roomId, '');
      await flushLocalState();
    }
    await revealQueuedMessages(roomId, generation: generation);
  }

  Future<void> revealQueuedMessages(
    String room, {
    required int generation,
  }) async {
    if (!_disposed &&
        !preparingShutdown &&
        generation == _generation &&
        timeline.value.room?.id == room &&
        timeline.value.isHistorical) {
      await returnToLive();
    }
  }

  /// Dialogs may outlive the conversation they were opened from (e.g. Leave).
  /// The returned callback balances nested overlays without touching disposed state.
  VoidCallback obscureConversation() {
    if (_parent != null) return _parent.obscureConversation();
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

  Future<void> _clearTimeline() => _whileOpen(_clearTimelineWork);
  Future<void> _clearTimelineWork() async {
    if (_disposed) return;
    _navigationIntent++;
    if (_parent == null) unawaited(closeThread());
    final previous = _generation++;
    final subscription = _timelineSubscription;
    _timelineSubscription = null;
    selection.value = null;
    if (_parent == null) attachmentComposer.value = null;
    timeline.value = const TimelineState();
    viewAtLiveEnd.value = false;
    visibility.value = const ConversationVisibility();
    supplementalVisibility.value = const ConversationVisibility();
    _saveWorkspace(clearSelection: true);
    // Stop the native owner before awaiting stream cancellation.
    try {
      await backend.closeTimeline(previous);
    } catch (error) {
      if (!_disposed) {
        readWarning.value = error is ChatFailure
            ? error.message
            : 'Could not close the conversation. Try opening it again.';
      }
    } finally {
      try {
        await subscription?.cancel();
      } catch (_) {
        if (!_disposed) {
          readWarning.value = 'Could not stop conversation updates.';
        }
      }
    }
  }

  Future<void> selectInvitation(RoomInvitation value) async {
    if (_disposed || invitation.value?.id == value.id) return;
    final closing = _clearTimeline();
    invitation.value = value;
    await closing;
  }

  void closeInvitation() {
    if (!_disposed) invitation.value = null;
  }

  void _reconcileInvitation() {
    final selected = invitation.value;
    if (selected == null || roomActions.value[selected.id]?.busy == true) {
      return;
    }
    final current = invitations.value
        .where((value) => value.id == selected.id)
        .firstOrNull;
    if (current != null) {
      invitation.value = current;
      return;
    }
    invitation.value = null;
    final joined = rooms.value
        .where((room) => room.id == selected.id)
        .firstOrNull;
    if (joined != null) unawaited(selectRoom(joined));
  }

  Future<void> _runRoomAction(
    String key,
    String operation,
    Future<void> Function() action,
  ) => _whileOpen(() => _performRoomAction(key, operation, action));

  Future<void> _performRoomAction(
    String key,
    String operation,
    Future<void> Function() action,
  ) async {
    if (_disposed) return;
    final pending = _roomRequests[key];
    if (pending != null) return pending;
    roomActions.value = {
      ...roomActions.value,
      key: RoomActionState(operation: operation),
    };
    final request = Future<void>.microtask(action);
    _roomRequests[key] = request;
    String? message;
    try {
      await request;
    } catch (error) {
      message = error is ChatFailure ? error.message : 'Could not complete this room action. Check your connection and try again.';
      throw ChatFailure(message);
    } finally {
      _roomRequests.remove(key);
      if (!_disposed) {
        roomActions.value = {
          ...roomActions.value,
          key: RoomActionState(error: message),
        };
        _reconcileInvitation();
      }
    }
  }

  ChatRoom _joined(RoomChange change) {
    final room = change.room;
    if (room == null) {
      throw const ChatFailure(
        'The joined conversation is not available yet. Wait for sync and try again.',
      );
    }
    _minimumRoomRevision = change.revision > _minimumRoomRevision
        ? change.revision
        : _minimumRoomRevision;
    _rawRooms = List.unmodifiable(
      [..._rawRooms.where((value) => value.id != room.id), room]
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase())),
    );
    reads.roomUpdate(room);
    _projectRooms();
    invitations.value = List.unmodifiable(
      invitations.value.where((value) => value.id != room.id),
    );
    return room;
  }

  Future<void> startDirectMessage(String user) =>
      _runRoomAction('new-dm', 'Starting conversation', () async {
        final change = await _roomBackend.startDirectMessage(user.trim());
        if (!_disposed) await selectRoom(_joined(change));
      });

  Future<void> createPrivateRoom(String name, String topic) =>
      _runRoomAction('create-room', 'Creating room', () async {
        if (backend is! RoomDirectoryBackend) {
          throw const ChatFailure('Room creation requires a Matrix account.');
        }
        final change = await (backend as RoomDirectoryBackend)
            .createPrivateRoom(name.trim(), topic);
        if (!_disposed) await selectRoom(_joined(change));
      });

  Future<void> joinRoom(String target) =>
      _runRoomAction('join-room', 'Joining room', () async {
        final change = await _roomBackend.joinRoom(target.trim());
        if (!_disposed) await selectRoom(_joined(change));
      });

  Future<void> acceptInvitation(RoomInvitation value) =>
      _runRoomAction(value.id, 'Joining', () async {
        final change = await _roomBackend.acceptInvitation(value.id);
        if (_disposed) return;
        final room = _joined(change);
        if (invitation.value?.id == value.id) await selectRoom(room);
      });

  Future<void> declineInvitation(RoomInvitation value) =>
      _runRoomAction(value.id, 'Declining', () async {
        final change = await _roomBackend.declineInvitation(value.id);
        if (_disposed) return;
        _minimumRoomRevision = change.revision > _minimumRoomRevision
            ? change.revision
            : _minimumRoomRevision;
        invitations.value = List.unmodifiable(
          invitations.value.where((item) => item.id != value.id),
        );
        if (invitation.value?.id == value.id) invitation.value = null;
      });

  Future<void> leaveRoom(ChatRoom room) =>
      _runRoomAction(room.id, 'Leaving', () async {
        final change = await _roomBackend.leaveRoom(room.id);
        if (_disposed) return;
        _minimumRoomRevision = change.revision > _minimumRoomRevision
            ? change.revision
            : _minimumRoomRevision;
        _rawRooms = List.unmodifiable(
          _rawRooms.where((item) => item.id != room.id),
        );
        reads.forget(room.id);
        final contexts = {
          ..._drafts.keys,
          ...compositions.value.keys,
          ..._workspace.scrollAnchors.keys,
        }.where((key) => conversationBelongsToRoom(key, room.id)).toList();
        for (final key in contexts) {
          saveScrollAnchor(key, null);
          _drafts.remove(key);
          cancelComposition(key);
        }
        threadReads.value = Map.unmodifiable(
          Map.of(threadReads.value)
            ..removeWhere((_, position) => position.roomId == room.id),
        );
        if (selectedSpace.value == room.id) selectedSpace.value = null;
        _projectRooms();
        if (selection.value?.id == room.id) await _clearTimeline();
        if (!_disposed) {
          _saveWorkspace();
          await flushLocalState();
        }
      });

  Future<void> dispose() =>
      _disposal ??= _dispose().whenComplete(() => _disposal = null);

  void _prepareDisposal() {
    _disposed = true;
    if (_parent == null) {
      attachmentComposer.removeListener(_attachmentDropChanged);
      conversationObscured.removeListener(_attachmentDropChanged);
      selection.removeListener(_refreshInspectorBusy);
      attachmentDrops.dispose();
    }
    // Capture the owners before disposing presentation state. Retried actions
    // must never read a disposed notifier or reopen a detached thread pane.
    if (_parent == null && backend is ConcurrentTimelineBackend) {
      ++_threadIntent;
      final closingThread = _closingThread;
      final pane = threadPanel.value;
      threadPanel.value = null;
      _disposalSteps.add(() async => await closingThread);
      if (pane != null) _disposalSteps.add(pane.dispose);
    }
    if (_parent != null) {
      _disposalSteps.add(_workspaceOwner._workspaceWriter.flush);
    }
    _disposalSteps.add(() async {
      try {
        await _workspaceWriter.close();
      } catch (_) {
        // Normal quit checks and freezes persistence before disposing owners.
        // An owner already being removed must still report this failure, but
        // cannot leave retry timers writing to a closed or deleted account.
        await _workspaceWriter.close(discard: true);
        rethrow;
      }
    });
    final timelineSubscription = _timelineSubscription;
    _timelineSubscription = null;
    if (_parent != null) {
      final generation = _generation;
      _disposalSteps.add(() => backend.closeTimeline(generation));
      if (timelineSubscription != null) {
        _disposalSteps.add(timelineSubscription.cancel);
      }
    }
    _disposalSteps.add(backend.shutdown);
    if (_parent == null && backend is ConcurrentTimelineBackend) {
      final openingThread = _openingThread;
      _disposalSteps.add(() async => await openingThread);
    }
    final roomSubscription = _roomSubscription;
    _roomSubscription = null;
    if (roomSubscription != null) _disposalSteps.add(roomSubscription.cancel);
    if (_parent == null && timelineSubscription != null) {
      _disposalSteps.add(timelineSubscription.cancel);
    }
    final verificationSubscription = _verificationSubscription;
    _verificationSubscription = null;
    if (verificationSubscription != null) {
      _disposalSteps.add(verificationSubscription.cancel);
    }
  }

  Future<void> _dispose() async {
    if (!_disposed) _prepareDisposal();
    Object? firstError;
    StackTrace? firstStack;
    for (final action in _disposalSteps.toList()) {
      try {
        await action();
        _disposalSteps.remove(action);
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }
    _disposePresentation();
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }

  void _disposePresentation() {
    if (_presentationDisposed) return;
    _presentationDisposed = true;
    threadSidebarOpen.dispose();
    inspectorPage.dispose();
    inspectorBusy.dispose();
    _inspectorOperations.clear();
    threadSidebarPage.dispose();
    threadPanel.dispose();
    threadTargetRoot.dispose();
    messageReveal.dispose();
    _attachmentComposer.dispose();
    threadWarning.dispose();
    verificationOffers.dispose();
    if (_parent == null) threadReads.dispose();
    selectedSpace.dispose();
    if (_parent == null) rooms.dispose();
    selection.dispose();
    if (_parent == null) connection.dispose();
    timeline.dispose();
    viewAtLiveEnd.dispose();
    notificationEvent.dispose();
    if (_parent == null) conversationObscured.dispose();
    reads.removeListener(_readChanged);
    reads.dispose();
    if (_parent == null) shareReadReceipts.dispose();
    if (_parent == null) readWarning.dispose();
    visibility.dispose();
    supplementalVisibility.dispose();
    invitations.dispose();
    invitation.dispose();
    if (_parent == null) roomActions.dispose();
    if (_parent == null) compositions.dispose();
    if (_parent == null) messageRequests.dispose();
  }
}
