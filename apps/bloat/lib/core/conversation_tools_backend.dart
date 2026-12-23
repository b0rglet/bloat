import 'room_management_backend.dart';
import 'models.dart';

enum SendRecoveryAction { retry, discard, cancelWaiting }

abstract interface class RoomSendRecoveryBackend {
  Future<PendingChange?> failedRoomSend(String roomId, {int offset = 0});
  Future<bool> recoverRoomSend(
    String roomId,
    String transactionId,
    SendRecoveryAction action,
    String reviewToken,
  );
}

enum NotificationOverride {
  inherit('Use account default'),
  all('All messages'),
  mentions('Mentions and keywords'),
  mute('Mute');

  const NotificationOverride(this.label);
  final String label;
}

enum RoomPermission {
  send('Send messages'),
  state('Change other room settings'),
  invite('Invite people'),
  kick('Remove members'),
  ban('Ban members'),
  redact('Remove other people’s messages'),
  announce('Notify everyone'),
  pin('Pin messages'),
  children('Manage Space rooms'),
  name('Change room name'),
  topic('Change room topic'),
  permissions('Change permissions');

  const RoomPermission(this.label);
  final String label;
}

class ConversationPolicy {
  const ConversationPolicy({
    required this.join,
    required this.history,
    required this.editJoin,
    required this.editHistory,
    required this.editLevels,
    required this.notifyRoom,
    required this.manageChildren,
    required this.pin,
    required this.levels,
    this.allowedRooms = const [],
  });
  final String join, history;
  final bool editJoin, editHistory, editLevels, notifyRoom, manageChildren, pin;
  final Map<RoomPermission, int> levels;
  final List<String> allowedRooms;

  ConversationPolicy withAccess({String? join, String? history}) =>
      ConversationPolicy(
        join: join ?? this.join,
        history: history ?? this.history,
        editJoin: editJoin,
        editHistory: editHistory,
        editLevels: editLevels,
        notifyRoom: notifyRoom,
        manageChildren: manageChildren,
        pin: pin,
        levels: levels,
        allowedRooms: allowedRooms,
      );
}

typedef WebPreview = ({String title, String description});

abstract interface class MessageForwardingBackend {
  Future<void> forwardMessage(String room, String row, String destination);
}

abstract interface class RoomPinsBackend {
  Future<bool> canPinMessages(String room);
  Future<List<String>> pinnedMessages(String room);
  Future<String?> messagePreview(String room, String event);
  Future<void> setMessagePin(String room, String event, bool pin);
}

abstract interface class ConversationToolsBackend
    implements MessageForwardingBackend, RoomPinsBackend {
  Future<NotificationOverride> notificationOverride(String room);
  Future<RoomChange> setNotificationOverride(
    String room,
    NotificationOverride mode,
  );
  Future<List<bool>> notificationDefaults();
  Future<void> setNotificationDefault(bool encrypted, bool direct, bool all);
  Future<List<String>> notificationKeywords();
  Future<void> changeNotificationKeyword(String keyword, bool add);
  Future<void> typingNotice(String room, bool typing);
  Stream<List<String>> watchTyping(String room);
  Future<RoomChange> createConversation(
    String name,
    String topic, {
    required bool public,
    required bool space,
    required bool encrypted,
    required String alias,
  });
  Future<ConversationPolicy> roomPolicy(String room);
  Future<void> changeRoomPolicy(
    String room,
    String field,
    String expected,
    String value,
  );
  Future<void> setSpaceChild(String room, String child, bool add);
  Future<WebPreview> urlPreview(String url);
}
