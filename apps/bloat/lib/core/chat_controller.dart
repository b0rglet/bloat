import 'composer_state.dart';
import 'conversation_cache.dart';
import 'chat_account_state.dart';
import 'attachment_drop_state.dart';

import 'appearance.dart';
import 'conversation_tools_backend.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'chat_backend.dart';
import 'thread_backend.dart';
import 'thread_names.dart';
import 'account_backend.dart';
import 'event_navigation_backend.dart';
import 'models.dart';
import 'workspace.dart';
import 'room_management_backend.dart';
import 'room_notification_backend.dart';
import 'room_directory_backend.dart';
import 'room_avatar_cache.dart';
import 'room_features_backend.dart' show RoomAvatarBackend;
import 'read_state.dart';
import 'scroll_anchor.dart';
import 'message_actions_backend.dart';
import 'message_history_backend.dart';
import 'poll_backend.dart';
import 'picker_recents.dart';
import 'sticker_backend.dart';
import 'time_command.dart';
import 'call_backend.dart';
import 'call_coordinator.dart';

class ChatController {
  ChatController(this.backend, {ConversationCache? cache})
    : conversationCache = cache ?? ConversationCache(),
      _cacheOwner = Object(),
      _parent = null,
      _account = ChatAccountState(
        roomAvatars: backend is RoomAvatarBackend
            ? RoomAvatarCache(backend as RoomAvatarBackend)
            : null,
        persistence: backend is WorkspaceBackend
            ? backend as WorkspaceBackend
            : null,
      ) {
    _initialize();
  }
  ChatController._view(this.backend, ChatController parent, this._account)
    : _parent = parent,
      _cacheOwner = parent._cacheOwner,
      conversationCache = parent.conversationCache {
    _initialize();
  }
  final ChatController? _parent;
  final ChatAccountState _account;
  final ConversationCache conversationCache;
  final Object _cacheOwner;

  List<ChatMessage>? cachedMessages(
    String room,
    String? thread, {
    String? focus,
    bool showJoinsAndLeaves = false,
  }) => conversationCache.lookup(
    _cacheOwner,
    room,
    thread,
    focus: focus,
    showJoinsAndLeaves: showJoinsAndLeaves,
  );

  String? get requestedThreadFocus => _requestedThreadFocus;

  bool _snapshotCacheable = false;
  Set<String> _cacheMembership = const {};

  void invalidateConversationCache() {
    final owner = _parent ?? this;
    owner._snapshotCacheable = false;
    owner.threadPanel.value?._snapshotCacheable = false;
    conversationCache.forgetAccount(_cacheOwner);
  }

  void _rememberMessages() {
    final state = timeline.value;
    final owner = _parent ?? this;
    if (_snapshotCacheable &&
        !owner._roomSyncRejected &&
        _lastSequence >= 0 &&
        owner._rawRooms.any((r) => r.id == state.room?.id)) {
      conversationCache.store(_cacheOwner, state);
    }
  }

  bool get isThreadPane => _parent != null;

  void _initialize() {
    if (_parent == null) selection.addListener(_refreshInspectorBusy);
    selectedSpace.value = _workspace.selectedSpaceId;
    // Each rendered pane has its own coverage/order. Thread coverage must not
    // replace the room's window or advance its fully-read frontier.
    reads = ReadTracker(_parent == null ? _workspace.readProgress : {});
    if (_parent == null) reads.addListener(_readChanged);
  }

  final ChatBackend backend;
  RoomAvatarCache? get roomAvatars => _account.roomAvatars;

  /// The account's calls, shared with its thread views. Null where the
  /// backend has no calls.
  late final CallCoordinator? calls =
      _parent?.calls ??
      (backend is CallBackend ? CallCoordinator(backend as CallBackend) : null);
  late final ThreadNamesController threadNames =
      _parent?.threadNames ?? ThreadNamesController(backend);

  /// Account security belongs to the original account owner, even when this
  /// controller renders a restricted, independently numbered timeline view.
  ChatBackend get accountBackend => _parent?.accountBackend ?? backend;
  ValueNotifier<List<ChatRoom>> get rooms => _account.rooms;
  ValueNotifier<Map<String, PendingChange>> get sendIssues =>
      _account.sendIssues;
  final verificationOffers = ValueNotifier<List<DeviceVerificationOffer>>(
    const [],
  );
  StreamSubscription<List<DeviceVerificationOffer>>? _verificationSubscription;
  ValueNotifier<Map<String, ThreadReadPosition>> get threadReads =>
      _account.threadReads;
  AttachmentDropState get attachmentDrops => _account.attachmentDrops;
  bool recordThreadRead(String room, String root, String event) {
    if (_disposed || _account.disposed) return false;
    if (!threadReadFits(ThreadReadPosition(room, root, event))) {
      readWarning.value = 'This message has an unsupported identifier; its thread read position has not been saved.';
      return false;
    }
    final key = conversationKey(room, root);
    if (timeline.value.room?.id == room &&
        timeline.value.threadRootId == root) {
      final messages = timeline.value.messages;
      final message = messages.where((m) => m.eventId == event).firstOrNull;
      if (message == null) return false;
      _parent?.reads.recordThreadViewed(room, message);
      // The account retains ordering beyond pane disposal and acknowledgement.
      // Pending workspace positions also seed this fence after process restore.
      final previous = _account.threadReceiptFrontier(key);
      final nextIndex = messages.indexWhere((m) => m.eventId == event);
      final previousIndex = messages.indexWhere((m) => m.eventId == previous);
      if (previous == event ||
          previous != null &&
              (previous != root &&
                      previousIndex < 0 &&
                      timeline.value.isHistorical ||
                  previousIndex >= 0 && nextIndex < previousIndex)) {
        return true;
      }
    }
    // The root belongs to the room's timeline, where viewing it counts. A
    // thread receipt on it reads no reply, and Synapse refuses one until the
    // thread has a reply, so a thread opened to reply would stay unread.
    if (event == root) return true;
    final admitted = _account.recordThreadRead(
      ThreadReadPosition(room, root, event),
    );
    (_parent ?? this)._updateReadCapacityWarning();
    if (admitted) {
      _saveWorkspace();
    }
    return admitted || threadReads.value[key]?.eventId == event;
  }

