part of 'client.dart';

class AccountProfile {
  const AccountProfile({
    required this.displayName,
    required this.deviceName,
    required this.hasAvatar,
    required this.managedAccount,
  });
  final String displayName, deviceName;
  final bool hasAvatar, managedAccount;
}

extension AccountProfileOperations on ChatSession {
  Future<AccountProfile> accountProfile() =>
      _call(110, null, readAccountProfileRecord);
  Future<void> setProfileName(String name) =>
      _call(111, WireWriter()..string(name), (_) {});
  Future<void> setDeviceName(String name) =>
      _call(112, WireWriter()..string(name), (_) {});
  Future<void> setProfileAvatar(String mime, Uint8List bytes) => _call(
    113,
    WireWriter()
      ..string(mime)
      ..payload(bytes),
    (_) {},
  );
  Future<bool> initializeEncryption({String? password}) =>
      _call(114, WireWriter()..optionalString(password), (r) => r.boolean());
  Future<String> rotateRecoveryKey() => _call(115, null, (r) => r.string());
  Future<String?> accountManagementUrl() =>
      _call(116, null, (r) => r.optional(r.string));

  /// The IANA time zone [userId] shares on their profile (`m.tz`), or null
  /// when they share none or their server keeps no such field.
  Future<String?> profileTimeZone(String userId) =>
      _call(227, WireWriter()..string(userId), (r) => r.optional(r.string));

  /// Shares [zone], an IANA name, as this account's time zone; null stops
  /// sharing one.
  Future<void> setProfileTimeZone(String? zone) =>
      _call(228, WireWriter()..optionalString(zone), (_) {});

  /// Whether syncs tell the server this account is online. Every session
  /// starts with it off, so syncs say offline until this turns it on.
  Future<void> setSharePresence(bool share) =>
      _call(229, WireWriter()..boolean(share), (_) {});
}
