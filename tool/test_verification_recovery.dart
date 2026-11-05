/// Incoming SAS recovery after transport failure, with an independent peer.
library;

import 'dart:io';

import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';
import 'test_matrix_interop.dart' show JavaScriptClient, requireInterop;

Future<void> main() => toolMain(() async {
  final executable = await buildWorker();
  final root = await Directory.systemTemp.createTemp(
    'bloat-verification-recovery-',
  );
  await fixturePrivateDirectory(root);
  LocalMatrixServer? server;
  FaultProxy? proxy;
  Worker? worker;
  JavaScriptClient? peer;
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    proxy = await FaultProxy.create(server.url);
    final password = fixtureSecret(24);
    await server.register('alice', password);
    peer = await JavaScriptClient.start();
    await peer.call(
      'login',
      args: {'server': server.url, 'user': 'alice', 'password': password},
    );
    await peer.call(
      'bootstrap',
      args: {'password': password, 'passphrase': fixtureSecret(24)},
    );
    worker = await Worker.start(executable);
    final record = await worker.call(
      'login',
      args: {
        'server': proxy.url,
        'user': 'alice',
        'password': password,
        'path': '${root.path}/client',
        'secret': fixtureSecret(32),
      },
    );
    await worker.call('start_sync');
    final active = worker, other = peer;
    await eventually(
      () async => (await active.call('state'))['state'] == 'Online',
    );
    await peer.call(
      'device_trust',
      args: {'user': record['user'], 'device': record['device']},
    );
    await peer.call('verify', args: {'device': record['device']});
    final offers = await eventually(() => active.call('offers')) as List;
    requireInterop(
      offers.length == 1,
      'Expected one incoming verification offer.',
    );
    await proxy.setOnline(false);
    String? acceptanceError;
    try {
      await worker.call(
        'accept_verification',
        args: {'id': offers.first['id']},
      );
    } on WorkerFailure catch (error) {
      acceptanceError = error.message;
    }
    requireInterop(
      acceptanceError?.contains(
                'start a new verification on the other device',
              ) ==
              true &&
          !acceptanceError!.contains('expired or was handled'),
      'Failed acceptance must explain how to recover, not claim the offer expired.',
    );
    await proxy.setOnline(true);
    await eventually(
      () async => (await active.call('state'))['state'] == 'Online',
    );
    requireInterop(
      (await worker.call('offers') as List).isEmpty,
      'The unusable SDK acceptance attempt must not be offered for replay.',
    );
    requireInterop(
      (await worker.call('security'))['verified'] == false,
      'Failed acceptance must never trust the device.',
    );
    // The pinned Matrix JS VerificationPhase.Cancelled value is 5. Reconnect
    // immediately so the bounded best-effort SDK cancellation can reach it.
    await eventually(
      () async => (await other.call('verification_state'))['phase'] == 5,
      timeout: const Duration(seconds: 10),
      description: 'independent peer receives failed-attempt cancellation',
    );

    // A new SDK flow, rather than replaying the already-Ready request, must
    // recover normally and still require both explicit SAS confirmations.
    await peer.call('verify', args: {'device': record['device']});
    final replacement = await eventually(() async {
      final current = await active.call('offers') as List;
      return current
          .where((offer) => offer['id'] != offers.first['id'])
          .firstOrNull;
    });
    await worker.call('accept_verification', args: {'id': replacement['id']});
    await eventually(
      () async {
        final native = await active.call('verification_state');
        final independent = await other.call('verification_state');
        if (native['stage'] != 'compare' ||
            !fixtureTruthy(independent['decimals'])) {
          return false;
        }
        requireInterop(
          native['decimals'].toString() == independent['decimals'].toString(),
          'Recovered verification must show matching SAS values.',
        );
        return true;
      },
      timeout: const Duration(seconds: 90),
      description: 'new-flow SAS comparison',
    );
    requireInterop(
      (await worker.call('security'))['verified'] == false,
      'Displaying the new SAS code must still require confirmation.',
    );
    await worker.call('confirm_verification');
    await peer.call('confirm');
    await eventually(
      () async => (await active.call('verification_state'))['stage'] == 'done',
    );
    await eventually(
      () async => (await other.call('verification_state'))['done'],
    );
    requireInterop(
      (await worker.call('security'))['verified'] == true,
      'The new independently confirmed flow must verify the device.',
    );
    stdout.writeln(
      'PASS failed incoming acceptance gives restart guidance; a new independent SAS flow completes safely',
    );
  } finally {
    await proxy?.setOnline(true);
    await worker?.close();
    await peer?.close();
    await proxy?.close();
    await server?.stop();
    await root.delete(recursive: true);
  }
});
