import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/scroll_anchor.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/workspace_store.dart';

void main() {
  late Directory directory;
  late WorkspaceStore store;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bloat-workspace-test-');
    store = WorkspaceStore(
      file: File('${directory.path}/workspace.enc'),
      accountId: 'a' * 32,
      storeSecret: 'b' * 64,
    );
  });
  tearDown(() async => directory.delete(recursive: true));
  const snapshot = WorkspaceSnapshot(
    drafts: {'!room:local': 'An unsent private draft 🌲'},
    selectedRoomId: '!room:local',
    usernameWidth: 207.5,
    sidebarWidth: 310,
  );
  test(
    'a fresh reader restores drafts and layout without plaintext on disk',
    () async {
      await store.write(snapshot);
      final bytes = await store.file.readAsString();
      expect(bytes, isNot(contains('private draft')));
      expect(bytes, isNot(contains('!room:local')));
      final reopened = WorkspaceStore(
        file: store.file,
        accountId: store.accountId,
        storeSecret: store.storeSecret,
      );
      final loaded = await reopened.read();
      expect(loaded.drafts, snapshot.drafts);
      expect(loaded.selectedRoomId, snapshot.selectedRoomId);
      expect(loaded.usernameWidth, 207.5);
      expect(loaded.sidebarWidth, 310);
      await store.write(snapshot);
      expect(
        await store.file.readAsString(),
        isNot(bytes),
        reason: 'Each write requires a fresh nonce.',
      );
    },
  );
  test('wrong keys, different accounts, and tampering fail without overwriting evidence', () async {
    await store.write(snapshot);
    final original = await store.file.readAsString();
    for (final wrong in [
      WorkspaceStore(
        file: store.file,
        accountId: store.accountId,
        storeSecret: 'c' * 64,
      ),
      WorkspaceStore(
        file: store.file,
        accountId: 'd' * 32,
        storeSecret: store.storeSecret,
      ),
    ]) {
      await expectLater(wrong.read(), throwsA(isA<ChatFailure>()));
      expect(await store.file.readAsString(), original);
    }
    final value = jsonDecode(original) as Map<String, dynamic>;
    final ciphertext = base64Decode(value['ciphertext'] as String)..[0] ^= 1;
    value['ciphertext'] = base64Encode(ciphertext);
    await store.file.writeAsString(jsonEncode(value));
    await expectLater(store.read(), throwsA(isA<ChatFailure>()));
    expect(await store.file.readAsString(), jsonEncode(value));
  });
  test(
    'a partially written replacement cannot hide the committed snapshot',
    () async {
      await store.write(snapshot);
      await File('${store.file.path}.pending')
          .writeAsString('interrupted write');
      expect((await store.read()).drafts, snapshot.drafts);
    },
  );
  test('invalid state cannot replace the last saved draft', () async {
    await store.write(snapshot);
    await expectLater(
      store.write(WorkspaceSnapshot(drafts: {'!room:local': 'x' * (maxDraftBytes + 1)})),
      throwsA(isA<ChatFailure>()),
    );
    expect((await store.read()).drafts, snapshot.drafts);
  });
  test('decrypts the fixed v1 workspace encryption fixture', () async {
    // Fixed ciphertext generated independently with Swift CryptoKit using the
    // v1 HKDF/AES-GCM contract and this file's synthetic account/key. Never
    // regenerate it from WorkspaceStore: it must catch changes to that contract.
    await File('test/fixtures/workspace_v1.enc').copy(store.file.path);
    final restored = await store.read();
    expect(
      restored.drafts['!room:local'],
      'A saved Bloat draft',
    );
    expect(restored.selectedRoomId, '!room:local');
    expect(restored.usernameWidth, 207.5);
    expect(restored.sidebarWidth, 310);
    await store.write(restored);
    expect((await store.read()).drafts, restored.drafts);
  });
  test('offline read gaps, reminders and sharing preference survive encrypted storage', () async {
    const progress = RoomReadProgress(
      seen: r'$seen',
      fullyRead: r'$before-gap',
      viewed: [r'$seen'],
      olderUnread: 12,
      pending: true,
      reminder: true,
      reminderPending: true,
    );
    await store.write(
      const WorkspaceSnapshot(
        readProgress: {'!private:local': progress},
        shareReadReceipts: true,
      ),
    );
    final encrypted = await store.file.readAsString();
    expect(encrypted, isNot(contains('!private:local')));
    expect(encrypted, isNot(contains(r'$before-gap')));
    final restored = await store.read();
    expect(restored.shareReadReceipts, isTrue);
    expect(
      restored.readProgress['!private:local']!.toJson(),
      progress.toJson(),
    );
  });
  test(
    'version one workspaces retain drafts and default to private receipts',
    () {
      final original = snapshot.toJson()
        ..['version'] = 1
        ..remove('reads')
        ..remove('shareReadReceipts');
      original.remove('scrollAnchors');
      original.remove('appearance');
      final restored = WorkspaceSnapshot.fromJson(original);
      expect(restored.drafts, snapshot.drafts);
      expect(restored.selectedRoomId, snapshot.selectedRoomId);
      expect(restored.usernameWidth, snapshot.usernameWidth);
      expect(restored.readProgress, isEmpty);
      expect(restored.shareReadReceipts, isFalse);
      expect(restored.appearance.palette.name, 'dark');
      expect(restored.appearance.reduceTransparency, isFalse);
    },
  );
  test('scroll anchors survive encryption and invalid positions preserve the last snapshot', () async {
    const anchor = ScrollAnchor(
      messageId: 'native-row-24',
      eventId: r'$stable-event',
      top: -8.5,
      pixels: 1720,
    );
    await store.write(
      const WorkspaceSnapshot(scrollAnchors: {'!room:local': anchor}),
    );
    expect(await store.file.readAsString(), isNot(contains(r'$stable-event')));
    expect((await store.read()).scrollAnchors['!room:local'], anchor);
    await expectLater(
      store.write(
        const WorkspaceSnapshot(
          scrollAnchors: {
            '!room:local': ScrollAnchor(
              messageId: 'bad',
              top: double.nan,
              pixels: 0,
            ),
          },
        ),
      ),
      throwsA(isA<ChatFailure>()),
    );
    expect((await store.read()).scrollAnchors['!room:local'], anchor);
  });
}
