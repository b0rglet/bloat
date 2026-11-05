import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';

import '../core/models.dart';
import '../core/workspace.dart';

// Versioned domain separates workspace keys from other uses of the store secret.
const _workspaceDomain = 'bloat.workspace.v1';

class WorkspaceStore {
  WorkspaceStore({
    required this.file,
    required this.accountId,
    required this.storeSecret,
  });
  final File file;
  final String accountId, storeSecret;
  Future<WorkspaceSnapshot> read() async {
    if (!await file.exists()) return const WorkspaceSnapshot();
    try {
      if (await file.length() > maxWorkspaceFileBytes) {
        throw const FormatException();
      }
      final value = await file.readAsString();
      final secret = storeSecret, account = accountId;
      final clear = await Isolate.run(() => _decrypt(value, secret, account));
      return WorkspaceSnapshot.fromJson(
        jsonDecode(clear) as Map<String, dynamic>,
      );
    } catch (_) {
      throw const ChatFailure(
        'Your saved drafts and layout could not be decrypted. Your local data has been preserved.',
      );
    }
  }

  Future<void> write(WorkspaceSnapshot value) async {
    // Reject invalid/oversized state before touching the committed file.
    WorkspaceSnapshot.fromJson(value.toJson());
    final clear = jsonEncode(value.toJson()),
        secret = storeSecret,
        account = accountId;
    final encrypted = await Isolate.run(() => _encrypt(clear, secret, account));
    if (utf8.encode(encrypted).length > maxWorkspaceFileBytes) {
      throw const ChatFailure(
        'The encrypted workspace exceeds its storage limit. The previous snapshot has been kept.',
      );
    }
    // The account directory is mode 0700, created/protected by the Rust core.
    // A crash leaves either the old snapshot or the complete new snapshot.
    final pending = File('${file.path}.pending');
    await pending.writeAsString(encrypted, flush: true);
    await pending.rename(file.path);
  }
}

Future<SecretKey> _key(String secret, String account) {
  if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(secret)) {
    throw const FormatException();
  }
  final bytes = [
    for (var i = 0; i < secret.length; i += 2)
      int.parse(secret.substring(i, i + 2), radix: 16),
  ];
  return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: SecretKey(bytes),
    nonce: utf8.encode(_workspaceDomain),
    info: utf8.encode(account),
  );
}

Future<String> _encrypt(String clear, String secret, String account) async {
  final cipher = AesGcm.with256bits();
  final box = await cipher.encrypt(
    utf8.encode(clear),
    secretKey: await _key(secret, account),
    aad: utf8.encode('$_workspaceDomain|$account'),
  );
  return jsonEncode({
    'version': 1,
    'nonce': base64Encode(box.nonce),
    'ciphertext': base64Encode(box.cipherText),
    'mac': base64Encode(box.mac.bytes),
  });
}

Future<String> _decrypt(String encrypted, String secret, String account) async {
  final value = jsonDecode(encrypted) as Map<String, dynamic>;
  if (value['version'] != 1) throw const FormatException();
  final box = SecretBox(
    base64Decode(value['ciphertext'] as String),
    nonce: base64Decode(value['nonce'] as String),
    mac: Mac(base64Decode(value['mac'] as String)),
  );
  final clear = await AesGcm.with256bits().decrypt(
    box,
    secretKey: await _key(secret, account),
    aad: utf8.encode('$_workspaceDomain|$account'),
  );
  return utf8.decode(clear);
}
