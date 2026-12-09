import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'thread_backend.dart';
import 'appearance.dart';
import 'composition_draft.dart';
import 'read_state.dart';
import 'scroll_anchor.dart';
import 'persistence_bounds.dart';
import 'picker_recents.dart';

// Persistence capacity is independent of the SDK's 32 KB send limit. Keep
// unfinished text while making every admitted state readable after restart.
const maxDraftBytes = 64 * 1024;
const maxDrafts = 256;
const maxDraftStorageBytes = 2 * 1024 * 1024;
const maxCompositionStorageBytes = 2 * 1024 * 1024;
const maxWorkspaceClearBytes = 16 * 1024 * 1024;
const maxWorkspaceFileBytes = 24 * 1024 * 1024;
const maxScrollAnchors = 100;
const maxScrollAnchorBytes = 128 * 1024;
const maxThreadReads = 100;
const maxThreadReadBytes = 512 * 1024;

bool threadReadFits(ThreadReadPosition value) => [
  value.roomId,
  value.rootEventId,
  value.eventId,
].every(threadIdentityBounds.accepts);

ThreadReadPosition _threadRead(dynamic value) {
  final position = ThreadReadPosition.fromJson(value);
  if (!threadReadFits(position)) throw const FormatException();
  return position;
}

int scrollAnchorBytes(Map<String, ScrollAnchor> anchors) => utf8
    .encode(
      jsonEncode(anchors.map((key, value) => MapEntry(key, value.toJson()))),
    )
    .length;

int threadReadBytes(Map<String, ThreadReadPosition> reads) => utf8
    .encode(
      jsonEncode(reads.map((key, value) => MapEntry(key, value.toJson()))),
    )
    .length;

bool draftsFit(Map<String, String> drafts) =>
    drafts.length <= maxDrafts &&
    drafts.entries.every(
      (e) =>
          workspaceKeyBounds.accepts(e.key, allowEmpty: true) &&
          utf8.encode(e.value).length <= maxDraftBytes,
    ) &&
    utf8.encode(jsonEncode(drafts)).length <= maxDraftStorageBytes;

@immutable
class WorkspaceSnapshot {
  const WorkspaceSnapshot({
    this.drafts = const {},
    this.selectedRoomId,
    this.selectedSpaceId,
    this.usernameWidth = 144,
    this.sidebarWidth = 280,
    this.readProgress = const {},
    this.shareReadReceipts = false,
    this.sharePresence = false,
    this.sendTyping = false,
    this.showTyping = true,
    this.scrollAnchors = const {},
    this.appearance = const AppearancePreferences(),
    this.compositions = const {},
    this.threadReads = const {},
    this.threadSort = ThreadSort.recentActivity,
    this.recents = const PickerRecents(),
  });
  final Map<String, String> drafts;
  final Map<String, ThreadReadPosition> threadReads;
  final ThreadSort threadSort;
  final String? selectedRoomId, selectedSpaceId;
  final double usernameWidth, sidebarWidth;
  final Map<String, RoomReadProgress> readProgress;
  final bool shareReadReceipts, sendTyping, showTyping;

  /// Whether syncs tell the server this account is online. Off by default.
  final bool sharePresence;
  final Map<String, ScrollAnchor> scrollAnchors;
  final AppearancePreferences appearance;
  final Map<String, CompositionDraft> compositions;
  final PickerRecents recents;

