import 'package:flutter/foundation.dart';

import 'chat_controller.dart';
import 'maintenance_backend.dart';
import 'models.dart';

/// Presentation identity. Matrix room IDs remain unchanged inside each account.
typedef AccountRoomRef = ({String accountId, String roomId});
typedef ScopedSpace = ({String accountId, String spaceId});

class AccountView {
  const AccountView({
    required this.id,
    required this.userId,
    this.controller,
    this.restoring = false,
    this.removing = false,
    this.error,
  });
  final String id, userId;
  final ChatController? controller;
  final bool restoring, removing;
  final String? error;
}

class AccountRoomEntry {
  const AccountRoomEntry(this.account, this.room);
  final AccountView account;
  final ChatRoom room;
  AccountRoomRef get ref => (accountId: account.id, roomId: room.id);
}

class AccountInvitationEntry {
  const AccountInvitationEntry(this.account, this.invitation);
  final AccountView account;
  final RoomInvitation invitation;
  AccountRoomRef get ref => (accountId: account.id, roomId: invitation.id);
}

/// Shared navigation and list projection. The application retains ownership of
/// every controller, session and account lifetime.
class AccountNavigation extends ChangeNotifier {
  AccountNavigation({bool grouped = true}) {
    _grouped = grouped;
  }

  Map<String, ArchivedHistoryBackend> _archives = const {};
  Map<String, ArchivedHistoryBackend> get archives => _archives;
  String? archiveError;
  Future<void> Function()? retryArchives;
  Future<void> Function()? discardDamagedArchives;
  void updateArchives(List<ArchivedHistoryBackend>? entries, {String? error}) {
    archiveError = error;
    if (entries != null) {
      final next = <String, ArchivedHistoryBackend>{};
      for (final entry in entries) {
        final previous = _archives[entry.storeId];
        if (previous != null &&
            previous.userId == entry.userId &&
            previous.deviceId == entry.deviceId) {
          next[entry.storeId] = previous;
          if (!identical(previous, entry)) entry.dispose();
        } else {
          next[entry.storeId] = entry;
        }
      }
      for (final entry in _archives.entries) {
        if (!identical(next[entry.key], entry.value)) entry.value.dispose();
      }
      _archives = Map.unmodifiable(next);
    }
    notifyListeners();
  }

  List<AccountView> _accounts = const [];
  List<AccountView> get accounts => _accounts;
  String? _activeAccountId;
  String? get activeAccountId => _activeAccountId;
  AccountView? get active => account(_activeAccountId);
  late bool _grouped;
  bool get grouped => _grouped;
  ScopedSpace? _selectedSpace;
  ScopedSpace? get preferredSpace => _selectedSpace;
  ScopedSpace? get selectedSpace {
    final selected = _selectedSpace;
    if (selected == null) return null;
    final owner = account(selected.accountId);
    return owner?.controller == null &&
            owner?.error != null &&
            !owner!.restoring
        ? null
        : selected;
  }

  final _listeners = <Listenable, VoidCallback>{};
  List<AccountRoomEntry> _allRooms = const [];
  List<AccountRoomEntry> get allRooms => _allRooms;
  bool get multiple => _accounts.length > 1;
  int _navigationIntent = 0;
  int get navigationIntent => _navigationIntent;

  AccountView? account(String? id) =>
      _accounts.where((value) => value.id == id).firstOrNull;

  void updateAccounts(List<AccountView> values) {
    assert(values.map((value) => value.id).toSet().length == values.length);
    for (final entry in _listeners.entries) {
      entry.key.removeListener(entry.value);
    }
    _listeners.clear();
    _accounts = List.unmodifiable(values);
    if (account(_activeAccountId) == null) {
      _activeAccountId = values.firstOrNull?.id;
    }
    if (_selectedSpace != null && account(_selectedSpace!.accountId) == null) {
      _selectedSpace = null;
    }
    for (final value in values) {
      final controller = value.controller;
      if (controller == null) continue;
      var selectedRoom = controller.selection.value?.id;
      void roomsChanged() {
        _projectRooms();
        _checkSpace();
        notifyListeners();
      }

      void selectionChanged() {
        final next = controller.selection.value?.id;
        // Restoring a saved conversation does not undo an independently saved
        // Space filter. Explicit navigation still reveals its destination.
        if (value.id == _activeAccountId &&
            next != selectedRoom &&
            controller.navigationIntent > 0) {
          _revealRoom(value.id, next);
        }
        selectedRoom = next;
        notifyListeners();
      }

      void listen(Listenable signal, VoidCallback listener) {
        signal.addListener(listener);
        _listeners[signal] = listener;
      }

      listen(controller.rooms, roomsChanged);
      listen(controller.selection, selectionChanged);
      for (final signal in <Listenable>[
        controller.invitations,
        controller.invitation,
        controller.roomActions,
      ]) {
        listen(signal, notifyListeners);
      }
      listen(controller.connection, () {
        // ChatController publishes connection before the corresponding rooms.
        // Membership checks belong to roomsChanged, after that snapshot lands.
        notifyListeners();
      });
    }
    _projectRooms();
    _checkSpace();
    notifyListeners();
  }

