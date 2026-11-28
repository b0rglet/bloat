import 'dart:async';
import 'dart:io';

import 'package:bloat/platform/session_vault.dart';
import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Runs on an Android emulator or device with a browser installed. The sign-in
/// pages are served by this test on the device's own loopback interface, so
/// the browser opens them as it would an identity provider, without a network.
///
/// Two checks need a person or the host to act on the device and are skipped
/// unless asked for:
/// - `BLOAT_ANDROID_BACK=true`: press Back once the waiting page has loaded.
/// - `BLOAT_ANDROID_PICK=true`: choose [_documentName] and one photo, which
///   the host pushes to Download and Pictures, in each picker as it opens.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const desktop = DesktopServices();
  final callback = Uri.parse('dev.slopbot.bloat:/auth/callback');

  late HttpServer server;
  late StreamController<String> requests;
  setUp(() async {
    requests = StreamController<String>.broadcast();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri.path);
      final response = request.response;
      switch (request.uri.path) {
        case '/redirect':
          await response.redirect(
            Uri.parse(request.uri.queryParameters['to']!),
            status: HttpStatus.found,
          );
        default:
          response.headers.contentType = ContentType.html;
          response.write(
            '<!doctype html><title>Bloat test</title><h1>Waiting</h1>',
          );
          await response.close();
      }
    });
  });
  tearDown(() async {
    // A failed check must not leave its attempt open for the next one.
    await desktop.authentication.cancel();
    await server.close(force: true);
    await requests.close();
  });

  Uri page(String path, [Map<String, String>? query]) => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: server.port,
    path: path,
    queryParameters: query,
  );

  testWidgets('browser sign-in returns the callback from a Custom Tab', (
    tester,
  ) async {
    final state = secureRandomHex(16);
    final returned = callback.replace(
      queryParameters: {'code': 'fixture', 'state': state},
    );
    final loaded = requests.stream.first;
    final result = await desktop.authentication
        .authenticate(
          url: page('/redirect', {'to': returned.toString()}),
          callback: callback,
        )
        .timeout(const Duration(minutes: 1));
    expect(await loaded, '/redirect');
    expect(result.queryParameters, {'code': 'fixture', 'state': state});
    expect(result.path, '/auth/callback');
  });

  testWidgets('returning to Bloat without the callback reports cancellation', (
    tester,
  ) async {
    // The app's scheme on another route brings Bloat back, as closing the
    // browser does, without completing the attempt.
    final other = Uri.parse('dev.slopbot.bloat:/auth/other?code=forged');
    await expectLater(
      desktop.authentication
          .authenticate(
            url: page('/redirect', {'to': other.toString()}),
            callback: callback,
          )
          .timeout(const Duration(minutes: 1)),
      throwsA(
        isA<DesktopException>().having(
          (e) => e.code,
          'code',
          DesktopErrorCode.cancelled,
        ),
      ),
    );
  });

  testWidgets('a private browser session and a plain-HTTP page are refused', (
    tester,
  ) async {
    Matcher refused(DesktopErrorCode code) =>
        throwsA(isA<DesktopException>().having((e) => e.code, 'code', code));
    await expectLater(
      desktop.authentication.authenticate(
        url: page('/wait'),
        callback: callback,
        ephemeral: true,
      ),
      refused(DesktopErrorCode.unsupported),
    );
    await expectLater(
      desktop.authentication.authenticate(
        url: Uri.parse('http://example.com/auth'),
        callback: callback,
      ),
      refused(DesktopErrorCode.invalidInput),
    );
  });

  testWidgets('pressing Back in the browser reports cancellation', (
    tester,
  ) async {
    final loaded = requests.stream.first;
    final attempt = desktop.authentication.authenticate(
      url: page('/wait'),
      callback: callback,
    );
    await loaded;
    debugPrint('BLOAT_ANDROID_BACK: the waiting page is open; press Back.');
    await expectLater(
      attempt.timeout(const Duration(minutes: 2)),
      throwsA(
        isA<DesktopException>().having(
          (e) => e.code,
          'code',
          DesktopErrorCode.cancelled,
        ),
      ),
    );
  }, skip: !const bool.fromEnvironment('BLOAT_ANDROID_BACK'));

  testWidgets('the document and photo pickers stream the chosen files', (
    tester,
  ) async {
    Future<Uint8List> bytes(DesktopFile file) async => Uint8List.fromList([
      for (final c in await file.openRead().toList()) ...c,
    ]);

    debugPrint('BLOAT_ANDROID_PICK: choose $_documentName.');
    final [document] = await desktop.files.pick();
    expect(document.name, _documentName);
    expect(document.mime, 'text/plain');
    expect(await bytes(document), _documentBytes);
    await document.close();

    debugPrint('BLOAT_ANDROID_PICK: choose the one photo.');
    final [photo] = await desktop.files.pickPhotos();
    expect(photo.mime, startsWith('image/'));
    expect(photo.size, greaterThan(0));
    final read = await bytes(photo);
    expect(read.length, photo.size);
    await photo.close();
    debugPrint('Photo: ${photo.name}, ${photo.mime}, ${photo.size} bytes');

    debugPrint('BLOAT_ANDROID_PICK: cancel the document picker.');
    expect(await desktop.files.pick(), isEmpty);
  }, skip: !const bool.fromEnvironment('BLOAT_ANDROID_PICK'));
}

const _documentName = 'bloat-pick.txt';

/// The host writes these bytes to Download/bloat-pick.txt: 300 KiB, so the
/// read crosses the 256 KiB chunk boundary.
final _documentBytes = Uint8List.fromList([
  for (var i = 0; i < 300 * 1024; i++) i % 251,
]);
