// The declarations intentionally match the exported C symbol names.
// ignore_for_file: non_constant_identifier_names
import 'dart:ffi';

const assetId = 'package:bloat_matrix/src/ffi/bindings.dart';
@Native<Uint32 Function()>(assetId: assetId, isLeaf: true)
external int bloat_abi_version();
@Native<Uint32 Function(Uint32)>(assetId: assetId, isLeaf: true)
external int bloat_scalar(int value);
@Native<Pointer<Void> Function(UintPtr)>(assetId: assetId)
external Pointer<Void> bloat_buffer_new(int size);
@Native<Pointer<Uint8> Function(Pointer<Void>)>(assetId: assetId, isLeaf: true)
external Pointer<Uint8> bloat_buffer_data(Pointer<Void> buffer);
@Native<Void Function(Pointer<Void>)>(assetId: assetId)
external void bloat_buffer_free(Pointer<Void> buffer);
@Native<Bool Function(Pointer<Void>, Uint64, Handle)>(assetId: assetId)
external bool bloat_buffer_ack(
  Pointer<Void> buffer,
  int claim,
  Object keepAlive,
);
@Native<Void Function(Uint64)>(assetId: assetId)
external void bloat_handle_release(int handle);
@Native<Void Function(Pointer<Void>)>(assetId: assetId)
external void bloat_handle_finalize(Pointer<Void> handle);
@Native<Void Function(Uint64)>(assetId: assetId)
external void bloat_cancel(int token);
@Native<
  Uint64 Function(Uint32, Uint64, Pointer<Void>, Uint64, Int64, Pointer<Void>)
>(assetId: assetId)
external int bloat_request(
  int operation,
  int handle,
  Pointer<Void> arguments,
  int request,
  int port,
  Pointer<Void> post,
);
