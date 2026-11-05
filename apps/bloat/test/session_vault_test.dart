import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/platform/session_vault.dart';

void main() {
  test('restores a saved Keychain session without creating a new device', () async {
    final account = StoredAccount(
      storeId: 'a' * 32,
      storeSecret: 'b' * 64,
      homeserver: 'https://matrix.invalid',
      userId: '@alice:matrix.invalid',
      deviceId: 'SAVED_DEVICE',
      sessionJson: '{"device_id":"SAVED_DEVICE"}',
    );
    FlutterSecureStorage.setMockInitialValues({
      'bloat.account.v1': account.encode(),
    });
    final restored = await const SessionVault().read();
    expect(restored?.storeId, account.storeId);
    expect(restored?.deviceId, account.deviceId);
    expect(restored?.storeSecret, account.storeSecret);
  });
  test('a malformed stored account cannot escape the account directory', () {
    expect(
      () => StoredAccount.decode(
        jsonEncode({'version': 1, 'storeId': '../../other-account'}),
      ),
      throwsA(isA<ChatFailure>()),
    );
    expect(() => StoredAccount.decode('not json'), throwsA(isA<ChatFailure>()));
  });
}
