part of 'client.dart';

MemberActions _readMemberActions(WireReader r) => MemberActions(
  own: r.boolean(),
  ignored: r.boolean(),
  membership: r.string(),
  powerLevel: r.string(),
  ownPowerLevel: r.string(),
  canKick: r.boolean(),
  canBan: r.boolean(),
  canUnban: r.boolean(),
  canSetPower: r.boolean(),
);

DiscoveredRoom _readDiscoveredRoom(WireReader r) => DiscoveredRoom(
  id: r.string(),
  name: r.string(),
  alias: r.string(),
  topic: r.string(),
  members: r.u32(),
  joined: r.boolean(),
  isSpace: r.boolean(),
  joinRule: r.string(),
  joinTarget: r.string(),
);

RoomDiscoveryPage _readRoomDiscoveryPage(WireReader r) => RoomDiscoveryPage(
  rooms: r.list(() => _readDiscoveredRoom(r)),
  nextBatch: r.optional(r.string),
);

extension RoomFeatures on ChatSession {
  Future<List<bool>> notificationDefaults() =>
      _call(204, null, (r) => r.list(r.boolean));
  Future<void> setNotificationDefault(bool encrypted, bool direct, bool all) =>
      _call(
        205,
        WireWriter()
          ..boolean(encrypted)
          ..boolean(direct)
          ..boolean(all),
        (_) {},
      );
  Future<MemberActions> memberActions(String roomId, String userId) => _call(
    130,
    WireWriter()
      ..string(roomId)
      ..string(userId),
    _readMemberActions,
  );

  Future<void> moderateMember(
    String roomId,
    String userId,
    String action, {
    String reason = '',
    int powerLevel = 0,
  }) => _call(
    131,
    WireWriter()
      ..string(roomId)
      ..string(userId)
      ..string(action)
      ..string(reason)
      ..string('$powerLevel'),
    (_) {},
  );

  Future<void> setUserIgnored(String userId, bool ignored) => _call(
    132,
    WireWriter()
      ..string(userId)
      ..boolean(ignored),
    (_) {},
  );

  Future<List<String>> ignoredUsers() =>
      _call(133, null, (r) => r.list(r.string));

  Future<void> reportMessage(String roomId, String eventId, String reason) =>
      _call(
        134,
        WireWriter()
          ..string(roomId)
          ..string(eventId)
          ..string(reason),
        (_) {},
      );

  Future<void> setRoomFavourite(String roomId, bool favourite) => _call(
    135,
    WireWriter()
      ..string(roomId)
      ..boolean(favourite),
    (_) {},
  );

  Future<RoomDiscoveryPage> publicRooms(
    String query, {
    String? server,
    String? from,
  }) => _call(
    136,
    WireWriter()
      ..string(query)
      ..optionalString(server)
      ..optionalString(from),
    _readRoomDiscoveryPage,
  );

  Future<RoomDiscoveryPage> spaceHierarchy(String spaceId, {String? from}) =>
      _call(
        137,
        WireWriter()
          ..string(spaceId)
          ..optionalString(from),
        _readRoomDiscoveryPage,
      );
  Future<String> roomNotificationOverride(String room) =>
      _call(190, WireWriter()..string(room), (r) => r.string());
  Future<RoomChange> setNotificationOverride(String room, String mode) => _call(
    191,
    WireWriter()
      ..string(room)
      ..string(mode),
    (r) => readRoomChange(r),
  );
  Future<List<String>> notificationKeywords() =>
      _call(192, null, (r) => r.list(r.string));
  Future<void> changeNotificationKeyword(String keyword, bool add) => _call(
    193,
    WireWriter()
      ..string(keyword)
      ..boolean(add),
    (_) {},
  );
  Future<void> forwardMessage(String source, String row, String destination) =>
      _call(
        194,
        WireWriter()
          ..string(source)
          ..string(row)
          ..string(destination),
        (_) {},
      );
  Future<void> typingNotice(String room, bool typing) => _call(
    195,
    WireWriter()
      ..string(room)
      ..boolean(typing),
    (_) {},
  );
  Stream<List<String>> watchTyping(String room) =>
      _watch(196, WireWriter()..string(room), (r) => r.list(r.string));
  Future<RoomChange> createConversation(
    String name,
    String topic,
    bool public,
    bool space,
    bool encrypted,
    String alias,
  ) => _call(
    197,
    WireWriter()
      ..string(name)
      ..string(topic)
      ..boolean(public)
      ..boolean(space)
      ..boolean(encrypted)
      ..string(alias),
    (r) => readRoomChange(r),
  );
  Future<RoomPolicy> roomPolicy(String room) =>
      _call(198, WireWriter()..string(room), (r) => _readPolicy(r));
  Future<void> changeRoomPolicy(
    String room,
    String field,
    String expected,
    String value,
  ) => _call(
    199,
    WireWriter()
      ..string(room)
      ..string(field)
      ..string(expected)
      ..string(value),
    (_) {},
  );
  Future<void> setSpaceChild(String room, String child, bool add) => _call(
    200,
    WireWriter()
      ..string(room)
      ..string(child)
      ..boolean(add),
    (_) {},
  );
  Future<Uint8List?> spaceThumbnail(String room, String avatar) => _call(
    212,
    WireWriter()
      ..string(room)
      ..string(avatar),
    (r) => r.optional(r.payload),
  );
  Future<MemberProfile> memberProfile(String room, String user) => _call(
    214,
    WireWriter()
      ..string(room)
      ..string(user),
    (r) => (name: r.string(), avatarKey: r.optional(r.string)),
  );
  Future<Uint8List?> memberThumbnail(String room, String user, String avatar) =>
      _call(
        215,
        WireWriter()
          ..string(room)
          ..string(user)
          ..string(avatar),
        (r) => r.optional(r.payload),
      );
  Future<RoomHighlightPage> roomHighlights(
    String room, {
    required bool cached,
    String? from,
  }) => _call(
    213,
    WireWriter()
      ..string(room)
      ..boolean(cached)
      ..optionalString(from),
    (r) => (
      events: r.list(
        () => (
          eventId: r.string(),
          sender: r.string(),
          timestampMs: r.u64(),
          threadRoot: r.optional(r.string),
        ),
      ),
      next: r.optional(r.string),
    ),
  );

  Future<List<String>> pinnedMessages(String room) =>
      _call(201, WireWriter()..string(room), (r) => r.list(r.string));
  Future<String?> pinPreview(String room, String event) => _call(
    206,
    WireWriter()
      ..string(room)
      ..string(event),
    (r) => r.optional(r.string),
  );
  Future<void> setMessagePin(String room, String event, bool pin) => _call(
    202,
    WireWriter()
      ..string(room)
      ..string(event)
      ..boolean(pin),
    (_) {},
  );
  Future<LinkPreview> urlPreview(String url) =>
      _call(203, WireWriter()..string(url), (r) => _readPreview(r));
}

RoomPolicy _readPolicy(WireReader r) => RoomPolicy(
  r.string(),
  r.string(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.list(r.string),
);
LinkPreview _readPreview(WireReader r) {
  final fields = r.list(r.string);
  if (fields.length != 2) throw const FormatException('Invalid link preview.');
  return LinkPreview(fields.first, fields.last);
}
