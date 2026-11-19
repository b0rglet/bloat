import 'dart:typed_data';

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

abstract interface class AccountProfileBackend {
  Future<AccountProfile> accountProfile();
  Future<void> setProfileName(String name);
  Future<void> setDeviceName(String name);
  Future<void> setProfileAvatar(String mime, Uint8List bytes);
  Future<String?> accountManagementUrl();
}

abstract interface class EncryptionSetupBackend {
  /// False requests password confirmation; existing identities are never reset.
  Future<bool> initializeEncryption({String? password});
  Future<String> rotateRecoveryKey();
}
