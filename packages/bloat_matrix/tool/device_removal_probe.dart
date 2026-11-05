/// Disposable Tuwunel device removals through the public production ABI.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:bloat_matrix/bloat_matrix.dart';

// Fixture-only runtime stays outside the package's public implementation.
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/tool_runtime.dart';
import '../../../tool/matrix_fixture.dart';

void requireRemoval(bool condition, String check) {
  if (!condition) throw ToolFailure(check);
}

Future<void> expectRemovalFailure<T>(
  Future<T> request,
  String check, {
  CoreErrorKind? kind,
}) async {
  try {
    await request.timeout(const Duration(seconds: 20));
  } on CoreError catch (error) {
    requireRemoval(kind == null || error.kind == kind, check);
    return;
  }
  throw ToolFailure(check);
}

Future<DeviceRemovalAttempt> passwordAttempt(
  ChatSession session,
  String device,
) async {
  final attempt = await session
      .beginDeviceRemoval(device)
      .timeout(const Duration(seconds: 20));
  if (attempt == null) {
    throw const ToolFailure('Fixture did not request device authentication.');
  }
  return attempt;
}

typedef AbandonedRemoval = ({
  String server,
  String password,
  String path,
  String secret,
  String device,
  SendPort ready,
});

Future<void> abandonRemoval(AbandonedRemoval config) async {
  final hold = ReceivePort();
  ChatSession? session;
  DeviceRemovalAttempt? attempt;
  try {
    session = await ChatSession.login(
      homeserver: config.server,
      username: 'alice',
      password: config.password,
      dataPath: config.path,
      storeSecret: config.secret,
    );
    attempt = await passwordAttempt(session, config.device);
    config.ready.send(true);
    // Keep the owned attempt alive until the parent kills this isolate.
    await hold.first;
  } catch (_) {
    config.ready.send(false);
  } finally {
    attempt?.dispose();
    session?.dispose();
    hold.close();
  }
}

