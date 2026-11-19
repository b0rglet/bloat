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
  Future<AccountProfile> accountProfile() => _call(
    110,
    null,
    (r) => AccountProfile(
      displayName: r.string(),
      deviceName: r.string(),
      hasAvatar: r.boolean(),
      managedAccount: r.boolean(),
    ),
  );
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
}
