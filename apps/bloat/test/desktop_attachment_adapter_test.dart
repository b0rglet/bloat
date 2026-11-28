import 'dart:ui' as ui;

import 'package:bloat/platform/desktop_services.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const desktop = DesktopServices();
  const methods = MethodChannel('dev.slopbot.desktop_services/methods');
  const events = MethodChannel('dev.slopbot.desktop_services/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    calls.clear();
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call.method);
      return [];
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(events, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Matcher attachmentError([String? message]) {
    final error = isA<PlatformException>().having(
      (e) => e.code,
      'code',
      'attachment',
    );
    return message == null
        ? error
        : error.having((e) => e.message, 'message', message);
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    test(
      '${platform.name} pickers stage streamed handles and release them after use',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        expect(desktop.pickerAvailable, isTrue);
        expect(desktop.filesAvailable, isFalse);
        await expectLater(
          desktop.pickAttachments(paste: true),
          throwsA(
            isA<PlatformException>().having(
              (e) => e.code,
              'code',
              'unsupported',
            ),
          ),
        );
        messenger.setMockMethodCallHandler(methods, (call) async {
          calls.add(call.method);
          return switch (call.method) {
            'files.pickPhotos' => [
              {
                'id': 'photo',
                'name': 'image.heic',
                'mime': 'image/heic',
                'size': 2,
              },
            ],
            'files.read' => Uint8List.fromList([12, 34]),
            'files.pick' => [],
            _ => null,
          };
        });
        final photo = (await desktop.pickPhotos()).single;
        expect(await photo.openRead().single, [12, 34]);
        await photo.close();
        expect(await desktop.pickAttachments(), isEmpty);
        expect(calls, [
          'files.pickPhotos',
          'files.read',
          'files.closeRead',
          'files.pick',
        ]);
      },
    );
  }

  test('file chooser targets the requesting macOS window', () async {
    final requestedViews = <int?>[];
    messenger.setMockMethodCallHandler(methods, (call) async {
      expect(call.method, 'files.pick');
      requestedViews.add((call.arguments as Map?)?['viewId'] as int?);
      return [];
    });
    await desktop.pickAttachments(viewId: 71);
    await desktop.pickAttachments();
    expect(requestedViews, [71, null]);
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    group(platform.name, () {
      setUp(() => debugDefaultTargetPlatformOverride = platform);

      test('unsupported native file errors retain their identity', () async {
        expect(desktop.filesAvailable, isTrue);
        messenger.setMockMethodCallHandler(methods, (_) async {
          throw PlatformException(
            code: 'unsupported',
            message: 'Files unavailable.',
          );
        });
        final unsupported = throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'unsupported',
          ),
        );
        await expectLater(desktop.pickAttachments(), unsupported);
        await expectLater(desktop.pickAttachments(paste: true), unsupported);
        await expectLater(
          desktop.saveAttachment('fixture.txt', Uint8List(1)),
          unsupported,
        );
      });

      test(
        'picker and paste return typed files with their metadata and bytes',
        () async {
          final bytes = Uint8List.fromList([0, 127, 255]);
          messenger.setMockMethodCallHandler(methods, (call) async {
            calls.add(call.method);
            return [
              {'name': 'notes.txt', 'mime': 'text/plain', 'bytes': bytes},
            ];
          });
          for (final paste in [false, true]) {
            final files = await desktop.pickAttachments(paste: paste);
            expect(files.single, isA<os.DesktopFile>());
            expect(files.single.name, 'notes.txt');
            expect(files.single.mime, 'text/plain');
            expect(files.single.bytes, orderedEquals(bytes));
          }
          expect(calls, ['files.pick', 'files.paste']);
        },
      );

      test(
        'chooser cancellation is empty but paste cancellation remains an error',
        () async {
          messenger.setMockMethodCallHandler(
            methods,
            (_) async => throw PlatformException(
              code: 'cancelled',
              message: 'File operation cancelled.',
            ),
          );
          expect(await desktop.pickAttachments(), isEmpty);
          await expectLater(
            desktop.pickAttachments(paste: true),
            throwsA(attachmentError('File operation cancelled.')),
          );
        },
      );

      test(
        'file failures and a missing implementation remain visible errors',
        () async {
          messenger.setMockMethodCallHandler(
            methods,
            (_) async => throw PlatformException(
              code: 'failed',
              message: 'File cannot be read.',
            ),
          );
          for (final paste in [false, true]) {
            await expectLater(
              desktop.pickAttachments(paste: paste),
              throwsA(attachmentError('File cannot be read.')),
            );
          }
          messenger.setMockMethodCallHandler(methods, null);
          await expectLater(
            desktop.pickAttachments(),
            throwsA(
              isA<PlatformException>()
                  .having((error) => error.code, 'code', 'unsupported')
                  .having(
                    (error) => error.message,
                    'message',
                    'Desktop implementation is not registered.',
                  ),
            ),
          );
        },
      );

      test('native selection validation rejects invalid metadata, bytes and counts', () async {
        final invalidSelections = [
          [
            {'name': 'file', 'mime': 'text/plain', 'bytes': Uint8List(0)},
          ],
          [
            {
              'name': 'file',
              'mime': 'text/plain',
              'bytes': Uint8List(os.DesktopFile.maximumBytes + 1),
            },
          ],
          [
            {'name': 7, 'mime': 'text/plain', 'bytes': Uint8List(1)},
          ],
          List.filled(os.DesktopFile.maximumCount + 1, {}),
        ];
        for (final selection in invalidSelections) {
          messenger.setMockMethodCallHandler(methods, (_) async => selection);
          for (final paste in [false, true]) {
            await expectLater(
              desktop.pickAttachments(paste: paste),
              throwsA(attachmentError()),
            );
          }
        }
      });

      test('typed events retain drop destinations and recover after malformed files', () async {
        messenger.setMockMethodCallHandler(events, (_) async => null);
        final received = <os.DesktopEvent>[];
        final failures = <Object>[];
        final subscription = desktop.events.listen(
          received.add,
          onError: failures.add,
        );
        try {
          await Future<void>.delayed(Duration.zero);
          void emit(Map value) => ui.channelBuffers.push(
            events.name,
            const StandardMethodCodec().encodeSuccessEnvelope(value),
            (_) {},
          );
          const destination = {'context': 'composer-owner', 'epoch': 7};
          final drop = {
            'type': 'files',
            'context': destination,
            'files': [
              {'name': 'file', 'mime': 'text/plain', 'bytes': Uint8List(1)},
            ],
          };
          emit({'type': 'focus', 'focused': true});
          emit({'type': 'actionsAvailable'});
          emit(drop);
          emit({
            'type': 'dropError',
            'context': destination,
            'message': 'File read failed.',
          });
          emit({
            ...drop,
            'files': List.filled(os.DesktopFile.maximumCount + 1, {}),
          });
          emit(drop);
          await Future<void>.delayed(Duration.zero);

          expect(received, hasLength(5));
          expect((received[0] as os.DesktopFocusChanged).focused, isTrue);
          expect(received[1], isA<os.NotificationActionsAvailable>());
          for (final event in [received[2], received[4]]) {
            final selected = event as os.DesktopFilesDropped;
            expect(selected.context.context, 'composer-owner');
            expect(selected.context.epoch, 7);
            expect(selected.files.single.name, 'file');
          }
          final failed = received[3] as os.DesktopDropFailed;
          expect(failed.context.context, 'composer-owner');
          expect(failed.context.epoch, 7);
          expect(failed.message, 'File read failed.');
          expect(failures, [
            isA<os.DesktopException>().having(
              (e) => e.code,
              'code',
              os.DesktopErrorCode.invalidInput,
            ),
          ]);
        } finally {
          await subscription.cancel();
        }
      });
    });
  }
}