Future<void> main() => toolMain(() async {
  final root = await Directory.systemTemp.createTemp('bloat-device-removal-');
  await fixturePrivateDirectory(root);
  LocalMatrixServer? server;
  final sessions = <ChatSession>[];
  final attempts = <DeviceRemovalAttempt>[];
  Isolate? abandoned;
  final ready = ReceivePort(), exited = ReceivePort();
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24);
    await server.register('alice', password);
    Future<ChatSession> login(String name) async {
      final session = await ChatSession.login(
        homeserver: server!.url,
        username: 'alice',
        password: password,
        dataPath: '${root.path}/$name',
        storeSecret: fixtureSecret(32),
      );
      sessions.add(session);
      return session;
    }

    Future<DeviceRemovalAttempt> begin(ChatSession owner, String device) async {
      final attempt = await passwordAttempt(owner, device);
      attempts.add(attempt);
      return attempt;
    }

    final owner = await login('owner'), target = await login('target');
    final ownId = (await owner.sessionRecord()).deviceId;
    final targetId = (await target.sessionRecord()).deviceId;
    requireRemoval(ownId != targetId, 'Fixture sessions reused a device.');
    await expectRemovalFailure(
      owner.beginDeviceRemoval(ownId),
      'Current-device removal was not rejected.',
      kind: CoreErrorKind.invalidInput,
    );

    final cancelled = await begin(owner, targetId);
    cancelled.dispose();
    cancelled.dispose();
    await expectRemovalFailure(
      cancelled.submitPassword(password),
      'A cancelled attempt accepted a password.',
      kind: CoreErrorKind.closed,
    );
    requireRemoval(
      (await owner.accountDevices()).any((d) => d.id == targetId),
      'Cancelling the password prompt removed the device.',
    );
    stdout.writeln('PASS current-device guard and cancelled attempt disposal');

    final rejected = await begin(owner, targetId);
    await expectRemovalFailure(
      rejected.submitPassword(fixtureSecret(24)),
      'Wrong password did not fail authentication.',
      kind: CoreErrorKind.authentication,
    );
    await expectRemovalFailure(
      rejected.submitPassword(password),
      'A failed attempt retained a reusable challenge.',
      kind: CoreErrorKind.closed,
    );
    requireRemoval(
      (await owner.accountDevices()).any((d) => d.id == targetId),
      'Failed authentication removed the device.',
    );

    final fresh = await begin(owner, targetId);
    final accepted = fresh.submitPassword(password);
    final duplicate = expectRemovalFailure(
      fresh.submitPassword(password),
      'A concurrent submission was accepted.',
      kind: CoreErrorKind.closed,
    );
    await Future.wait([
      accepted.timeout(const Duration(seconds: 20)),
      duplicate,
    ]);
    await expectRemovalFailure(
      fresh.submitPassword(password),
      'A completed attempt accepted a second password.',
      kind: CoreErrorKind.closed,
    );
    final remaining = await owner.accountDevices();
    requireRemoval(
      remaining.every((d) => d.id != targetId) &&
          remaining.any((d) => d.id == ownId && d.current),
      'Device removal did not preserve the requesting session.',
    );
    await expectRemovalFailure(
      target.accountDevices(),
      'The removed device retained server access.',
    );
    stdout.writeln(
      'PASS wrong-password consumption, fresh retry, duplicate-submit isolation and real session revocation',
    );

    final survivor = await login('survivor');
    final survivorId = (await survivor.sessionRecord()).deviceId;
    final closing = await begin(owner, survivorId);
    owner.dispose();
    await expectRemovalFailure(
      closing.submitPassword(password),
      'Parent disposal left a usable removal attempt.',
      kind: CoreErrorKind.closed,
    );
    requireRemoval(
      (await survivor.accountDevices()).any((d) => d.id == survivorId),
      'Parent disposal revoked the target.',
    );
    stdout.writeln('PASS parent disposal invalidates its pending attempt');

    final left = exited.first;
    abandoned = await Isolate.spawn(abandonRemoval, (
      server: server.url,
      password: password,
      path: '${root.path}/abandoned',
      secret: fixtureSecret(32),
      device: survivorId,
      ready: ready.sendPort,
    ), onExit: exited.sendPort);
    requireRemoval(
      await ready.first.timeout(const Duration(seconds: 60)) == true,
      'Isolate did not reach a pending authentication attempt.',
    );
    abandoned.kill(priority: Isolate.immediate);
    abandoned = null;
    await left.timeout(const Duration(seconds: 10));
    requireRemoval(
      (await survivor.accountDevices()).any((d) => d.id == survivorId),
      'Isolate termination revoked a device without authentication.',
    );
    final verifier = await login('verifier');
    final afterExit = await begin(verifier, survivorId);
    await afterExit
        .submitPassword(password)
        .timeout(const Duration(seconds: 20));
    requireRemoval(
      (await verifier.accountDevices()).every((d) => d.id != survivorId),
      'A fresh attempt failed after isolate teardown.',
    );
    // This checks behavior after isolate exit. Native resource ownership is
    // checked separately; a working later request alone cannot prove no leak.
    stdout.writeln(
      'PASS isolate exit without revocation and fresh removal afterward',
    );
  } finally {
    abandoned?.kill(priority: Isolate.immediate);
    ready.close();
    exited.close();
    for (final attempt in attempts) {
      attempt.dispose();
    }
    Object? cleanupFailure;
    for (final session in sessions) {
      try {
        await session.shutdown().timeout(const Duration(seconds: 10));
      } on CoreError catch (error) {
        if (error.kind != CoreErrorKind.closed) cleanupFailure ??= error;
      } catch (error) {
        cleanupFailure ??= error;
      } finally {
        session.dispose();
      }
    }
    try {
      await server?.stop();
    } finally {
      await root.delete(recursive: true);
    }
    if (cleanupFailure != null) {
      throw const ToolFailure('Device-removal fixture session cleanup failed.');
    }
  }
});