  Map<String, Object?> toJson() => {
    'version': 4,
    'threadSort': threadSort.name,
    'threadReads': threadReads.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    'compositions': compositions.map(
      (room, value) => MapEntry(room, value.toJson()),
    ),
    'appearance': appearance.toJson(),
    'drafts': drafts,
    'selectedRoom': selectedRoomId,
    'selectedSpace': selectedSpaceId,
    'usernameWidth': usernameWidth,
    'sidebarWidth': sidebarWidth,
    'reads': readProgress.map((key, value) => MapEntry(key, value.toJson())),
    'shareReadReceipts': shareReadReceipts,
    if (sharePresence) 'sharePresence': true,
    'sendTyping': sendTyping,
    'showTyping': showTyping,
    'scrollAnchors': scrollAnchors.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    if (!recents.isEmpty) 'recents': recents.toJson(),
  };
  factory WorkspaceSnapshot.fromJson(Map<String, dynamic> value) {
    try {
      if (utf8.encode(jsonEncode(value)).length > maxWorkspaceClearBytes) {
        throw const FormatException();
      }
      if (![1, 2, 3, 4].contains(value['version'])) {
        throw const FormatException();
      }
      final reads = Map<String, dynamic>.from(value['reads'] as Map? ?? {});
      final threadReads = Map<String, dynamic>.from(
        value['threadReads'] as Map? ?? {},
      );
      if (threadReads.length > maxThreadReads ||
          utf8.encode(jsonEncode(threadReads)).length > maxThreadReadBytes) {
        throw const FormatException();
      }
      final compositions = Map<String, dynamic>.from(
        value['compositions'] as Map? ?? {},
      );
      if (compositions.length > maxDrafts ||
          utf8.encode(jsonEncode(compositions)).length >
              maxCompositionStorageBytes) {
        throw const FormatException();
      }
      final anchors = Map<String, dynamic>.from(
        value['scrollAnchors'] as Map? ?? {},
      );
      if (anchors.length > maxScrollAnchors ||
          utf8.encode(jsonEncode(anchors)).length > maxScrollAnchorBytes) {
        throw const FormatException();
      }
      if (reads.length > maxReadProgressRooms ||
          utf8.encode(jsonEncode(reads)).length > maxReadProgressBytes) {
        throw const FormatException();
      }
      final drafts = Map<String, String>.from(value['drafts'] as Map);
      final nameWidth = (value['usernameWidth'] as num).toDouble();
      final sidebarWidth = (value['sidebarWidth'] as num).toDouble();
      final selectedRoom = value['selectedRoom'] as String?;
      if (!draftsFit(drafts) ||
          !nameWidth.isFinite ||
          nameWidth < 72 ||
          nameWidth > 320 ||
          !sidebarWidth.isFinite ||
          sidebarWidth < 220 ||
          sidebarWidth > 380) {
        throw const FormatException();
      }
      return WorkspaceSnapshot(
        threadSort:
            ThreadSort.values
                .where((sort) => sort.name == value['threadSort'])
                .firstOrNull ??
            ThreadSort.recentActivity,
        threadReads: Map.unmodifiable({
          for (final MapEntry(:key, :value) in threadReads.entries)
            // Older versions saved a thread's root as its read position; the
            // root is read in the room, so there is nothing to send for it.
            if (_threadRead(value) case final position
                when position.eventId != position.rootEventId)
              key: position,
        }),
        compositions: Map.unmodifiable(
          compositions.map(
            (room, draft) => MapEntry(
              room,
              CompositionDraft.fromJson(
                Map<String, dynamic>.from(draft as Map),
              ),
            ),
          ),
        ),
        appearance: AppearancePreferences.fromJson(
          Map<String, dynamic>.from(value['appearance'] as Map? ?? {}),
        ),
        drafts: Map.unmodifiable(drafts),
        selectedRoomId: selectedRoom,
        selectedSpaceId: value['selectedSpace'] as String?,
        usernameWidth: nameWidth,
        sidebarWidth: sidebarWidth,
        readProgress: Map.unmodifiable(
          reads.map(
            (key, value) => MapEntry(
              key,
              RoomReadProgress.fromJson(
                Map<String, dynamic>.from(value as Map),
              ),
            ),
          ),
        ),
        sendTyping: value['sendTyping'] as bool? ?? false,
        showTyping: value['showTyping'] as bool? ?? true,
        shareReadReceipts: value['shareReadReceipts'] as bool? ?? false,
        sharePresence: value['sharePresence'] as bool? ?? false,
        recents: PickerRecents.fromJson(value['recents']),
        scrollAnchors: Map.unmodifiable(
          anchors.map(
            (key, value) => MapEntry(
              key,
              ScrollAnchor.fromJson(Map<String, dynamic>.from(value as Map)),
            ),
          ),
        ),
      );
    } catch (_) {
      throw const ChatFailure(
        'Your saved local state could not be read. The original file has been preserved.',
      );
    }
  }
}

abstract interface class WorkspaceBackend {
  WorkspaceSnapshot get initialWorkspace;
  Future<void> saveWorkspace(WorkspaceSnapshot value);
}

