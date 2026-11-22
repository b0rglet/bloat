import 'dart:ffi';
import 'dart:io';

/// Probe without signalling or changing the process under test.
Future<bool> processIsRunning(int pid) async {
  if (!Platform.isWindows) {
    return (await Process.run('/bin/kill', ['-0', '$pid'])).exitCode == 0;
  }
  final kernel = DynamicLibrary.open('kernel32.dll');
  final open = kernel
      .lookupFunction<
        IntPtr Function(Uint32, Int32, Uint32),
        int Function(int, int, int)
      >('OpenProcess');
  final wait = kernel
      .lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>(
        'WaitForSingleObject',
      );
  final close = kernel
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final lastError = kernel.lookupFunction<Uint32 Function(), int Function()>(
    'GetLastError',
  );
  final handle = open(0x00100000, 0, pid); // SYNCHRONIZE
  if (handle == 0) {
    final error = lastError();
    if (error == 87) return false; // No process with this ID.
    throw OSError('OpenProcess', error);
  }
  try {
    return switch (wait(handle, 0)) {
      0 => false, // WAIT_OBJECT_0
      258 => true, // WAIT_TIMEOUT
      _ => throw OSError('WaitForSingleObject', lastError()),
    };
  } finally {
    close(handle);
  }
}
