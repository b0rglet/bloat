import 'dart:typed_data';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;

import 'native_model_adapters.dart';
import 'member_directory.dart';
import 'models.dart' show PendingChange;
import 'conversation_tools_backend.dart';
import 'room_management_backend.dart';
import 'room_features_backend.dart';

mixin NativeRoomFeatures
    implements
        RoomHighlightsBackend,
        RoomAvatarBackend,
        MemberDirectoryBackend,
        RoomAdministrationBackend,
        RoomDiscoveryBackend,
        ConversationToolsBackend,
        RoomSendRecoveryBackend {
  matrix.ChatSession get roomFeatureSession;

  @override
  Future<PendingChange?> failedRoomSend(String roomId, {int offset = 0}) =>
      coreCall(() async {
        final failed = await roomFeatureSession.failedRoomSend(
          roomId,
          offset: offset,
        );
        return failed == null ? null : appSendIssue(failed);
      });

  @override
  Future<bool> recoverRoomSend(
    String roomId,
    String transactionId,
    SendRecoveryAction action,
    String reviewToken,
  ) => coreCall(
    () => roomFeatureSession.recoverRoomSend(
      roomId: roomId,
      transactionId: transactionId,
      action: matrix.SendRecoveryAction.values.byName(action.name),
      reviewToken: reviewToken,
    ),
  );

  @override
  late final members = MemberDirectory(
    loadProfile: (room, user) =>
        coreCall(() => roomFeatureSession.memberProfile(room, user)),
    loadThumbnail: (room, user, avatar) =>
        coreCall(() => roomFeatureSession.memberThumbnail(room, user, avatar)),
  );

  @override
  Future<Uint8List?> roomThumbnail(String room, String avatar) =>
      coreCall(() => roomFeatureSession.roomThumbnail(room, avatar));

  @override
  Future<RoomHighlightPage> roomHighlights(
    String room, {
    required bool cached,
    String? from,
  }) => coreCall(
    () => roomFeatureSession.roomHighlights(room, cached: cached, from: from),
  );

  @override
  Future<NotificationOverride> notificationOverride(String room) => coreCall(
    () async => NotificationOverride.values.byName(
      await roomFeatureSession.roomNotificationOverride(room),
    ),
  );
  @override
  Future<RoomChange> setNotificationOverride(
    String room,
    NotificationOverride mode,
  ) => coreCall(
    () async => toRoomChange(
      await roomFeatureSession.setNotificationOverride(room, mode.name),
    ),
  );
  @override
  Future<List<bool>> notificationDefaults() =>
      coreCall(roomFeatureSession.notificationDefaults);
  @override
  Future<void> setNotificationDefault(bool encrypted, bool direct, bool all) =>
      coreCall(
        () => roomFeatureSession.setNotificationDefault(encrypted, direct, all),
      );
  @override
  Future<List<String>> notificationKeywords() =>
      coreCall(roomFeatureSession.notificationKeywords);
  @override
  Future<void> changeNotificationKeyword(String keyword, bool add) => coreCall(
    () => roomFeatureSession.changeNotificationKeyword(keyword, add),
  );
  @override
  Future<void> forwardMessage(String room, String row, String destination) =>
      coreCall(() => roomFeatureSession.forwardMessage(room, row, destination));
  @override
  Future<void> typingNotice(String room, bool typing) =>
      coreCall(() => roomFeatureSession.typingNotice(room, typing));
  @override
  Stream<List<String>> watchTyping(String room) =>
      roomFeatureSession.watchTyping(room);
  @override
  Future<RoomChange> createConversation(
    String name,
    String topic, {
    required bool public,
    required bool space,
    required bool encrypted,
    required String alias,
  }) => coreCall(
    () async => toRoomChange(
      await roomFeatureSession.createConversation(
        name,
        topic,
        public,
        space,
        encrypted,
        alias,
      ),
    ),
  );
  @override
  Future<ConversationPolicy> roomPolicy(String room) => coreCall(() async {
    final p = await roomFeatureSession.roomPolicy(room);
    if (p.levels.length != RoomPermission.values.length) {
      throw const FormatException('Invalid room permissions.');
    }
    return ConversationPolicy(
      join: p.join,
      allowedRooms: p.allowedRooms,
      history: p.history,
      editJoin: p.editJoin,
      editHistory: p.editHistory,
      editLevels: p.editLevels,
      notifyRoom: p.notifyRoom,
      manageChildren: p.manageChildren,
      pin: p.pin,
      levels: {
        for (final permission in RoomPermission.values)
          permission: int.parse(p.levels[permission.index]),
      },
    );
  });
  @override
  Future<void> changeRoomPolicy(
    String room,
    String field,
    String expected,
    String value,
  ) => coreCall(
    () => roomFeatureSession.changeRoomPolicy(room, field, expected, value),
  );
  @override
  Future<void> setSpaceChild(String room, String child, bool add) =>
      coreCall(() => roomFeatureSession.setSpaceChild(room, child, add));
  @override
  Future<bool> canPinMessages(String room) async =>
      (await roomPolicy(room)).pin;
  @override
  Future<List<String>> pinnedMessages(String room) =>
      coreCall(() => roomFeatureSession.pinnedMessages(room));
  @override
  Future<String?> messagePreview(String room, String event) =>
      coreCall(() => roomFeatureSession.pinPreview(room, event));
  @override
  Future<void> setMessagePin(String room, String event, bool pin) =>
      coreCall(() => roomFeatureSession.setMessagePin(room, event, pin));
  @override
  Future<WebPreview> urlPreview(String url) => coreCall(() async {
    final p = await roomFeatureSession.urlPreview(url);
    return (title: p.title, description: p.description);
  });

  @override
  Future<RoomMemberActions> memberActions(String roomId, String userId) =>
      coreCall(() async {
        final value = await roomFeatureSession.memberActions(roomId, userId);
        return RoomMemberActions(
          own: value.own,
          ignored: value.ignored,
          membership: value.membership,
          powerLevel: value.powerLevel,
          ownPowerLevel: value.ownPowerLevel,
          canKick: value.canKick,
          canBan: value.canBan,
          canUnban: value.canUnban,
          canSetPower: value.canSetPower,
        );
      });

  @override
  Future<void> moderateMember(
    String roomId,
    String userId,
    RoomMemberAction action, {
    String reason = '',
    int powerLevel = 0,
  }) => coreCall(
    () => roomFeatureSession.moderateMember(
      roomId,
      userId,
      action.name,
      reason: reason,
      powerLevel: powerLevel,
    ),
  );

  @override
  Future<void> setUserIgnored(String userId, bool ignored) =>
      coreCall(() => roomFeatureSession.setUserIgnored(userId, ignored));

  @override
  Future<List<String>> ignoredUsers() =>
      coreCall(roomFeatureSession.ignoredUsers);

  @override
  Future<void> reportMessage(String roomId, String eventId, String reason) =>
      coreCall(() => roomFeatureSession.reportMessage(roomId, eventId, reason));

  @override
  Future<void> setRoomFavourite(String roomId, bool favourite) =>
      coreCall(() => roomFeatureSession.setRoomFavourite(roomId, favourite));

  @override
  Future<RoomDiscoveryPage> publicRooms(
    String query, {
    String? server,
    String? from,
  }) => coreCall(
    () async => _page(
      await roomFeatureSession.publicRooms(query, server: server, from: from),
    ),
  );

  @override
  Future<RoomDiscoveryPage> spaceHierarchy(String spaceId, {String? from}) =>
      coreCall(
        () async =>
            _page(await roomFeatureSession.spaceHierarchy(spaceId, from: from)),
      );

  RoomDiscoveryPage _page(matrix.RoomDiscoveryPage value) => RoomDiscoveryPage(
    nextBatch: value.nextBatch,
    rooms: List.unmodifiable(
      value.rooms.map(
        (room) => DiscoveredRoom(
          id: room.id,
          name: room.name,
          alias: room.alias,
          topic: room.topic,
          members: room.members,
          joined: room.joined,
          isSpace: room.isSpace,
          joinRule: room.joinRule,
          joinTarget: room.joinTarget,
        ),
      ),
    ),
  );
}