  void acknowledgeThreadRead(String key, ThreadReadPosition position) {
    if (_account.acknowledgeThreadRead(key, position)) {
      (_parent ?? this)._updateReadCapacityWarning();
      _saveWorkspace();
    }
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

  List<ChatRoom> get joinedSpaces =>
      rooms.value.where((room) => room.isSpace).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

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
  ValueNotifier<Map<String, RoomActionState>> get roomActions =>
      _account.roomActions;
  final Map<String, Future<void>> _roomRequests = {};
  int _minimumRoomRevision = 0;
  bool get canManageRooms => backend is RoomManagementBackend;
  bool get canConfigureRoomNotifications => backend is RoomNotificationBackend;
  RoomManagementBackend get _roomBackend {
    if (backend is! RoomManagementBackend) {
      throw const ChatFailure('Sign in to Matrix to manage conversations.');
    }
    return backend as RoomManagementBackend;
  }

  late final ReadTracker reads;
  ValueNotifier<({bool send, bool show})> get typingPreferences =>
      _account.typingPreferences;
  void recordTyping(Object owner, String room) {
    final source = accountBackend;
    if (!_disposed &&
        typingPreferences.value.send &&
        source is ConversationToolsBackend) {
      _account.typingActivity.edited(
        owner,
        source as ConversationToolsBackend,
        room,
      );
    }
  }

  void stopTyping(Object owner) => _account.typingActivity.stop(owner);
  void setTypingPreferences({bool? send, bool? show}) {
    if (_disposed) return;
    final current = typingPreferences.value;
    typingPreferences.value = (
      send: send ?? current.send,
      show: show ?? current.show,
    );
    if (!typingPreferences.value.send) _account.typingActivity.clear();
    _saveWorkspace();
  }

  ValueNotifier<bool> get shareReadReceipts => _account.shareReadReceipts;

  /// Whether this account's syncs mark it online for people who share a
  /// room with it. Off by default.
  ValueNotifier<bool> get sharePresence => _account.sharePresence;

  void setSharePresence(bool value) {
    if (_disposed || sharePresence.value == value) return;
    if (_parent != null) {
      _parent.setSharePresence(value);
      return;
    }
    sharePresence.value = value;
    _applySharePresence();
    _saveWorkspace();
  }

  void _applySharePresence() {
    if (backend case final PresenceBackend presence) {
      // Every sync carries it too; a failure here only delays it.
      unawaited(
        presence
            .setSharePresence(sharePresence.value)
            .catchError((Object _) {}),
      );
    }
  }

  int get readReceiptSharingRevision => _account.readReceiptSharingRevision;
  ValueNotifier<String?> get readWarning => _account.readWarning;
  String? get threadReadCapacityWarning => _account.threadReadCapacityWarning;
  String? get readCapacityWarning =>
      threadReadCapacityWarning ?? reads.capacityWarning;
  final visibility = ValueNotifier(const ConversationVisibility());
  final supplementalVisibility = ValueNotifier(const ConversationVisibility());
  void reportSupplementalVisibility(ConversationVisibility report) {
    if (!_disposed) supplementalVisibility.value = report;
  }

  int get timelineGeneration => _generation;
  List<ChatRoom> _rawRooms = const [];
  final selection = ValueNotifier<ChatRoom?>(null);
  ValueNotifier<ConnectionStatus> get connection => _account.connection;
  final timeline = ValueNotifier(const TimelineState());
  // Set only after the live end has actually been laid out by the conversation.
  final viewAtLiveEnd = ValueNotifier(false);
  final unreadDivider = ValueNotifier<String?>(null);
  bool _readViewActive = true;
  String? _dismissedUnread;

  void setReadViewActive(bool active) {
    if (_disposed || _readViewActive == active) return;
    _readViewActive = active;
    if (!active) {
      _dismissedUnread = null;
      unreadDivider.value = null;
    }
    _captureUnreadDivider(entering: true);
  }

  void _captureUnreadDivider({bool entering = false}) {
    final state = timeline.value;
    final room = state.room;
    if (unreadDivider.value != null ||
        room == null ||
        state.loading ||
        state.isHistorical) {
      return;
    }
    // A saved scroll position means the reader was above the live end in
    // the last settled layout. A sync or receipt can arrive between frames.
    if (entering ||
        !_readViewActive ||
        _workspace.scrollAnchors.containsKey(state.draftKey)) {
      final first = reads.firstUnread(room.id);
      if (first != _dismissedUnread) unreadDivider.value = first;
    }
  }

  void _dismissUnreadDivider(String room) {
    if (!_readViewActive) return;
    _dismissedUnread = reads.firstUnread(room);
    unreadDivider.value = null;
  }

  final showLatestReply = ValueNotifier(0);
  final notificationEvent = ValueNotifier<String?>(null);
  ValueNotifier<bool> get conversationObscured => _account.conversationObscured;
  ComposerState get _composer => _account.composer;
  ValueNotifier<Map<String, MessageComposition>> get compositions =>
      _composer.compositions;
  ValueListenable<Map<String, Object>> get pendingSubmissions =>
      _composer.pendingSubmissions;
  ValueNotifier<Set<String>> get messageRequests => _account.messageRequests;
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

  bool canForwardMessage(ChatMessage message) =>
      message.eventId != null &&
      (message.kind == MessageKind.text ||
          message.kind == MessageKind.sticker) &&
      backendForMessage(message) is MessageForwardingBackend;

  MessageActionsBackend _actionsFor(ChatMessage message) {
    final owner = backendForMessage(message);
    if (owner is! MessageActionsBackend) {
      throw const ChatFailure('Sign in to Matrix to change messages.');
    }
    return owner as MessageActionsBackend;
  }

  MessageComposition? compositionFor(String room) =>
      _composer.compositionFor(room);
  String composerTextFor(String room) => _composer.textFor(room);
  int get composerEditRevision => _account.composerEditRevision;

  /// Explicit composer work wins over older restoration and notification opens.
  /// SDK publications and restored drafts never call this interaction hook.
  void recordComposerInteraction() {
    if (!_disposed && _account.acceptingChanges) {
      _account.composerEditRevision++;
    }
  }

  void beginReply(String room, ChatMessage message) {
    if (!acceptingSends || !canActOnMessages || !message.canReply) return;
    _composer.beginReply(room, message);
    recordComposerInteraction();
    _saveWorkspace();
  }

  void beginEdit(String room, ChatMessage message) {
    if (!acceptingSends || !canActOnMessages || !message.canEdit) return;
    if (_composer.beginEdit(room, message)) {
      recordComposerInteraction();
      _saveWorkspace();
    }
  }

  Future<void> editLastSentMessage(
    String key, {
    required bool Function() isCurrent,
    required ValueChanged<String> onUnavailable,
  }) async {
    final state = timeline.value, room = state.room;
    if (room == null || state.draftKey != key || !canActOnMessages) return;
    final root = state.threadRootId;
    bool eligible(ChatMessage m) =>
        m.isOwn &&
        m.canEdit &&
        (root == null
            ? m.threadRootId == null || m.threadRootId == m.eventId
            : m.threadRootId == root && m.eventId != root);
    bool ready() =>
        acceptingSends &&
        isCurrent() &&
        timeline.value.draftKey == key &&
        _composer.textFor(key).isEmpty &&
        compositionFor(key) == null &&
        roomActions.value[room.id]?.blocksSending != true;

    if (!ready()) return;
    if (!state.isHistorical && !state.loading) {
      final last = state.messages.reversed.where(eligible).firstOrNull;
      if (last != null) {
        beginEdit(key, last);
        return;
      }
    }
    final lookup = backend;
    if (lookup is! LatestEditBackend) return;
    final generation = _generation;
    String? from;
    do {
      final page = await (lookup as LatestEditBackend).latestEditPage(
        room.id,
        threadRoot: root,
        from: from,
      );
      if (!ready() || generation != _generation) return;
      final id = page.eventId;
      if (id != null) {
        ChatMessage? target(List<ChatMessage> rows) =>
            rows.where((m) => m.eventId == id && eligible(m)).firstOrNull;
        final loaded = target(timeline.value.messages);
        if (loaded != null) {
          beginEdit(key, loaded);
        } else {
          await _openTimeline(
            room,
            eventId: id,
            threadRootId: root,
            onFirstMessages: (rows) {
              final message = target(rows);
              if (!ready()) return;
              if (message == null) {
                onUnavailable('That message is no longer editable.');
                return;
              }
              try {
                beginEdit(key, message);
              } on ChatFailure catch (error) {
                onUnavailable(error.message);
              }
            },
          );
        }
        return;
      }
      if (page.next == from) break;
      from = page.next;
    } while (from != null);
    onUnavailable(
      root == null
          ? 'No editable messages of yours in this room.'
          : 'No editable replies of yours in this thread.',
    );
  }

  void cancelComposition(String room) {
    if (_disposed || _account.workspaceFrozen) return;
    if (_composer.cancel(room)) {
      recordComposerInteraction();
      _saveWorkspace();
    }
  }

  bool saveComposerText(String room, String body) {
    if (_account.workspaceFrozen) return false;
    final changed = body != _composer.textFor(room);
    if (compositionFor(room)?.kind != CompositionKind.edit) {
      if (!saveDraft(room, body)) return false;
    } else {
      if (!_composer.saveText(room, body)) return false;
      _saveWorkspace();
    }
    // Restored text and caret changes do not claim user activity. Both panes
    // share the same account interaction boundary.
    if (changed) recordComposerInteraction();
    return true;
  }

  Future<void> submitMessage(
    String room,
    String body, {
    String? draftKey,
    String? threadRootId,
  }) => _withSubmission(
    draftKey ?? room,
    () => _submitMessage(
      room,
      body,
      draftKey: draftKey,
      threadRootId: threadRootId,
    ),
  );

  /// A caption belongs to the last file in this submission. A partial batch
  /// or a newly typed draft must remain available to the composer.
  Future<void> submitAttachments(
    String room,
    String key,
    String body,
    Future<bool> Function() queueFiles, {
    String? threadRoot,
  }) => _withSubmission(key, () async {
    if (compositionFor(key) != null ||
        roomActions.value[room]?.blocksSending == true) {
      return;
    }
    final intent = _composer.draftIntentFor(key), generation = _generation;
    if (!await queueFiles()) return;
    await _acknowledgeDraft(key, intent, body);
    await revealQueuedMessages(
      room,
      generation: generation,
      followReply: threadRoot != null,
    );
  });

  /// Compression can outlive a thread view. An already submitted file has
  /// explicit room and thread IDs, so its account can finish queuing it even
  /// after that view closes. Account shutdown and room blocks still win.
  ChatBackend? pendingAttachmentBackend(String room) {
    if (!_account.acceptingChanges ||
        roomActions.value[room]?.blocksSending == true) {
      return null;
    }
    return _disposed ? _parent?.backend : backend;
  }

  Future<void> _withSubmission(
    String key,
    Future<void> Function() action,
  ) => finishBeforeShutdown(() async {
    final submission = _composer.beginSubmission(key);
    if (submission == null) {
      throw const ChatFailure(
        'A message is already being queued in this conversation.',
      );
    }
    try {
      await action();
    } finally {
      // A replacement composer observes both busy-state release and any draft
      // acknowledgement made by the originating controller.
      if (!_account.disposed) _composer.finishSubmission(key, submission);
    }
  }, isSend: true);

  static final _timeCommand = RegExp(r'^/time(?:\s|$)');

  Future<void> _submitMessage(
    String room,
    String body, {
    String? draftKey,
    String? threadRootId,
  }) async {
    final key = draftKey ?? room;
    final composition = compositionFor(key);
    final generation = _generation;
    // `/time` is resolved here, in this device's zone and at this moment; the
    // native layer sends the resolved form. The draft is still acknowledged
    // by what was typed.
    var sent = body;
    final time =
        _timeCommand.hasMatch(body) &&
        accountBackend is ConversationToolsBackend;
    if (time && composition?.kind == CompositionKind.edit) {
      // An edit keeps its text as written. That is refused only when /time
      // is new to the message, so one that already starts with it (sent
      // with //time) can still be edited.
      if (!_timeCommand.hasMatch(composition!.target.body)) {
        throw const ChatFailure(timeCommandInEdit);
      }
    } else if (time) {
      final resolved = resolveTimeCommand(
        body.substring('/time'.length),
        now: DateTime.now(),
      );
      sent = resolved.command?.command ?? (throw ChatFailure(resolved.error!));
    }
    if (composition?.kind == CompositionKind.reply &&
        accountBackend is ConversationToolsBackend) {
      if (slashCommandInReplyError(body) case final error?) {
        throw ChatFailure(error);
      }
    }
    if (composition == null &&
        !time &&
        body.startsWith('/') &&
        !body.startsWith('//') &&
        accountBackend is ConversationToolsBackend) {
      final split = RegExp(r'^/(\w+)(?: +([\s\S]*))?$').firstMatch(body);
      if (split == null) {
        throw const ChatFailure(
          'Choose a slash command or use // to send a literal slash.',
        );
      }
      final command = split.group(1)!, argument = split.group(2)?.trim() ?? '';
      if (command != 'me' && command != 'slap') {
        final intent = _composer.draftIntentFor(key);
        final account = accountBackend;
        switch (command) {
          case 'invite':
            if (argument.isEmpty) {
              throw const ChatFailure('Use /invite @user:server.');
            }
            await (account as RoomDirectoryBackend).inviteRoomMember(
              room,
              argument,
            );
          case 'topic':
            if (argument.isEmpty) {
              throw const ChatFailure('Use /topic followed by the new topic.');
            }
            await (account as RoomDirectoryBackend).setRoomTopic(
              room,
              argument,
            );
          case 'join':
            if (argument.isEmpty) {
              throw const ChatFailure(
                'Use /join followed by a room address or ID.',
              );
            }
            await (_parent ?? this).joinRoom(argument);
          case 'dm':
            if (argument.isEmpty) {
              throw const ChatFailure('Use /dm @user:server.');
            }
            await (_parent ?? this).startDirectMessage(argument);
          default:
            throw const ChatFailure(
              'Unknown command. Use // to send a literal slash.',
            );
        }
        await _acknowledgeDraft(key, intent, body);
        return;
      }
      if (argument.isEmpty) {
        throw ChatFailure(
          command == 'slap'
              ? 'Use /slap followed by a name.'
              : 'Use /me followed by an action.',
        );
      }
    }
    if (composition == null) {
      if (threadRootId == null) return _sendText(room, sent, draft: body);
      if (backend is! ThreadBackend) {
        throw const ChatFailure('Threads require a Matrix account.');
      }
      final draftIntent = _composer.draftIntentFor(key);
      await (backend as ThreadBackend).sendThreadText(room, threadRootId, sent);
      await _acknowledgeDraft(key, draftIntent, body);
      if (timeline.value.threadRootId == threadRootId) {
        await revealQueuedMessages(
          room,
          generation: generation,
          followReply: true,
        );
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
    if (roomActions.value[room]?.blocksSending == true) {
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
        sent,
      );
    } else {
      await _actionsFor(composition.target)
          .replyMessage(room, composition.target.id, sent);
    }
    if (_account.acceptingChanges &&
        _composer.acknowledge(key, composition, body)) {
      _saveWorkspace();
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
    final owner = _account;
    if (_disposed ||
        owner.disposed ||
        messageRequests.value.contains('$room|$id')) {
      return;
    }
    final key = '$room|$id';
    messageRequests.value = {...messageRequests.value, key};
    try {
      await action();
    } finally {
      // A closed thread pane still shares this guard with its live owner.
      if (!owner.disposed) {
        messageRequests.value = Set.unmodifiable(
          Set.of(messageRequests.value)..remove(key),
        );
      }
    }
  }

  bool get canUsePolls => backend is PollBackend;

  /// A detached side pane can still hold its old selection for a frame while
  /// the parent opens a different thread or switches rooms.
  bool isCurrentComposer(String room, String? thread) {
    if (!acceptingSends ||
        selection.value?.id != room ||
        timeline.value.threadRootId != thread) {
      return false;
    }
    final parent = _parent;
    return parent == null ||
        (parent.selection.value?.id == room &&
            parent.threadTargetRoot.value == thread &&
            parent.threadPanel.value == this &&
            parent.threadSidebarOpen.value &&
            parent.threadSidebarPage.value == ThreadSidebarPage.thread &&
            parent.inspectorPage.value == ConversationInspectorPage.threads);
  }

  bool get canUseStickers => backend is StickerBackend;

  StickerBackend _stickerBackend(ChatBackend owner) {
    if (owner is! StickerBackend) {
      throw const ChatFailure('Sign in to Matrix to use stickers.');
    }
    return owner as StickerBackend;
  }

  /// Emoji and stickers recently chosen in this account's composers, and
  /// emoji it recently added as reactions.
  PickerRecents get pickerRecents => _workspace.recents;

  void useEmoji(String glyph) => _useRecent(pickerRecents.useEmoji(glyph));

  void useSticker(StickerPackChoice pack, StickerChoice sticker) => _useRecent(
    pickerRecents.useSticker((
      pack: pack.id,
      shortcode: sticker.shortcode,
      url: sticker.url,
    )),
  );

  void _useRecent(PickerRecents next) {
    if (_disposed || identical(next, pickerRecents)) return;
    _saveWorkspace(recents: next);
  }

  Future<StickerCatalogChoice> stickerPacks(String room) =>
      _stickerBackend(backend).stickerPacks(room);

  Future<Uint8List?> stickerThumbnail(String room, String url) =>
      _stickerBackend(backend).stickerThumbnail(room, url);

  Future<void> sendSticker(
    String room,
    StickerPackChoice pack,
    StickerChoice sticker, {
    String? threadRootId,
  }) => finishBeforeShutdown(() async {
    if (roomActions.value[room]?.blocksSending == true) {
      throw const ChatFailure(
        'Wait for this room action to finish before sending.',
      );
    }
    final generation = _generation;
    await _stickerBackend(backend).sendSticker(
      room,
      pack.id,
      sticker.shortcode,
      expectedUrl: sticker.url,
      threadRootId: threadRootId,
    );
    (_parent ?? this).useSticker(pack, sticker);
    await revealQueuedMessages(room, generation: generation);
  }, isSend: true);

  PollBackend _pollBackend(ChatBackend owner) {
    if (owner is! PollBackend) {
      throw const ChatFailure('Sign in to Matrix to use polls.');
    }
    return owner as PollBackend;
  }

  Future<void> createPoll(
    String room,
    String question,
    List<String> answers, {
    int maxSelections = 1,
    bool hideResults = false,
    String? threadRootId,
  }) => finishBeforeShutdown(() async {
    if (roomActions.value[room]?.blocksSending == true) {
      throw const ChatFailure(
        'Wait for this room action to finish before sending.',
      );
    }
    final generation = _generation;
    await _pollBackend(backend).createPoll(
      room,
      question,
      answers,
      maxSelections: maxSelections,
      hideResults: hideResults,
      threadRootId: threadRootId,
    );
    await revealQueuedMessages(room, generation: generation);
  }, isSend: true);

  Future<void> forwardMessage(
    String source,
    ChatMessage message,
    String destination,
  ) => finishBeforeShutdown(() async {
    final owner = backendForMessage(message);
    if (_disposed || owner is! MessageForwardingBackend) {
      throw const ChatFailure(
        'This conversation is no longer available for forwarding.',
      );
    }
    if (!rooms.value.any((room) => room.id == destination && !room.isSpace) ||
        roomActions.value[destination]?.blocksSending == true) {
      throw const ChatFailure(
        'This destination is unavailable for forwarding.',
      );
    }
    final main = _parent ?? this;
    final generation = main.timelineGeneration;
    await (owner as MessageForwardingBackend).forwardMessage(
      source,
      message.id,
      destination,
    );
    if (!main._disposed &&
        main.timelineGeneration == generation &&
        main.timeline.value.room?.id == destination &&
        !main.timeline.value.isThread) {
      main._dismissUnreadDivider(destination);
    }
  }, isSend: true);

  Future<void> votePoll(
    String room,
    ChatMessage message,
    List<String> answers,
  ) => finishBeforeShutdown(
    () => runMessageAction(
      room,
      message.id,
      () =>
          _pollBackend(backendForMessage(message))
              .votePoll(room, message.id, answers),
    ),
    isSend: true,
  );

  Future<void> endPoll(String room, ChatMessage message) =>
      finishBeforeShutdown(
        () => runMessageAction(
          room,
          message.id,
          () =>
              _pollBackend(backendForMessage(message))
                  .endPoll(room, message.id),
        ),
        isSend: true,
      );

  /// Toggles this account's reaction. An emoji it adds becomes a recent
  /// reaction for the quick reaction row; removing one changes nothing.
  Future<void> toggleReaction(String room, ChatMessage message, String key) {
    final adding = !message.reactions.any((r) => r.key == key && r.selected);
    return runMessageAction(room, message.id, () async {
      await _actionsFor(message).toggleReaction(room, message.id, key);
      if (adding) _useRecent(pickerRecents.useReaction(key));
    });
  }

  Future<void> redactMessage(String room, ChatMessage message) =>
      runMessageAction(room, message.id, () async {
        await _actionsFor(message).redactMessage(room, message.id);
        invalidateConversationCache();
      });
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
  Future<bool> recoverRoomSend(
    String room,
    PendingChange reviewed,
    SendRecoveryAction action, {
    String? waitingId,
  }) async {
    final recovery = accountBackend as RoomSendRecoveryBackend;
    final token = reviewed.reviewToken;
    if (token == null ||
        (action == SendRecoveryAction.cancelWaiting) != (waitingId != null)) {
      return false;
    }
    final transaction = waitingId ?? reviewed.transactionId;
    var applied = false;
    await runMessageAction(room, transaction, () async {
      applied = await recovery.recoverRoomSend(
        room,
        transaction,
        action,
        token,
      );
    });
    return applied;
  }

  final _replyLoads = <(int, String, String), Future<void>>{};
  Future<void> fetchReplyDetails(String room, ChatMessage message) {
    final key = (_generation, room, message.eventId ?? message.id);
    // Resolving the quote is a read. A slow lookup must not disable actions
    // on the reply, and rebuilding the visible row can reuse the request.
    return _replyLoads.putIfAbsent(
      key,
      () =>
          _whileOpen(
            () => _actionsFor(message).fetchReplyDetails(room, message.id),
          ).whenComplete(() {
            _replyLoads.remove(key);
          }),
    );
  }

  WorkspaceSnapshot get _workspace => _account.workspace;
  WorkspaceSnapshot get workspace => _account.workspace;
  ValueListenable<String?> get workspaceWarning => _account.workspaceWarning;
  Future<void> flushLocalState() => _account.flushWorkspace();
  Future<void> flushLocalStateChecked() => _account.flushWorkspaceChecked();
  Future<void> discardLocalState() => _account.discardWorkspace();

  bool get preparingShutdown => _account.preparingShutdown;
  bool get acceptingSends => !_disposed && _account.acceptingChanges;

  Future<void> finishBeforeShutdown(
    Future<void> Function() action, {
    bool isSend = false,
  }) => _account.finishBeforeShutdown(action, isSend: isSend);

  // Navigation, history and server-reconciled room actions must not hold the
  // process open. Publication is frozen at the final persistence boundary;
  // owner disposal makes their late completions inert.
  Future<void> _whileOpen(Future<void> Function() action) {
    if (_disposed || !_account.acceptingChanges) return Future.value();
    return Future<void>.sync(action);
  }

  Future<void> prepareWorkspaceShutdown({bool waitForSends = true}) {
    if (_parent != null) {
      return _parent.prepareWorkspaceShutdown(waitForSends: waitForSends);
    }
    return _account.prepareShutdown(
      subscriptions: [
        _roomSubscription,
        _timelineSubscription,
        threadPanel.value?._timelineSubscription,
      ],
      waitForSends: waitForSends,
    );
  }

  void freezeWorkspaceForShutdown() => _account.freezeWorkspace();
  void cancelWorkspaceShutdown() {
    _account.cancelShutdown();
    (_parent ?? this)._scheduleRoomSyncRetry();
  }

  StreamSubscription<RoomListUpdate>? _roomSubscription;
  static const _roomSyncBackoff = [
    Duration(seconds: 2),
    Duration(seconds: 10),
    Duration(seconds: 30),
  ];
  Timer? _roomSyncRetry;
  int _roomSyncRetries = 0;
  bool _roomSyncRejected = false;
  DateTime? _lastResumeRetry;
  bool get _canRetryRoomSync =>
      !_disposed &&
      !preparingShutdown &&
      _roomSubscription == null &&
      _roomSyncRejected;

  StreamSubscription<TimelineBatch>? _timelineSubscription;
  int _generation = 0;
  int _lastSequence = -1;
  bool _timelineWindowFull = false;
  bool _disposed = false;
  Future<void>? _disposal;
  final _disposalSteps = <Future<void> Function()>[];
  bool _presentationDisposed = false;

  void start() {
    if (_disposed || _parent != null) return;
    _applySharePresence();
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
    if (_roomSubscription == null && !_roomSyncRejected) _listenToRooms();
  }

  void _listenToRooms() {
    // Each subscription starts its sequence at zero. The SDK session, sync
    // position, timeline subscriptions and pending sends all stay in place.
    var lastSequence = -1;
    var rejected = false;
    _roomSubscription = backend.watchRooms().listen(
      (update) {
        if (_disposed) return;
        if (update.sequence != null && update.sequence! <= lastSequence) {
          return;
        }
        if (update.sequence != null) lastSequence = update.sequence!;
        rejected = update.status == ConnectionStatus.expired;
        if (rejected) _onRoomSyncRejection();
        if (update.status == ConnectionStatus.online) {
          _roomSyncRetries = 0;
          _roomSyncRejected = false;
          _lastResumeRetry = null;
        }
        connection.value =
            rejected ||
                (_roomSyncRejected &&
                    update.status == ConnectionStatus.connecting)
            ? ConnectionStatus.reconnecting
            : update.status;
        // A snapshot emitted before a completed membership command cannot undo
        // that command while its newer cached snapshot is crossing the bridge.
        if (update.actionRevision < _minimumRoomRevision) return;
        final issues = update.sendIssues;
        if (issues != null &&
            (sendIssues.value.isNotEmpty || issues.isNotEmpty)) {
          sendIssues.value = Map.unmodifiable(issues);
        }
        _rawRooms = List.unmodifiable(update.rooms);
        if (update.status == ConnectionStatus.online) {
          if (selectedSpace.value != null &&
              !_rawRooms.any((r) => r.isSpace && r.id == selectedSpace.value)) {
            selectedSpace.value = null;
            _saveWorkspace();
          }
          final joined = _rawRooms.map((room) => room.id).toSet();
          if (threadReads.value.values.any((p) => !joined.contains(p.roomId))) {
            threadReads.value = Map.unmodifiable(
              Map.of(threadReads.value)
                ..removeWhere((_, p) => !joined.contains(p.roomId)),
            );
            _saveWorkspace();
          }
          if (!setEquals(_cacheMembership, joined)) {
            conversationCache.retainRooms(_cacheOwner, joined);
            _cacheMembership = joined;
          }
          _roomThreadViews.removeWhere((id, _) => !joined.contains(id));
          _threadOverviewPages.removeWhere((id, _) => !joined.contains(id));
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
        _projectRooms();
        if (!listEquals(invitations.value, update.invitations)) {
          invitations.value = List.unmodifiable(update.invitations);
        }
        final selected = selection.value;
        if (selected != null) {
          final current = rooms.value
              .where((room) => room.id == selected.id)
              .firstOrNull;
          if (current == null) {
            unawaited(_clearTimeline());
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
        rejected =
            error is ChatFailure &&
            (error.kind == ChatFailureKind.sessionExpired ||
                error.kind == ChatFailureKind.authentication);
        if (rejected) {
          _onRoomSyncRejection();
          connection.value = ConnectionStatus.reconnecting;
          return;
        }
        connection.value =
            error is ChatFailure && error.kind == ChatFailureKind.network
            ? ConnectionStatus.reconnecting
            : ConnectionStatus.stopped;
        readWarning.value = error is ChatFailure
            ? error.message
            : 'The Matrix connection stopped. Reopen the account to reconnect.';
      },
      onDone: () {
        if (_disposed || !rejected) return;
        // The previous native owner has finished. Starting a second watch
        // while it still owns sync would leave the account disconnected.
        _roomSubscription = null;
        _scheduleRoomSyncRetry();
      },
    );
    _account.pauseIfPreparing(_roomSubscription);
  }

  void _onRoomSyncRejection() {
    if (!_roomSyncRejected) invalidateConversationCache();
    _roomSyncRejected = true;
  }

  void _scheduleRoomSyncRetry() {
    if (!_canRetryRoomSync) return;
    if (_roomSyncRetries >= _roomSyncBackoff.length) {
      connection.value = ConnectionStatus.expired;
      return;
    }
    _roomSyncRetry ??= Timer(_roomSyncBackoff[_roomSyncRetries], () {
      _roomSyncRetry = null;
      retryRoomSync();
    });
  }

  void retryRoomSync({bool onResume = false}) {
    if (_parent case final owner?) {
      owner.retryRoomSync(onResume: onResume);
      return;
    }
    if (!_canRetryRoomSync) return;
    if (onResume) {
      final now = DateTime.now();
      final last = _lastResumeRetry;
      if (last != null) {
        final elapsed = now.difference(last);
        if (!elapsed.isNegative && elapsed < const Duration(minutes: 1)) return;
      }
      _lastResumeRetry = now;
    }
    _roomSyncRetry?.cancel();
    _roomSyncRetry = null;
    if (_roomSyncRetries < _roomSyncBackoff.length) _roomSyncRetries++;
    _listenToRooms();
    connection.value = ConnectionStatus.reconnecting;
  }

  String? _readCapacityWarning;
  void _updateReadCapacityWarning() {
    final previous = _readCapacityWarning;
    _readCapacityWarning = readCapacityWarning;
    if (_readCapacityWarning != null || readWarning.value == previous) {
      readWarning.value = _readCapacityWarning;
    }
  }

  void _readChanged() {
    if (_disposed) return;
    _updateReadCapacityWarning();
    _saveWorkspace();
    unawaited(flushLocalState());
    _projectRooms();
  }

  void _projectRooms() {
    if (_disposed || _parent != null) return;
    final next = _rawRooms.map(reads.project).toList(growable: false);
    if (!listEquals(rooms.value, next)) rooms.value = List.unmodifiable(next);
    final selected = selection.value;
    if (selected != null) {
      final current = rooms.value
          .where((room) => room.id == selected.id)
          .firstOrNull;
      if (current != null && current != selected) {
        selection.value = current;
        timeline.value = timeline.value.withRoom(current);
        _captureUnreadDivider();
      }
    }
  }

  void setPublicReadReceipts(bool value) {
    if (_disposed || shareReadReceipts.value == value) return;
    if (_parent != null) {
      _parent.setPublicReadReceipts(value);
      return;
    }
    _account.readReceiptSharingRevision++;
    shareReadReceipts.value = value;
    reads.sharePreferenceChanged();
    _saveWorkspace();
  }

  Future<void> markRead(ChatRoom room) async {
    reads.markRead(room);
    await flushLocalState();
  }

  Future<void> markUnread(ChatRoom room) async {
    reads.remind(room.id);
    if (selection.value?.id == room.id) await _clearTimeline();
    await flushLocalState();
  }

  String draftFor(String roomId) => _composer.draftFor(roomId);

  bool saveDraft(String roomId, String text) {
    if (_disposed || _account.disposed || _account.workspaceFrozen) {
      return false;
    }
    if (!_composer.saveDraft(roomId, text)) return false;
    _saveWorkspace();
    return true;
  }

  void saveLayout({double? usernameWidth, double? sidebarWidth}) {
    if (_parent != null) return;
    final next = WorkspaceSnapshot(
      threadSort: _workspace.threadSort,
      appearance: _workspace.appearance,
      threadReads: threadReads.value,
      compositions: _workspace.compositions,
      drafts: _composer.drafts,
      selectedSpaceId: selectedSpace.value,
      selectedRoomId: _workspace.selectedRoomId,
      usernameWidth: usernameWidth ?? _workspace.usernameWidth,
      sidebarWidth: sidebarWidth ?? _workspace.sidebarWidth,
      readProgress: reads.progress,
      sendTyping: typingPreferences.value.send,
      showTyping: typingPreferences.value.show,
      shareReadReceipts: shareReadReceipts.value,
      sharePresence: sharePresence.value,
      scrollAnchors: _workspace.scrollAnchors,
      recents: _workspace.recents,
    );
    _publishWorkspace(next);
  }

  // Each entry contributes its JSON key, value and one separator. A nonempty
  // object then needs one additional byte for the surrounding braces.
  late final _anchorBytes = {
    for (final e in _workspace.scrollAnchors.entries)
      e.key: scrollAnchorBytes({e.key: e.value}) - 1,
  };

  void saveScrollAnchor(String roomId, ScrollAnchor? anchor) {
    if (_account.workspaceFrozen) return;
    if (_parent != null) {
      _parent.saveScrollAnchor(roomId, anchor);
      return;
    }
    if (_disposed) return;
    if (anchor?.isPersistable == false) anchor = null;
    if (_workspace.scrollAnchors[roomId] == anchor) return;
    final anchors = Map.of(_workspace.scrollAnchors)..remove(roomId);
    _anchorBytes.remove(roomId);
    if (anchor != null) {
      anchors[roomId] = anchor;
      _anchorBytes[roomId] = scrollAnchorBytes({roomId: anchor}) - 1;
    }
    var bytes = _anchorBytes.values.fold(1, (sum, size) => sum + size);
    while (anchors.length > maxScrollAnchors || bytes > maxScrollAnchorBytes) {
      final oldest = anchors.keys.first;
      bytes -= _anchorBytes.remove(oldest)!;
      anchors.remove(oldest);
    }
    final next = WorkspaceSnapshot(
      threadSort: _workspace.threadSort,
      appearance: _workspace.appearance,
      threadReads: threadReads.value,
      compositions: _workspace.compositions,
      drafts: _workspace.drafts,
      selectedSpaceId: selectedSpace.value,
      selectedRoomId: _workspace.selectedRoomId,
      usernameWidth: _workspace.usernameWidth,
      sidebarWidth: _workspace.sidebarWidth,
      readProgress: _workspace.readProgress,
      sendTyping: typingPreferences.value.send,
      showTyping: typingPreferences.value.show,
      shareReadReceipts: _workspace.shareReadReceipts,
      sharePresence: _workspace.sharePresence,
      scrollAnchors: Map.unmodifiable(anchors),
      recents: _workspace.recents,
    );
    _publishWorkspace(next);
  }

  void saveAppearance(AppearancePreferences preferences) =>
      _saveWorkspace(appearance: preferences);

  void _saveWorkspace({
    String? selectedRoom,
    bool clearSelection = false,
    AppearancePreferences? appearance,
    ThreadSort? threadSort,
    PickerRecents? recents,
  }) {
    if (_parent != null) {
      _parent._saveWorkspace(
        appearance: appearance,
        threadSort: threadSort,
        recents: recents,
      );
      return;
    }
    final next = WorkspaceSnapshot(
      threadSort: threadSort ?? _workspace.threadSort,
      appearance: appearance ?? _workspace.appearance,
      threadReads: threadReads.value,
      compositions: _composer.captureCompositions(),
      drafts: _composer.drafts,
      selectedSpaceId: selectedSpace.value,
      selectedRoomId: clearSelection
          ? null
          : selectedRoom ?? _workspace.selectedRoomId,
      usernameWidth: _workspace.usernameWidth,
      sidebarWidth: _workspace.sidebarWidth,
      readProgress: reads.progress,
      sendTyping: typingPreferences.value.send,
      showTyping: typingPreferences.value.show,
      shareReadReceipts: shareReadReceipts.value,
      sharePresence: sharePresence.value,
      scrollAnchors: _workspace.scrollAnchors,
      recents: recents ?? _workspace.recents,
    );
    _publishWorkspace(next);
  }

  void _publishWorkspace(WorkspaceSnapshot next) =>
      _account.publishWorkspace(next);

  int _navigationIntent = 0;
  int get navigationIntent => _navigationIntent;

  Future<void> selectRoom(ChatRoom room, {bool userInitiated = true}) async {
    if (userInitiated && selection.value?.id == room.id) clearSearchHighlight();
    if (room.isSpace) {
      selectSpace(room.id);
      return;
    }
    _threadSelectedDirectly = false;
    if (userInitiated) _navigationIntent++;
    if (_disposed ||
        timeline.value.room?.id == room.id &&
            !timeline.value.isReadContext &&
            timeline.value.error == null) {
      return;
    }
    final saved = selection.value?.id != room.id
        ? _roomThreadViews[room.id]
        : null;
    final opening = _openTimeline(room);
    if (saved != null && selection.value?.id == room.id && !_disposed) {
      if (saved.root case final root?) {
        // Start both timelines independently. The side view waits for its own
        // SDK slot, while the room timeline can already receive messages.
        await Future.wait([
          opening,
          _showSideThread(
            room,
            root,
            saved.focus,
            preservePosition: saved.anchored,
          ),
        ]);
        return;
      }
      inspectorPage.value = ConversationInspectorPage.threads;
      threadSidebarOpen.value = true;
      threadSidebarPage.value = ThreadSidebarPage.overview;
    }
    await opening;
  }

  Future<void> navigateToCachedEvent(
    ChatRoom room,
    String eventId, {
    String? threadRoot,
    bool searchResult = false,
  }) async {
    if (_parent != null) {
      return _parent.navigateToCachedEvent(
        room,
        eventId,
        threadRoot: threadRoot,
        searchResult: searchResult,
      );
    }
    _navigationIntent++;
    if (_disposed || eventId.isEmpty) return;
    threadRoot ??= _threadTargets[(room.id, eventId)];
    final inThread =
        threadRoot != null && threadRoot != eventId && canUseThreads;
    if (inThread && inspectorBusy.value) {
      throw const ChatFailure(
        'Finish the open room action before opening this thread.',
      );
    }
    _account.selectedSearchResult.value = searchResult
        ? (roomId: room.id, eventId: eventId, threadRoot: threadRoot)
        : null;
    if (inThread) {
      await openThread(room, threadRoot, eventId: eventId);
      return;
    }
    if (selection.value?.id == room.id &&
        timeline.value.error == null &&
        timeline.value.threadRootId == null &&
        timeline.value.messages.any((m) => m.eventId == eventId)) {
      _uncoverConversation(room, _threadIntent, _navigationIntent);
      messageReveal.value = MessageRevealRequest(eventId);
      return;
    }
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
    clearSearchHighlight();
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

  // Selecting a room can restore its thread much later. Only a direct
  // thread selection or a thread covering the room should take input then.
  bool _threadSelectedDirectly = false;
  bool get focusThreadOnOpen {
    final owner = _parent;
    return owner == null ||
        owner.inspectorCoversMain ||
        owner._threadSelectedDirectly;
  }

  /// Return to the call without discarding a covered thread or its draft.
  void revealCallRoom(ChatRoom room) {
    if (_disposed ||
        inspectorBusy.value ||
        selection.value?.id != room.id ||
        calls?.active.value?.roomId != room.id) {
      return;
    }
    _hideInspector(room);
  }

  Future<void> showNotificationMessage(ChatRoom room, String eventId) async {
    if (_disposed || preparingShutdown || eventId.isEmpty) return;
    _cancelNotificationLookup();
    final navigation = ++_navigationIntent;
    clearSearchHighlight();
    final request = NotificationRevealRequest(eventId);
    final state = timeline.value;
    void reveal(List<ChatMessage> messages) {
      if (_disposed || navigation != _navigationIntent) return;
      messageReveal.value = request;
      final root = _threadTargets[(room.id, eventId)];
      if (root != null && canUseThreads) {
        unawaited(_showNotificationThread(room, root, request));
      } else if (!messages.any((m) => m.eventId == eventId)) {
        unawaited(_resolveNotification(room, request, navigation));
      }
    }

    if (state.room?.id == room.id &&
        !state.isReadContext &&
        !state.loading &&
        state.error == null) {
      _uncoverConversation(room, _threadIntent, navigation);
      reveal(state.messages);
      return;
    }
    saveScrollAnchor(room.id, null);
    final opening = _openTimeline(
      room,
      onFirstMessages: (messages) {
        scheduleMicrotask(() => reveal(messages));
      },
    );
    _uncoverConversation(room, _threadIntent, navigation);
    await opening;
  }

  Completer<void>? _notificationLookup;
  void _cancelNotificationLookup() {
    _notificationLookup?.complete();
    _notificationLookup = null;
  }

  Future<void> _resolveNotification(
    ChatRoom room,
    NotificationRevealRequest request,
    int navigation,
  ) async {
    // A cold-start click carries only a room and event ID. Use the spare
    // SDK view to recognize an old thread reply without touching live sync.
    final source = backend;
    if (source is! ConcurrentTimelineBackend ||
        threadPanel.value != null ||
        threadTargetRoot.value != null) {
      return;
    }
    final cancel = _notificationLookup = Completer<void>();
    final lookup = _readNotificationEvent(
      source as ConcurrentTimelineBackend,
      room.id,
      request.eventId,
      cancel,
    );
    // A thread opened while the lookup is pending gets the same bounded SDK
    // slot as soon as this short-lived view shuts down.
    _closingThread = lookup.then<void>((_) {}, onError: (Object _) {});
    try {
      final target = await lookup;
      if (_disposed ||
          preparingShutdown ||
          cancel.isCompleted ||
          navigation != _navigationIntent ||
          !identical(messageReveal.value, request) ||
          target == null ||
          timeline.value.messages.any((m) => m.eventId == request.eventId)) {
        return;
      }
      final root = target.threadRootId;
      final preview = NotificationRevealRequest(
        request.eventId,
        preview:
            target.authenticity.warning ??
            '${target.senderName} · ${String.fromCharCodes(target.body.runes.take(160))}',
      );
      if (root != null && root != request.eventId && canUseThreads) {
        rememberThreadTarget(room.id, request.eventId, root);
        await _showNotificationThread(room, root, preview);
      } else {
        messageReveal.value = preview;
      }
    } on Exception {
      // The reader can still open the original in history and retry there.
    } finally {
      if (identical(_notificationLookup, cancel)) _notificationLookup = null;
    }
  }

  Future<ChatMessage?> _readNotificationEvent(
    ConcurrentTimelineBackend source,
    String roomId,
    String eventId,
    Completer<void> cancel,
  ) async {
    await _closingThread;
    if (cancel.isCompleted) return null;
    final view = await source.createTimelineView();
    StreamSubscription<TimelineBatch>? subscription;
    try {
      if (cancel.isCompleted || view is! EventNavigationBackend) return null;
      final result = Completer<ChatMessage?>();
      void complete(ChatMessage? message) {
        if (!result.isCompleted) result.complete(message);
      }

      subscription = (view as EventNavigationBackend)
          .watchEvent(roomId, 1, eventId)
          .listen(
            (batch) => complete(
              batch.messages.where((m) => m.eventId == eventId).firstOrNull,
            ),
            onError: (Object _) => complete(null),
            onDone: () => complete(null),
          );
      return await Future.any<ChatMessage?>([
        result.future,
        cancel.future.then((_) => null),
      ]).timeout(const Duration(seconds: 10), onTimeout: () => null);
    } finally {
      final stopping = subscription?.cancel();
      try {
        await view.shutdown();
      } finally {
        await stopping;
      }
    }
  }

  Future<void> _showNotificationThread(
    ChatRoom room,
    String root,
    NotificationRevealRequest request,
  ) async {
    final opening = openThread(room, root);
    final navigation = _navigationIntent, thread = _threadIntent;
    await opening;
    if (_disposed ||
        navigation != _navigationIntent ||
        thread != _threadIntent) {
      return;
    }
    final pane = threadPanel.value ?? this;
    final state = pane.timeline.value;
    if (state.room?.id != room.id || state.threadRootId != root) return;
    if (pane != this) messageReveal.value = null;
    if (state.isHistorical) {
      final live = pane._openTimeline(room, threadRootId: root);
      pane.messageReveal.value = request;
      await live;
    } else {
      pane.messageReveal.value = request;
    }
  }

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
    _hideInspector(room);
  }

  void _hideInspector(ChatRoom room) {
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

  ThreadSidebarPage? _roomInfoOrigin;
  ThreadSidebarPage? get roomInfoOrigin => _roomInfoOrigin;

  Future<void> backFromRoomInfo() async {
    final room = selection.value;
    if (_disposed ||
        room == null ||
        inspectorBusy.value ||
        !threadSidebarOpen.value) {
      return;
    }
    if (inspectorPage.value == ConversationInspectorPage.threads) return;
    if (inspectorPage.value != ConversationInspectorPage.details) {
      showInspector(ConversationInspectorPage.details);
    } else if (_roomInfoOrigin == ThreadSidebarPage.thread &&
        threadTargetRoot.value != null) {
      await openThread(room, threadTargetRoot.value!);
    } else if (_roomInfoOrigin != null) {
      showThreads();
    } else {
      await closeThread();
    }
  }

  void showInspector(ConversationInspectorPage page) {
    if (_disposed || inspectorBusy.value || selection.value == null) return;
    if (page == ConversationInspectorPage.threads) {
      showThreads();
      return;
    }
    if (!threadSidebarOpen.value) {
      _roomInfoOrigin = null;
    } else if (inspectorPage.value == ConversationInspectorPage.threads) {
      _roomInfoOrigin = threadSidebarPage.value;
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
  ValueNotifier<String?> get attachmentComposer => _account.attachmentComposer;
  void focusAttachmentComposer(String key) {
    if (!_disposed && !_account.disposed) {
      attachmentComposer.value = key;
    }
  }

  final messageReveal = ValueNotifier<MessageRevealRequest?>(null);
  ValueListenable<SearchResultTarget?> get selectedSearchResult =>
      _account.selectedSearchResult;
  void clearSearchHighlight() {
    if (!_account.disposed) _account.selectedSearchResult.value = null;
  }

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

  // Only the selection and focus are retained per room. SDK views, streams
  // and visibility belong exclusively to the currently displayed room.
  final _roomThreadViews =
      <String, ({String? root, String? focus, bool anchored})>{};
  String? _requestedThreadFocus;
  void setThreadSort(ThreadSort value) => _saveWorkspace(threadSort: value);
  final threadOverviewScrollScope = Object();
  final _threadOverviewPages = <String, int>{};
  int threadOverviewPages(String room) => _threadOverviewPages[room] ?? 1;
  void rememberThreadOverviewPages(String room, int count) {
    if (count > 1) {
      _threadOverviewPages[room] = count;
    } else {
      _threadOverviewPages.remove(room);
    }
  }

  void _rememberThreadView() {
    final room = selection.value?.id;
    if (room == null || !canUseThreadSidebar) return;
    if (!threadSidebarOpen.value ||
        (inspectorPage.value != ConversationInspectorPage.threads &&
            _roomInfoOrigin == null)) {
      _roomThreadViews.remove(room);
      return;
    }
    final root = threadSidebarPage.value == ThreadSidebarPage.thread
        ? threadTargetRoot.value
        : null;
    final pane = threadPanel.value?.timeline.value;
    final displayed =
        root != null && pane?.room?.id == room && pane?.threadRootId == root;
    final focus = displayed ? pane?.focusEventId : _requestedThreadFocus;
    final anchor = displayed
        ? workspace.scrollAnchors[conversationKey(room, root)]?.eventId
        : null;
    _roomThreadViews[room] = (
      root: root,
      focus: root == null ? null : anchor ?? focus,
      anchored: anchor != null,
    );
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
    final hit = selectedSearchResult.value;
    if (hit != null &&
        hit.threadRoot != null &&
        hit.threadRoot != rootEventId) {
      clearSearchHighlight();
    }
    _navigationIntent++;
    if (_parent != null || backend is! ConcurrentTimelineBackend) {
      await _openTimeline(room, threadRootId: rootEventId, eventId: eventId);
      return;
    }
    if (selection.value?.id != room.id) {
      // This explicit thread target takes precedence over the room's saved view.
      final switching = _openTimeline(room);
      final navigation = _navigationIntent;
      await switching;
      if (_disposed ||
          navigation != _navigationIntent ||
          selection.value?.id != room.id) {
        return;
      }
    }
    if (_disposed) return;
    _threadSelectedDirectly = true;
    await _showSideThread(room, rootEventId, eventId);
  }

  Future<void> _showSideThread(
    ChatRoom room,
    String rootEventId,
    String? eventId, {
    bool preservePosition = false,
  }) async {
    _cancelNotificationLookup();
    _requestedThreadFocus = eventId;
    threadTargetRoot.value = rootEventId;
    threadSidebarPage.value = ThreadSidebarPage.thread;
    inspectorPage.value = ConversationInspectorPage.threads;
    threadSidebarOpen.value = true;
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
      preservePosition,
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
    bool preservePosition,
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
            preservePosition: preservePosition,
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
      final pane = ChatController._view(view, this, _account);
      threadPanel.value = pane;
      await pane._openTimeline(
        room,
        threadRootId: rootEventId,
        eventId: eventId,
        preservePosition: preservePosition,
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
    _cancelNotificationLookup();
    ++_threadIntent;
    _roomInfoOrigin = null;
    threadSidebarOpen.value = keepSidebar;
    threadSidebarPage.value = ThreadSidebarPage.overview;
    final pane = threadPanel.value;
    final hit = selectedSearchResult.value;
    if (pane != null &&
        hit != null &&
        hit.threadRoot != null &&
        hit.roomId == pane.selection.value?.id &&
        hit.threadRoot == pane.timeline.value.threadRootId) {
      clearSearchHighlight();
    }
    if (pane != null) {
      pane._rememberMessages();
      pane.visibility.value = const ConversationVisibility();
      pane.reportSupplementalVisibility(const ConversationVisibility());
      pane.viewAtLiveEnd.value = false;
    }
    threadPanel.value = null;
    threadTargetRoot.value = null;
    _requestedThreadFocus = null;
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
    clearSearchHighlight();
    final room = timeline.value.room;
    if (room == null) return;
    saveScrollAnchor(timeline.value.draftKey, null);
    if (timeline.value.threadRootId case final root?) {
      await openThread(room, root);
    } else {
      await selectRoom(room);
    }
  }

  Future<bool> openMessageLink(
    String link, {
    bool Function()? isCurrent,
    Future<void> Function(ChatRoom room, String? event)? openTarget,
    Future<bool> Function(MessageLocation target, bool Function() stillCurrent)?
    confirmJoin,
  }) async {
    if (_disposed || !_account.acceptingChanges) return false;
    if (_parent != null) {
      final generation = _generation;
      return _parent.openMessageLink(
        link,
        confirmJoin: confirmJoin,
        openTarget: openTarget,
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
    bool current() =>
        !_disposed &&
        _account.acceptingChanges &&
        intent == _navigationIntent &&
        isCurrent?.call() != false;
    if (!current()) return false;
    ChatRoom? joined() =>
        rooms.value.where((room) => room.id == target.roomId).firstOrNull;
    var room = joined();
    if (room == null) {
      if (confirmJoin == null || backend is! RoomManagementBackend) {
        throw const ChatFailure('Join this room before opening its messages.');
      }
      if (!await confirmJoin(target, current) || !current()) return false;
      await _runRoomAction(target.roomId, 'Joining room', () async {
        if (!current() || joined() != null) return;
        // The original permalink carries the federation routing servers.
        final change = await _roomBackend.joinRoom(link);
        if (!_disposed) _joined(change);
      });
      if (!current()) return false;
      room = joined();
      if (room == null) {
        throw const ChatFailure(
          'The linked room is unavailable. Its address may have changed.',
        );
      }
    }
    final event = target.eventId;
    if (openTarget != null) {
      await openTarget(room, event);
    } else if (event == null) {
      await selectRoom(room);
    } else {
      await showMessageInConversation(room, event);
    }
    return true;
  }

  final _threadTargets = <(String, String), String>{};
  void rememberThreadTarget(String room, String event, String root) {
    if (event == root) return;
    final targets = (_parent ?? this)._threadTargets;
    final key = (room, event);
    targets.remove(key);
    targets[key] = root;
    if (targets.length > 1000) targets.remove(targets.keys.first);
  }

  void _rememberThreadTargets(String room, List<ChatMessage> messages) {
    for (final message in messages) {
      if (message.eventId != null && message.threadRootId != null) {
        rememberThreadTarget(room, message.eventId!, message.threadRootId!);
      }
    }
  }

  Future<void> _openTimeline(
    ChatRoom room, {
    String? eventId,
    String? threadRootId,
    bool preservePosition = false,
    ValueChanged<List<ChatMessage>>? onFirstMessages,
  }) => _whileOpen(
    () => _openTimelineWork(
      room,
      eventId: eventId,
      threadRootId: threadRootId,
      preservePosition: preservePosition,
      onFirstMessages: onFirstMessages,
    ),
  );

  Future<void> _openTimelineWork(
    ChatRoom room, {
    String? eventId,
    String? threadRootId,
    bool preservePosition = false,
    ValueChanged<List<ChatMessage>>? onFirstMessages,
  }) async {
    _cancelNotificationLookup();
    if (_parent == null && selectedSearchResult.value?.roomId != room.id) {
      clearSearchHighlight();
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
    if (_parent == null && selection.value?.id != room.id) {
      _rememberThreadView();
      // Switching the main room must not wait for side-view teardown.
      // A later side open waits for its bounded view slot separately.
      unawaited(
        closeThread(
          keepSidebar:
              threadSidebarOpen.value &&
              inspectorPage.value != ConversationInspectorPage.threads &&
              threadSidebarPage.value == ThreadSidebarPage.overview,
        ),
      );
    }
    final draftKey = conversationKey(room.id, threadRootId);
    if (_parent == null &&
        selectedSpace.value != null &&
        !visibleRooms.any((r) => r.id == room.id)) {
      selectSpace(null, userInitiated: false);
    }
    _rememberMessages();
    final previousId = _generation;
    final generation = ++_generation;
    if (timeline.value.draftKey != draftKey) _dismissedUnread = null;
    unreadDivider.value = null;
    _invalidateTimelineTargets();
    _composer.invalidateTarget(draftKey);
    _threadOriginFromParent = false;
    messageReveal.value = null;
    invitation.value = null;
    viewAtLiveEnd.value = false;
    visibility.value = const ConversationVisibility();
    supplementalVisibility.value = const ConversationVisibility();
    selection.value = room;
    if (_parent == null) attachmentComposer.value = room.id;
    _saveWorkspace(selectedRoom: room.id);
    _lastSequence = -1;
    _timelineWindowFull = false;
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
    final cached = eventId != null
        ? null
        : cachedMessages(room.id, threadRootId);
    // On a warm return, refill the history the reader last had, which the
    // SDK pages back from local storage. Further pages are available through
    // the scroll-driven history loader.
    final warmTarget =
        cached != null && cached.any((m) => m.eventId != threadRootId)
        ? cached.length.clamp(1, 500)
        : 0;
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
        _snapshotCacheable = true;
        _timelineWindowFull = batch.messages.length >= 500;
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
        _composer.rebindTarget(draftKey, messages);
        final previous = timeline.value;
        bool inRoom(ChatMessage message) =>
            message.threadRootId == null ||
            message.threadRootId == message.eventId;
        final shown = List<ChatMessage>.unmodifiable(
          threadRootId == null ? messages.where(inRoom) : messages,
        );
        timeline.value = TimelineState(
          room: selection.value ?? room,
          messages: shown,
          messagesWithMembership:
              threadRootId == null && batch.membershipChanges.isNotEmpty
              ? List.unmodifiable(batch.withMembership.where(inRoom))
              : null,
          // A return keeps showing the reader's cached copy until the history
          // is back: a thread until its replies arrive, a room until it holds
          // as many messages as the copy. Otherwise a room the SDK no longer
          // kept loaded shrinks to its latest few events, then refills in
          // view. _releaseHistoryHold ends the wait regardless.
          awaitingHistory:
              warmTarget > 0 &&
              (previous.loading || previous.awaitingHistory) &&
              (threadRootId != null
                  ? !messages.any((m) => m.eventId != threadRootId)
                  : shown.length < warmTarget),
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
                  backend is EventNavigationBackend),
          loadingEarlier: previous.loadingEarlier,
          canLoadEarlier:
              previous.canLoadEarlier &&
              (batch.messages.length < 500 ||
                  backend is EventNavigationBackend),
        );
        final opened = onFirstMessages;
        onFirstMessages = null;
        opened?.call(timeline.value.messages);
        if (!timeline.value.awaitingHistory &&
            (previous.loading || previous.awaitingHistory)) {
          conversationCache.forgetWindow(_cacheOwner, room.id, threadRootId);
        }
        reads.timelineUpdate(timeline.value);
        _captureUnreadDivider(
          entering:
              previous.loading ||
              previous.messages.isEmpty && room.unreadCount > 0,
        );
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
        if (batch.sequence == 0 &&
            eventId != null &&
            batch.messages.length == 1 &&
            batch.messages.single.eventId == eventId &&
            backend is EventNavigationBackend) {
          unawaited(_fillIsolatedContext(generation));
        }
        if (eventId == null && batch.sequence == 0) {
          if (threadRootId != null) {
            unawaited(_loadThreadHistory(generation, warmTarget: warmTarget));
          } else if (warmTarget > 0 || batch.messages.isEmpty) {
            // The SDK keeps only the latest events of a room nobody has
            // open. Restore what the reader had, or find a first message.
            unawaited(_refillRoom(generation, warmTarget: warmTarget));
          }
        }
      },
      onError: (Object error) {
        if (_disposed || generation != _generation) return;
        conversationCache.forgetWindow(_cacheOwner, room.id, threadRootId);
        timeline.value = timeline.value.copyWith(
          loading: false,
          awaitingHistory: false,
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
    _account.pauseIfPreparing(_timelineSubscription);
  }

  Future<void> _redirectThreadLink(ChatRoom room, String root, String event) =>
      _whileOpen(() => _redirectThreadLinkWork(room, root, event));

  Future<void> _redirectThreadLinkWork(
    ChatRoom room,
    String root,
    String event,
  ) async {
    final intent = _navigationIntent;
    final hit = selectedSearchResult.value;
    if (hit?.roomId == room.id && hit?.eventId == event) {
      _account.selectedSearchResult.value = (
        roomId: room.id,
        eventId: event,
        threadRoot: root,
      );
    }
    await _openTimeline(room);
    if (!_disposed &&
        intent == _navigationIntent &&
        selection.value?.id == room.id) {
      await openThread(room, root, eventId: event);
    }
  }

  List<ChatMessage> _threadMessages(List<ChatMessage> messages, String root) {
    if (_parent == null || messages.any((m) => m.eventId == root)) {
      _threadOriginFromParent = false;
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

  void _invalidateTimelineTargets() {
    if (!_account.acceptingChanges) return;
    _composer.invalidateTarget(timeline.value.draftKey);
    if (_parent != null) return;
    final pane = threadPanel.value;
    if (pane == null || pane._disposed || !pane._threadOriginFromParent) {
      return;
    }
    final root = pane.timeline.value.threadRootId;
    if (root == null) return;
    final key = pane.timeline.value.draftKey;
    if (_composer.compositionFor(key)?.target.eventId == root) {
      _composer.invalidateTarget(key);
    }
    // A borrowed root's handle belonged to this main timeline. Remove it so
    // Load original opens its context instead of revealing the stale row.
    pane.timeline.value = pane.timeline.value.copyWith(
      messages: pane.timeline.value.messages
          .where((message) => message.eventId != root)
          .toList(),
      error: pane.timeline.value.error,
    );
    pane.reads.timelineUpdate(pane.timeline.value);
  }

  void _refreshThreadOrigin() {
    final pane = threadPanel.value;
    if (pane == null ||
        pane._disposed ||
        pane._lastSequence < 0 ||
        pane.timeline.value.room?.id != timeline.value.room?.id) {
      return;
    }
    final root = pane.timeline.value.threadRootId;
    if (root == null) return;
    final fresh = timeline.value.messages
        .where((m) => m.eventId == root)
        .firstOrNull;
    final old = pane.timeline.value.messages
        .where((m) => m.eventId == root)
        .firstOrNull;
    if (fresh == null) return;
    if (old == null) pane._threadOriginFromParent = true;
    final target = pane._threadOriginFromParent
        ? fresh
        : fresh.copyWith(id: old!.id);
    _composer.rebindTarget(pane.timeline.value.draftKey, [target]);
    if (old != null &&
        target.id == old.id &&
        fresh.canReply == old.canReply &&
        fresh.canEdit == old.canEdit &&
        fresh.body == old.body &&
        fresh.kind == old.kind &&
        fresh.senderName == old.senderName &&
        (!pane._threadOriginFromParent ||
            (identical(fresh.poll, old.poll) &&
                listEquals(fresh.reactions, old.reactions) &&
                listEquals(fresh.pendingChanges, old.pendingChanges))) &&
        fresh.authenticity == old.authenticity &&
        fresh.attachment?.contentRevision == old.attachment?.contentRevision) {
      return;
    }
    final messages = pane.timeline.value.messages;
    pane.timeline.value = pane.timeline.value.copyWith(
      messages: [
        if (old == null) target,
        for (final message
            in old == null && messages.length > 499
                ? messages.skip(messages.length - 499)
                : messages)
          if (message.eventId == root) target else message,
      ],
      error: pane.timeline.value.error,
    );
    pane.reads.timelineUpdate(pane.timeline.value);
  }

  Future<void> loadEarlier() => _paginate(newer: false);
  Future<void> loadNewer() => _paginate(newer: true);

  Future<void> _fillIsolatedContext(int generation) async {
    // A search result can exist in SQLite without either neighbour. Render
    // it immediately, then try one page on each side of this same focus.
    await Future<void>.delayed(Duration.zero);
    for (final newer in [false, true]) {
      if (_disposed ||
          generation != _generation ||
          connection.value != ConnectionStatus.online ||
          timeline.value.error != null) {
        return;
      }
      await _paginate(newer: newer);
    }
  }

  Future<void> _loadThreadHistory(
    int generation, {
    required int warmTarget,
  }) async {
    try {
      await _whileOpen(
        () => _loadThreadHistoryWork(generation, warmTarget: warmTarget),
      );
    } finally {
      _releaseHistoryHold(generation);
    }
  }

  /// The longest a returning room shows its cached copy while its history is
  /// restored. The live room then shows what it has and keeps filling.
  static const _roomHistoryHold = Duration(seconds: 1);
  Timer? _roomHoldTimer;

  /// Restores the history a reader had in a returning room, or finds a first
  /// message, then shows the live room even if it ends short of the target.
  Future<void> _refillRoom(int generation, {required int warmTarget}) async {
    _roomHoldTimer?.cancel();
    final hold = _roomHoldTimer = timeline.value.awaitingHistory
        ? Timer(_roomHistoryHold, () => _releaseHistoryHold(generation))
        : null;
    try {
      await _whileOpen(
        () => _fillHistory(generation, target: warmTarget > 0 ? warmTarget : 1),
      );
    } finally {
      hold?.cancel();
      if (identical(_roomHoldTimer, hold)) _roomHoldTimer = null;
      _releaseHistoryHold(generation);
    }
  }

  /// Replaces the cached copy with the live conversation once its history is
  /// back, its refill ends or a room's wait runs out.
  void _releaseHistoryHold(int generation) {
    final state = timeline.value;
    if (_disposed || generation != _generation || !state.awaitingHistory) {
      return;
    }
    conversationCache.forgetWindow(
      _cacheOwner,
      state.room!.id,
      state.threadRootId,
    );
    timeline.value = state.copyWith(awaitingHistory: false, error: state.error);
  }

  Future<void> _loadThreadHistoryWork(
    int generation, {
    required int warmTarget,
  }) =>
      // A thread initially contains only cached replies. Fill its existing
      // bounded window without making the reader click once per SDK page. A
      // reopened thread refills what the reader had; scrolling pages further.
      _fillHistory(generation, target: warmTarget > 0 ? warmTarget : 500);

  /// Pages back until the conversation shows [target] messages, its start or
  /// its bounded window. Pages that add no visible message, such as
  /// memberships, reactions and edits, count toward a bounded number of
  /// attempts, as do filtered and undecryptable ones. Event-link contexts keep
  /// their requested position.
  Future<void> _fillHistory(int generation, {required int target}) async {
    // Leave the initial stream callback before a backend can publish a page.
    await Future<void>.delayed(Duration.zero);
    for (var page = 0; page < 20; page++) {
      // Scroll prefetch or Load history may already be paging. Wait for it
      // and continue: giving up here left a thread showing a few replies.
      while (timeline.value.loadingEarlier &&
          !_disposed &&
          generation == _generation) {
        // Recheck regularly: the flag can outlive the page that set it.
        await Future.any([
          _earlierPage,
          Future<void>.delayed(const Duration(milliseconds: 50)),
        ]);
      }
      final state = timeline.value;
      if (_disposed ||
          generation != _generation ||
          state.focusEventId != null ||
          state.loading ||
          !state.canLoadEarlier ||
          state.error != null) {
        return;
      }
      if (state.messages.length >= 500 ||
          state.messages.length >= target && !state.awaitingHistory) {
        return;
      }
      await loadEarlier();
      // Allow native stream snapshots to catch up with the pagination reply.
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// The page of earlier history being loaded, if any.
  Future<void> _earlierPage = Future.value();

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
    if (_timelineWindowFull && backend is EventNavigationBackend) {
      final candidates = state.messages
          .where((m) => m.eventId != null && m.eventId != state.threadRootId)
          .toList();
      if (candidates.isNotEmpty) {
        // The presentation window is bounded, not the room's history. Move
        // its boundary through SDK event context; reopening an arbitrary
        // saved viewport anchor can repeatedly reopen the same history page.
        final target = (newer ? candidates.last : candidates.first).eventId!;
        await _openTimeline(
          state.room!,
          threadRootId: state.threadRootId,
          eventId: target,
          preservePosition: true,
        );
        return;
      }
    }
    final paging = Completer<void>();
    if (!newer) _earlierPage = paging.future;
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
                      backend is EventNavigationBackend),
        canLoadNewer: newer
            ? !end &&
                  (current.messages.length < 500 ||
                      backend is EventNavigationBackend)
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
    } finally {
      paging.complete();
    }
  }

  Future<void> sendText(String roomId, String body) =>
      _withSubmission(roomId, () => _sendText(roomId, body));

  /// Sends [body]; [draft] is what was typed, when that differs.
  Future<void> _sendText(String roomId, String body, {String? draft}) async {
    if (roomActions.value[roomId]?.blocksSending == true) {
      throw const ChatFailure(
        'Wait for this room action to finish before sending.',
      );
    }
    final generation = _generation;
    final draftIntent = _composer.draftIntentFor(roomId);
    await backend.sendText(roomId, body);
    await _acknowledgeDraft(roomId, draftIntent, draft ?? body);
    await revealQueuedMessages(roomId, generation: generation);
  }

  Future<void> _acknowledgeDraft(
    String key,
    Object? intent,
    String body,
  ) async {
    // The account can accept an enqueue acknowledgement while its originating
    // pane is closing, up to account freeze or disposal.
    if (!_account.acceptingChanges ||
        !_composer.acknowledgeDraft(key, intent, body)) {
      return;
    }
    _saveWorkspace();
    await flushLocalState();
  }

  Future<void> revealQueuedMessages(
    String room, {
    required int generation,
    bool followReply = false,
  }) async {
    if (_disposed ||
        preparingShutdown ||
        generation != _generation ||
        timeline.value.room?.id != room) {
      return;
    }
    _dismissUnreadDivider(room);
    if (timeline.value.isHistorical) {
      await returnToLive();
    } else if (followReply) {
      showLatestReply.value++;
    }
  }

  /// Dialogs may outlive the conversation they were opened from (e.g. Leave).
  VoidCallback obscureConversation() => _account.obscureConversation();

  Future<void> _clearTimeline() => _whileOpen(_clearTimelineWork);
  Future<void> _clearTimelineWork() async {
    if (_disposed) return;
    _navigationIntent++;
    _rememberMessages();
    _invalidateTimelineTargets();
    if (_parent == null) {
      if (rooms.value.any((room) => room.id == selection.value?.id)) {
        _rememberThreadView();
      }
      unawaited(closeThread());
    }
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
    clearSearchHighlight();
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
    Future<void> Function() action, {
    bool blocksSending = true,
    bool retainResult = true,
  }) => _whileOpen(
    () =>
        _performRoomAction(key, operation, action, blocksSending, retainResult),
  );

  Future<void> _performRoomAction(
    String key,
    String operation,
    Future<void> Function() action,
    bool blocksSending,
    bool retainResult,
  ) async {
    if (_disposed) return;
    final pending = _roomRequests[key];
    if (pending != null) {
      if (roomActions.value[key]?.operation != operation) {
        throw const ChatFailure(
          'Another change to this conversation is still in progress. Try again after it finishes.',
        );
      }
      return pending;
    }
    roomActions.value = {
      ...roomActions.value,
      key: RoomActionState(
        operation: operation,
        preventsSending: blocksSending,
      ),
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
        final updated = Map.of(roomActions.value);
        if (retainResult) {
          updated[key] = RoomActionState(error: message);
        } else {
          updated.remove(key);
        }
        roomActions.value = updated;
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

  Future<void> startDirectMessage(String user, {bool fromMembers = false}) =>
      _parent?.startDirectMessage(user, fromMembers: fromMembers) ??
      _runRoomAction(
        'new-dm/${user.trim()}',
        'Starting conversation',
        () async {
          final change = await _roomBackend.startDirectMessage(user.trim());
          if (_disposed) return;
          final room = _joined(change);
          // Ordinary room switches keep the member list open. Following a
          // member's Message action should reveal the conversation instead.
          if (fromMembers &&
              threadSidebarOpen.value &&
              inspectorPage.value == ConversationInspectorPage.members) {
            _hideInspector(room);
          }
          await selectRoom(room);
        },
        retainResult: false,
      );

  Future<void> createConversation(
    String name,
    String topic, {
    required bool public,
    required bool space,
    required bool encrypted,
    required String alias,
  }) => _runRoomAction(
    jsonEncode([
      'create-room',
      name.trim(),
      topic,
      public,
      space,
      encrypted,
      alias.trim(),
    ]),
    'Creating conversation',
    () async {
      final tools = backend as ConversationToolsBackend;
      final change = await tools.createConversation(
        name.trim(),
        topic,
        public: public,
        space: space,
        encrypted: encrypted,
        alias: alias.trim(),
      );
      if (!_disposed) await selectRoom(_joined(change));
    },
    retainResult: false,
  );

  Future<void> changeRoomNotifications(String id, NotificationOverride mode) {
    if (_parent != null) return _parent.changeRoomNotifications(id, mode);
    return _runRoomAction(id, 'Updating notifications', () async {
      final change = await (backend as ConversationToolsBackend)
          .setNotificationOverride(id, mode);
      if (!_disposed &&
          _account.acceptingChanges &&
          _rawRooms.any((room) => room.id == id)) {
        _joined(change);
      }
    }, blocksSending: false);
  }

  Future<void> createPrivateRoom(String name, String topic) => _runRoomAction(
    jsonEncode(['private-room', name.trim(), topic]),
    'Creating room',
    () async {
      if (backend is! RoomDirectoryBackend) {
        throw const ChatFailure('Room creation requires a Matrix account.');
      }
      final change = await (backend as RoomDirectoryBackend).createPrivateRoom(
        name.trim(),
        topic,
      );
      if (!_disposed) await selectRoom(_joined(change));
    },
    retainResult: false,
  );

  Future<void> joinRoom(String target) =>
      _runRoomAction('join-room/${target.trim()}', 'Joining room', () async {
        final change = await _roomBackend.joinRoom(target.trim());
        if (!_disposed) await selectRoom(_joined(change));
      }, retainResult: false);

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
        conversationCache.retainRooms(
          _cacheOwner,
          _rawRooms.map((r) => r.id).toSet(),
        );
        reads.forget(room.id);
        _roomThreadViews.remove(room.id);
        _threadOverviewPages.remove(room.id);
        final contexts = {
          ..._composer.draftKeys,
          ...compositions.value.keys,
          ..._workspace.scrollAnchors.keys,
        }.where((key) => conversationBelongsToRoom(key, room.id)).toList();
        for (final key in contexts) {
          saveScrollAnchor(key, null);
          _composer.removeDraft(key);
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

  Future<void> setRoomMuted(String roomId, bool muted) {
    if (_parent != null) return _parent.setRoomMuted(roomId, muted);
    return _runRoomAction(roomId, muted ? 'Muting…' : 'Unmuting…', () async {
      final source = backend;
      if (source is! RoomNotificationBackend) {
        throw const ChatFailure('Sign in to Matrix to change notifications.');
      }
      final current = _rawRooms.where((room) => room.id == roomId).firstOrNull;
      if (current?.notificationMode == null) {
        throw const ChatFailure(
          'Notification settings are not available yet. Wait for sync and try again.',
        );
      }
      final change = await (source as RoomNotificationBackend).setRoomMuted(
        roomId,
        muted,
      );
      if (_disposed ||
          !_account.acceptingChanges ||
          !_rawRooms.any((room) => room.id == roomId)) {
        return;
      }
      if (change.room?.id != roomId || change.room?.notificationMode == null) {
        throw const ChatFailure(
          'The updated notification settings are not available yet. Wait for sync and try again.',
        );
      }
      // Apply the confirmed SDK summary without navigating or changing drafts.
      _joined(change);
    }, blocksSending: false);
  }

  Future<void> dispose() =>
      _disposal ??= _dispose().whenComplete(() => _disposal = null);

  void _prepareDisposal() {
    _cancelNotificationLookup();
    if (_parent != null) _invalidateTimelineTargets();
    _disposed = true;
    _roomSyncRetry?.cancel();
    _roomHoldTimer?.cancel();
    if (_parent == null) {
      conversationCache.forgetAccount(_cacheOwner);
      _account.invalidate();
      selection.removeListener(_refreshInspectorBusy);
      // Leaves in the background, before the session closes.
      calls?.dispose();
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
    _disposalSteps.add(
      _parent == null ? _account.closeWorkspace : _account.flushWorkspace,
    );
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
    threadWarning.dispose();
    verificationOffers.dispose();
    selectedSpace.dispose();
    selection.dispose();
    timeline.dispose();
    viewAtLiveEnd.dispose();
    unreadDivider.dispose();
    showLatestReply.dispose();
    notificationEvent.dispose();
    reads.removeListener(_readChanged);
    reads.dispose();
    visibility.dispose();
    supplementalVisibility.dispose();
    invitations.dispose();
    invitation.dispose();
    if (_parent == null) {
      threadNames.dispose();
      _account.dispose();
    }
  }
}

/// Why [body], typed while replying, cannot be sent: a reply sends /me,
/// /slap and /time as messages, but no other command runs there, and the
/// text must not go out as a reply instead. Null when it can be sent.
String? slashCommandInReplyError(String body) {
  if (!body.startsWith('/') || body.startsWith('//')) return null;
  final command = RegExp(r'^/(\w+)(?:\s|$)').firstMatch(body)?.group(1);
  return switch (command) {
    'me' || 'slap' || 'time' => null,
    'invite' || 'topic' || 'join' || 'dm' =>
      '/$command does not run in a reply. Cancel the reply to use it, or '
          'start with // to send it as text.',
    _ => 'Unknown command. Use // to send a literal slash.',
  };
}