/// Keep optional navigation preferences only while the complete snapshot fits.
/// The existing reader has no per-identity limit for these two preferences.
WorkspaceSnapshot admitWorkspacePreferences(
  WorkspaceSnapshot value,
  WorkspaceSnapshot previous,
) {
  // The bounded sections total under 13 MiB. At most 512 code units per
  // preference need under 7 KiB even when every character is JSON-escaped;
  // fixed metadata stays under 1 KiB. Ordinary observations need no map encode.
  if ((value.selectedRoomId?.length ?? 0) <= 512 &&
      (value.selectedSpaceId?.length ?? 0) <= 512) {
    return value;
  }
  final base = value.toJson()
    ..['selectedRoom'] = null
    ..['selectedSpace'] = null;
  final baseBytes = utf8.encode(jsonEncode(base)).length;
  int extra(String? id) =>
      id == null ? 0 : utf8.encode(jsonEncode(id)).length - 4;
  final roomBytes = extra(value.selectedRoomId);
  final spaceBytes = extra(value.selectedSpaceId);
  if (baseBytes + roomBytes + spaceBytes <= maxWorkspaceClearBytes) {
    return value;
  }
  final roomFits = baseBytes + roomBytes <= maxWorkspaceClearBytes;
  final spaceFits = baseBytes + spaceBytes <= maxWorkspaceClearBytes;
  final changedRoom = value.selectedRoomId != previous.selectedRoomId;
  final changedSpace = value.selectedSpaceId != previous.selectedSpaceId;
  final keepRoom = roomFits && !(changedRoom && !changedSpace && spaceFits);
  final keepSpace = spaceFits && !keepRoom;
  if (baseBytes > maxWorkspaceClearBytes) {
    throw const ChatFailure('Saved local state exceeds its storage limit.');
  }
  return WorkspaceSnapshot(
    drafts: value.drafts,
    selectedRoomId: keepRoom ? value.selectedRoomId : null,
    selectedSpaceId: keepSpace ? value.selectedSpaceId : null,
    usernameWidth: value.usernameWidth,
    sidebarWidth: value.sidebarWidth,
    readProgress: value.readProgress,
    shareReadReceipts: value.shareReadReceipts,
    sharePresence: value.sharePresence,
    sendTyping: value.sendTyping,
    showTyping: value.showTyping,
    scrollAnchors: value.scrollAnchors,
    threadSort: value.threadSort,
    appearance: value.appearance,
    compositions: value.compositions,
    threadReads: value.threadReads,
    recents: value.recents,
  );
}

// Coalesce typing, serialize snapshots, retry failures, and flush on normal quit.
class WorkspaceWriter {
  WorkspaceWriter(this.save);
  final Future<void> Function(WorkspaceSnapshot) save;
  final warning = ValueNotifier<String?>(null);
  WorkspaceSnapshot? _pending;
  Future<void>? _writing;
  Timer? _timer;
  bool _closed = false;
  void update(WorkspaceSnapshot value) {
    if (_closed) return;
    _pending = value;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 200), () => unawaited(flush()));
  }

  Future<void> flush() async {
    if (_closed) return;
    if (_writing != null) {
      await _writing;
      if (_pending != null && _timer == null) await flush();
      return;
    }
    _timer?.cancel();
    _timer = null;
    _writing = _drain();
    await _writing;
    _writing = null;
    if (_pending != null && _timer == null && !_closed) await flush();
  }

  Future<void> flushChecked() async {
    await flush();
    if (_pending != null) {
      throw const ChatFailure(
        'Your latest local state has not been saved. Retry before quitting or signing out.',
      );
    }
  }

  Future<void> _drain() async {
    while (_pending != null && !_closed) {
      final next = _pending!;
      try {
        await save(next);
        if (identical(next, _pending)) _pending = null;
        warning.value = null;
      } catch (_) {
        warning.value = 'Your latest local state could not be saved. Keep Bloat open while it retries.';
        _timer = Timer(const Duration(seconds: 3), () => unawaited(flush()));
        return;
      }
    }
  }

  Future<void> close({bool discard = false}) async {
    if (_closed) return;
    if (discard) {
      await _writing;
    } else {
      await flushChecked();
    }
    _closed = true;
    _timer?.cancel();
    _pending = null;
    warning.dispose();
  }
}
