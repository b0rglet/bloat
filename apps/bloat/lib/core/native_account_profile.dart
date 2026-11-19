import 'dart:typed_data';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;

import 'account_profile_backend.dart';
import 'native_model_adapters.dart';

mixin NativeAccountProfile
    implements AccountProfileBackend, EncryptionSetupBackend {
  matrix.ChatSession get profileSession;

  @override
  Future<AccountProfile> accountProfile() => coreCall(() async {
    final value = await profileSession.accountProfile();
    return AccountProfile(
      displayName: value.displayName,
      deviceName: value.deviceName,
      hasAvatar: value.hasAvatar,
      managedAccount: value.managedAccount,
    );
  });
  @override
  Future<void> setProfileName(String name) =>
      coreCall(() => profileSession.setProfileName(name));
  @override
  Future<void> setDeviceName(String name) =>
      coreCall(() => profileSession.setDeviceName(name));
  @override
  Future<void> setProfileAvatar(String mime, Uint8List bytes) =>
      coreCall(() => profileSession.setProfileAvatar(mime, bytes));
  @override
  Future<bool> initializeEncryption({String? password}) =>
      coreCall(() => profileSession.initializeEncryption(password: password));
  @override
  Future<String> rotateRecoveryKey() =>
      coreCall(profileSession.rotateRecoveryKey);
  @override
  Future<String?> accountManagementUrl() =>
      coreCall(profileSession.accountManagementUrl);
}
