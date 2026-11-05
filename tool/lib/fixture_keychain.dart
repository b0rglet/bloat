/// Local development credentials in the OS vault, with no file fallback.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../matrix_clients.dart';
import 'tool_runtime.dart';

FixtureCredentialStore credentialStore() {
  if (Platform.isMacOS) return MacFixtureKeychain();
  if (Platform.isLinux) return SecretServiceFixtureKeychain();
  throw const ToolFailure(
    'The local development credential store supports macOS and Linux OS vaults.',
  );
}

class MacFixtureKeychain implements FixtureCredentialStore {
  final _security = DynamicLibrary.open(
    '/System/Library/Frameworks/Security.framework/Security',
  );
  final _cf = DynamicLibrary.open(
    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
  );
  late final _stringCreate = _cf
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Uint32),
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, int)
      >('CFStringCreateWithCString');
  late final _dataCreate = _cf
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>, IntPtr),
        Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>, int)
      >('CFDataCreate');
  late final _dictionaryCreate = _cf
      .lookupFunction<
        Pointer<Void> Function(
          Pointer<Void>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          IntPtr,
          Pointer<Void>,
          Pointer<Void>,
        ),
        Pointer<Void> Function(
          Pointer<Void>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          int,
          Pointer<Void>,
          Pointer<Void>,
        )
      >('CFDictionaryCreate');
  late final _release = _cf
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('CFRelease');
  late final _dataLength = _cf
      .lookupFunction<
        IntPtr Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('CFDataGetLength');
  late final _dataBytes = _cf
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>),
        Pointer<Uint8> Function(Pointer<Void>)
      >('CFDataGetBytePtr');
  late final _copy = _security
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
        int Function(Pointer<Void>, Pointer<Pointer<Void>>)
      >('SecItemCopyMatching');
  late final _update = _security
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Void>)
      >('SecItemUpdate');
  late final _add = _security
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
        int Function(Pointer<Void>, Pointer<Pointer<Void>>)
      >('SecItemAdd');
  Pointer<Void> _key(String name) =>
      _security.lookup<Pointer<Void>>(name).value;
  Pointer<Void> _string(String value) {
    final utf8 = value.toNativeUtf8();
    try {
      return _stringCreate(nullptr, utf8, 0x08000100);
    } finally {
      malloc.free(utf8);
    }
  }

  Pointer<Void> _dictionary(Map<Pointer<Void>, Pointer<Void>> values) {
    final keys = calloc<Pointer<Void>>(values.length),
        data = calloc<Pointer<Void>>(values.length);
    var index = 0;
    try {
      for (final entry in values.entries) {
        keys[index] = entry.key;
        data[index] = entry.value;
        index++;
      }
      return _dictionaryCreate(
        nullptr,
        keys,
        data,
        values.length,
        _cf.lookup<Void>('kCFTypeDictionaryKeyCallBacks'),
        _cf.lookup<Void>('kCFTypeDictionaryValueCallBacks'),
      );
    } finally {
      calloc.free(keys);
      calloc.free(data);
    }
  }

  @override
  Future<String?> getPassword(String service, String account) async {
    final serviceRef = _string(service), accountRef = _string(account);
    Pointer<Void>? dictionary;
    final result = calloc<Pointer<Void>>();
    try {
      dictionary = _dictionary({
        _key('kSecClass'): _key('kSecClassGenericPassword'),
        _key('kSecAttrService'): serviceRef,
        _key('kSecAttrAccount'): accountRef,
        _key('kSecReturnData'): _cf
            .lookup<Pointer<Void>>('kCFBooleanTrue')
            .value,
        _key('kSecMatchLimit'): _key('kSecMatchLimitOne'),
      });
      final status = _copy(dictionary, result);
      if (status == -25300) return null;
      if (status != 0) {
        throw const ToolFailure(
          'Could not read the local development OS credential store.',
        );
      }
      return utf8.decode(
        _dataBytes(result.value).asTypedList(_dataLength(result.value)),
      );
    } finally {
      if (result.value != nullptr) _release(result.value);
      calloc.free(result);
      if (dictionary != null) _release(dictionary);
      _release(serviceRef);
      _release(accountRef);
    }
  }

  @override
  Future<void> setPassword(String service, String account, String value) async {
    final bytes = utf8.encode(value),
        buffer = calloc<Uint8>(utf8.encode(value).length);
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    final serviceRef = _string(service), accountRef = _string(account);
    Pointer<Void>? data, query, attributes, combined;
    try {
      data = _dataCreate(nullptr, buffer, bytes.length);
      buffer.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      bytes.fillRange(0, bytes.length, 0);
      final identifying = {
        _key('kSecClass'): _key('kSecClassGenericPassword'),
        _key('kSecAttrService'): serviceRef,
        _key('kSecAttrAccount'): accountRef,
      };
      query = _dictionary(identifying);
      attributes = _dictionary({_key('kSecValueData'): data});
      var status = _update(query, attributes);
      if (status == -25300) {
        combined = _dictionary({...identifying, _key('kSecValueData'): data});
        status = _add(combined, nullptr);
        if (status == -25299) status = _update(query, attributes);
      }
      if (status != 0) {
        throw const ToolFailure(
          'Could not save the local development OS credential store.',
        );
      }
    } finally {
      buffer.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      calloc.free(buffer);
      bytes.fillRange(0, bytes.length, 0);
      for (final ref in [combined, attributes, query, data]) {
        if (ref != null) _release(ref);
      }
      _release(serviceRef);
      _release(accountRef);
    }
  }
}

class SecretServiceFixtureKeychain implements FixtureCredentialStore {
  @override
  Future<String?> getPassword(String service, String account) async {
    final result = await Process.run('secret-tool', [
      'lookup',
      'service',
      service,
      'account',
      account,
    ]);
    if (result.exitCode == 1) return null;
    if (result.exitCode != 0) {
      throw const ToolFailure(
        'Could not read the local development Secret Service vault.',
      );
    }
    final value = result.stdout as String;
    return value.endsWith('\n') ? value.substring(0, value.length - 1) : value;
  }

  @override
  Future<void> setPassword(String service, String account, String value) async {
    final process = await Process.start('secret-tool', [
      'store',
      '--label=Bloat local Matrix fixture',
      'service',
      service,
      'account',
      account,
    ]);
    final out = process.stdout.drain<void>(),
        err = process.stderr.drain<void>();
    process.stdin.write(value);
    await process.stdin.close();
    final code = await process.exitCode;
    await Future.wait([out, err]);
    if (code != 0) {
      throw const ToolFailure(
        'Could not save the local development Secret Service vault.',
      );
    }
  }
}
