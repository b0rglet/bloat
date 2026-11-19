/// Bounded streaming for disposable Matrix fixture gateways. These limits are
/// fixture resource budgets, independent of Bloat's production upload limits.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

const fixtureMediaByteLimit = 64 * 1024 * 1024;
const _chunkBytes = 64 * 1024;
const _idleTimeout = Duration(seconds: 30);

bool isFixtureMediaPath(String path) =>
    path.startsWith('/_matrix/media/') ||
    path.startsWith('/_matrix/client/v1/media/');

Stream<List<int>> _boundedChunks(Stream<List<int>> source) async* {
  var received = 0;
  await for (final bytes in source.timeout(_idleTimeout)) {
    received += bytes.length;
    if (received > fixtureMediaByteLimit) {
      throw const FormatException('Fixture media exceeded its byte limit.');
    }
    for (var offset = 0; offset < bytes.length; offset += _chunkBytes) {
      final end = (offset + _chunkBytes).clamp(0, bytes.length);
      yield bytes is Uint8List
          ? Uint8List.sublistView(bytes, offset, end)
          : bytes.sublist(offset, end);
    }
  }
}

void _copyHeaders(HttpHeaders source, HttpHeaders destination) {
  source.forEach((key, values) {
    if (!{
      'connection',
      'transfer-encoding',
      'content-length',
    }.contains(key.toLowerCase())) {
      destination.set(key, values);
    }
  });
}

/// Call only after the gateway has validated an origin-form target belonging
/// to its owned upstream. Redirects remain responses; they are never followed.
Future<void> forwardFixtureMedia(
  HttpRequest request,
  HttpClient client,
  Uri target, {
  Map<String, String> requestHeaders = const {},
  void Function(int status)? onResponse,
}) async {
  if (request.contentLength > fixtureMediaByteLimit) {
    request.response.statusCode = HttpStatus.requestEntityTooLarge;
    await request.response.close();
    return;
  }
  final forwarded = await client.openUrl(request.method, target);
  forwarded.followRedirects = false;
  _copyHeaders(request.headers, forwarded.headers);
  requestHeaders.forEach(forwarded.headers.set);
  forwarded.contentLength = request.contentLength;
  try {
    // addStream propagates transport backpressure to the incoming stream.
    await forwarded.addStream(_boundedChunks(request));
  } on FormatException catch (error, stack) {
    forwarded.abort(error, stack);
    request.response.statusCode = HttpStatus.requestEntityTooLarge;
    await request.response.close();
    return;
  }
  final response = await forwarded.close().timeout(_idleTimeout);
  onResponse?.call(response.statusCode);
  if (response.contentLength > fixtureMediaByteLimit) {
    request.response.statusCode = HttpStatus.badGateway;
    await request.response.close();
    return;
  }
  request.response.statusCode = response.statusCode;
  _copyHeaders(response.headers, request.response.headers);
  request.response.contentLength = response.contentLength;
  try {
    if (request.method != 'HEAD') {
      await request.response.addStream(_boundedChunks(response));
    }
    await request.response.close();
  } catch (_) {
    // Once streamed headers have been sent we cannot replace the status. Tear
    // down the transport so an unknown-length partial body cannot look complete.
    final socket = await request.response.detachSocket(writeHeaders: false);
    socket.destroy();
    rethrow;
  }
}
