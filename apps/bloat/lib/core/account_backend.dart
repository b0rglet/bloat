import 'models.dart';

import 'package:flutter/foundation.dart';

class SecurityInfo {
  const SecurityInfo({
    required this.deviceId,
    required this.verified,
    required this.recovery,
    required this.backup,
    required this.hasIdentity,
    this.canInitialize = false,
  });
  final String deviceId, recovery, backup;
  final bool verified, hasIdentity;
  final bool canInitialize;
}

class VerificationState {
  const VerificationState({
    required this.stage,
    this.deviceId = '',
    this.emoji = const [],
    this.labels = const [],
    this.decimals = const [],
  });
  final String stage, deviceId;
  final List<String> emoji, labels;
  final List<int> decimals;
}

abstract interface class VerificationSession {
  Stream<VerificationState> watch();
  Future<void> confirm();
  Future<void> cancel({bool mismatch = false});
}

abstract interface class AccountBackend {
  ValueListenable<String?> get accountWarning;
  Future<SecurityInfo> securityStatus();
  Future<VerificationSession> requestVerification();
  Future<void> recoverKeys(String key);
  Future<String> enableRecovery();
}

/// Verifies another Matrix user's identity without changing this account's
/// self-device verification and recovery flow.
abstract interface class UserVerificationBackend {
  Future<VerificationSession> requestUserVerification(String userId);
}

class IncomingMessageNotification {
  const IncomingMessageNotification({
    this.authenticity = MessageAuthenticity.unknown,
    this.timestampKnown = true,
    required this.roomId,
    required this.eventId,
    required this.roomName,
    required this.senderId,
    required this.senderName,
    required this.timestamp,
    this.body,
    this.noisy = false,
    this.highlighted = false,
    this.threadRootId,
  });
  final MessageAuthenticity authenticity;
  final bool timestampKnown;
  final String roomId, eventId, roomName, senderId, senderName;
  final String? body;
  final String? threadRootId;
  final DateTime timestamp;
  final bool noisy, highlighted;
}

abstract interface class NotificationBackend {
  String get notificationAccountId;
  Stream<IncomingMessageNotification> watchNotifications();
  Future<void> markRoomRead(String roomId, String eventId);
}

class DeviceVerificationOffer {
  const DeviceVerificationOffer({
    required this.id,
    required this.userId,
    required this.deviceId,
  });
  final String id, userId, deviceId;
}

abstract interface class DeviceVerificationUpdates {
  Stream<bool> watchDeviceVerification();
}

abstract interface class IncomingVerificationBackend {
  Stream<List<DeviceVerificationOffer>> watchVerificationOffers();
  Future<VerificationSession> acceptVerificationOffer(String id);
  Future<void> rejectVerificationOffer(String id);
}

/// Loss-sensitive boundaries must confirm rotated credentials reached Keychain.
abstract interface class SessionPersistenceBackend {
  Future<void> flushSessionChecked();
}

/// Freeze token rotation and persist the final record before committing exit.
/// Cancellation resumes the live owner when any checked local save fails.
abstract interface class CheckedShutdownBackend {
  Future<void> prepareShutdownChecked();
  Future<void> commitShutdown();
  Future<void> cancelShutdown();
}

/// Process exit saves the session already available locally without waiting
/// for network refresh. Full owner teardown can finish after exit is granted;
/// a same-process reopen must await shutdown before opening another owner.
abstract interface class ProcessExitBackend {
  Future<void> prepareProcessExit();
  void commitProcessExit();
  Future<void> cancelProcessExit();
}

/// Persist manual sign-out before any network or credential-storage work.
abstract interface class SignOutIntentBackend {
  Future<void> markSignOutIntent();
}
