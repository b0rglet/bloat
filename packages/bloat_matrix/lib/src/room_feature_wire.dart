import 'client.dart'
    show AccountProfile, HistoryProgress, HistoryExportBatch, HistoryMessage;
import 'ffi/wire.dart';
import 'room_features.dart';

MemberActions readMemberActionsRecord(WireReader r) => MemberActions(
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

RoomDiscoveryPage readRoomDiscoveryRecord(WireReader r) => RoomDiscoveryPage(
  rooms: r.list(() => _readDiscoveredRoom(r)),
  nextBatch: r.optional(r.string),
);

RoomPolicy readRoomPolicyRecord(WireReader r) => RoomPolicy(
  r.string(),
  r.string(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.boolean(),
  r.list(r.string),
  r.list(r.string),
);

AccountProfile readAccountProfileRecord(WireReader r) => AccountProfile(
  displayName: r.string(),
  deviceName: r.string(),
  hasAvatar: r.boolean(),
  managedAccount: r.boolean(),
);

HistoryProgress readHistoryProgressRecord(WireReader r) => HistoryProgress(
  pages: r.u32(),
  events: r.u32(),
  reachedStart: r.boolean(),
  finished: r.boolean(),
);

HistoryExportBatch readHistoryExportBatchRecord(WireReader r) =>
    HistoryExportBatch(
      messages: r.list(
        () => HistoryMessage(
          eventId: r.string(),
          senderId: r.string(),
          body: r.string(),
          timestampMs: r.i64(),
        ),
      ),
      scannedEvents: r.u32(),
      finished: r.boolean(),
      limited: r.boolean(),
    );