  void _projectRooms() {
    _allRooms = List.unmodifiable([
      for (final value in _accounts)
        for (final room in value.controller?.rooms.value ?? <ChatRoom>[])
          if (!room.isSpace) AccountRoomEntry(value, room),
    ]);
  }

  void _checkSpace() {
    final selected = _selectedSpace;
    if (selected == null) return;
    final owner = account(selected.accountId);
    final controller = owner?.controller;
    if (controller == null) return;
    if (controller.connection.value == ConnectionStatus.online &&
        !controller.rooms.value.any(
          (room) => room.isSpace && room.id == selected.spaceId,
        )) {
      _selectedSpace = null;
    }
  }

  List<AccountRoomEntry> get visibleRooms {
    final selected = selectedSpace;
    if (selected == null) return _allRooms;
    final owner = account(selected.accountId);
    return [
      for (final room
          in owner?.controller?.roomsInSpace(selected.spaceId) ?? <ChatRoom>[])
        AccountRoomEntry(owner!, room),
    ];
  }

  List<AccountInvitationEntry> get invitations => [
    for (final value in _accounts)
      if (selectedSpace == null || selectedSpace!.accountId == value.id)
        for (final invitation
            in value.controller?.invitations.value ?? <RoomInvitation>[])
          AccountInvitationEntry(value, invitation),
  ];

  bool _recentRoomsFirst = false;
  bool get recentRoomsFirst => _recentRoomsFirst;
  void setRecentRoomsFirst(bool value) {
    if (_recentRoomsFirst == value) return;
    _recentRoomsFirst = value;
    notifyListeners();
  }

  void setGrouped(bool value) {
    if (value == _grouped) return;
    _grouped = value;
    notifyListeners();
  }

  void selectAccount(
    String id, {
    bool revealSelection = false,
    bool userInitiated = true,
  }) {
    final selected = account(id);
    if (selected == null) return;
    if (userInitiated) _navigationIntent++;
    final previousAccount = _activeAccountId, previousSpace = _selectedSpace;
    if (id != previousAccount) {
      account(previousAccount)?.controller?.clearSearchHighlight();
    }
    _activeAccountId = id;
    if (revealSelection) {
      _revealRoom(id, selected.controller?.selection.value?.id);
    }
    if (_activeAccountId != previousAccount ||
        _selectedSpace != previousSpace) {
      notifyListeners();
    }
  }

  void selectSpace(ScopedSpace? value, {bool userInitiated = true}) {
    if (value == _selectedSpace) return;
    if (value != null && account(value.accountId) == null) return;
    if (userInitiated) _navigationIntent++;
    _selectedSpace = value;
    notifyListeners();
  }

  void _revealRoom(String accountId, String? roomId) {
    // A filter suspended while its account cannot be restored hides nothing,
    // so opening another account's room keeps it for the account's recovery.
    final selected = selectedSpace;
    if (selected == null || roomId == null) return;
    if (selected.accountId != accountId ||
        !visibleRooms.any((entry) => entry.room.id == roomId)) {
      _selectedSpace = null;
    }
  }

  Future<void> openRoom(
    AccountRoomRef ref, {
    String? eventId,
    String? threadRoot,
    bool searchResult = false,
  }) async {
    final owner = account(ref.accountId)?.controller;
    final room = owner?.rooms.value
        .where((room) => room.id == ref.roomId)
        .firstOrNull;
    if (owner == null || room == null) {
      throw const ChatFailure(
        'This conversation is not available in that account.',
      );
    }
    _navigationIntent++;
    final previousAccount = _activeAccountId, previousSpace = _selectedSpace;
    if (ref.accountId != previousAccount) {
      account(previousAccount)?.controller?.clearSearchHighlight();
    }
    _activeAccountId = ref.accountId;
    if (room.isSpace && eventId == null) {
      _selectedSpace = (accountId: ref.accountId, spaceId: ref.roomId);
    } else {
      _revealRoom(ref.accountId, ref.roomId);
    }
    if (_activeAccountId != previousAccount ||
        _selectedSpace != previousSpace) {
      notifyListeners();
    }
    if (eventId == null && threadRoot != null) {
      await owner.openThread(room, threadRoot);
    } else if (eventId == null) {
      await owner.selectRoom(room);
    } else {
      await owner.navigateToCachedEvent(
        room,
        eventId,
        threadRoot: threadRoot,
        searchResult: searchResult,
      );
    }
  }

  Future<void> openInvitation(AccountRoomRef ref) async {
    final owner = account(ref.accountId)?.controller;
    final invitation = owner?.invitations.value
        .where((value) => value.id == ref.roomId)
        .firstOrNull;
    if (owner == null || invitation == null) {
      throw const ChatFailure('This invitation is no longer available.');
    }
    selectAccount(ref.accountId);
    await owner.selectInvitation(invitation);
  }

  @override
  void dispose() {
    for (final archive in _archives.values) {
      archive.dispose();
    }
    for (final entry in _listeners.entries) {
      entry.key.removeListener(entry.value);
    }
    _listeners.clear();
    super.dispose();
  }
}
