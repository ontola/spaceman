import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Starts a console program that keeps running after SpaceMan quits, with a
/// console of its own but no window, and returns its process id.
///
/// Dart's detached mode gives the child no console at all. Windows
/// PowerShell 5.1 then exits at once without running anything (seen on
/// Windows 11 build 26300), and a headless conhost in between only works
/// some of the time. CREATE_NO_WINDOW gives the child a console without a
/// window, and CreateProcessW does not tie the child to SpaceMan.
int startWithoutWindow(
  String executable,
  List<String> arguments, {
  Map<String, String> environment = const {},
}) {
  final commandLine = [executable, ...arguments].map(quoteArgument).join(' ');
  final env = {...Platform.environment, ...environment};
  // Windows wants the block sorted by name, case-insensitively.
  final names = env.keys.toList()
    ..sort((a, b) => a.toUpperCase().compareTo(b.toUpperCase()));
  final block =
      '${names.map((name) => '$name=${env[name]}\u0000').join()}\u0000';

  return using((arena) {
    final command = commandLine.toNativeUtf16(allocator: arena);
    final environmentBlock = _utf16(block, arena);
    final startup = arena<_StartupInfo>()..ref.cb = sizeOf<_StartupInfo>();
    final process = arena<_ProcessInformation>();
    final ok = _createProcess(
      nullptr,
      command,
      nullptr,
      nullptr,
      0,
      _createNoWindow | _createNewProcessGroup | _createUnicodeEnvironment,
      environmentBlock.cast(),
      nullptr,
      startup,
      process,
    );
    if (ok == 0) {
      throw ProcessException(
        executable,
        const [],
        'CreateProcessW failed',
        _getLastError(),
      );
    }
    _closeHandle(process.ref.hThread);
    _closeHandle(process.ref.hProcess);
    return process.ref.dwProcessId;
  });
}

/// Quotes one argument the way CommandLineToArgvW and the C runtime split
/// them again.
String quoteArgument(String argument) {
  if (argument.isNotEmpty && !argument.contains(RegExp(r'[\s"]'))) {
    return argument;
  }
  final out = StringBuffer('"');
  var backslashes = 0;
  for (final char in argument.split('')) {
    if (char == r'\') {
      backslashes++;
      continue;
    }
    if (char == '"') {
      out.write(r'\' * (backslashes * 2 + 1));
    } else {
      out.write(r'\' * backslashes);
    }
    backslashes = 0;
    out.write(char);
  }
  out
    ..write(r'\' * (backslashes * 2))
    ..write('"');
  return out.toString();
}

/// toNativeUtf16 stops at the first NUL; the environment block holds many.
Pointer<Uint16> _utf16(String text, Allocator allocator) {
  final units = text.codeUnits;
  final pointer = allocator<Uint16>(units.length + 1);
  pointer.asTypedList(units.length + 1)
    ..setAll(0, units)
    ..[units.length] = 0;
  return pointer;
}

const _createNewProcessGroup = 0x00000200;
const _createUnicodeEnvironment = 0x00000400;
const _createNoWindow = 0x08000000;

final class _StartupInfo extends Struct {
  @Uint32()
  external int cb;
  external Pointer<Utf16> lpReserved;
  external Pointer<Utf16> lpDesktop;
  external Pointer<Utf16> lpTitle;
  @Uint32()
  external int dwX;
  @Uint32()
  external int dwY;
  @Uint32()
  external int dwXSize;
  @Uint32()
  external int dwYSize;
  @Uint32()
  external int dwXCountChars;
  @Uint32()
  external int dwYCountChars;
  @Uint32()
  external int dwFillAttribute;
  @Uint32()
  external int dwFlags;
  @Uint16()
  external int wShowWindow;
  @Uint16()
  external int cbReserved2;
  external Pointer<Uint8> lpReserved2;
  external Pointer<Void> hStdInput;
  external Pointer<Void> hStdOutput;
  external Pointer<Void> hStdError;
}

final class _ProcessInformation extends Struct {
  external Pointer<Void> hProcess;
  external Pointer<Void> hThread;
  @Uint32()
  external int dwProcessId;
  @Uint32()
  external int dwThreadId;
}

final _kernel32 = DynamicLibrary.open('kernel32.dll');

final _createProcess = _kernel32
    .lookupFunction<
      Int32 Function(
        Pointer<Utf16>,
        Pointer<Utf16>,
        Pointer<Void>,
        Pointer<Void>,
        Int32,
        Uint32,
        Pointer<Void>,
        Pointer<Utf16>,
        Pointer<_StartupInfo>,
        Pointer<_ProcessInformation>,
      ),
      int Function(
        Pointer<Utf16>,
        Pointer<Utf16>,
        Pointer<Void>,
        Pointer<Void>,
        int,
        int,
        Pointer<Void>,
        Pointer<Utf16>,
        Pointer<_StartupInfo>,
        Pointer<_ProcessInformation>,
      )
    >('CreateProcessW');

final _closeHandle = _kernel32
    .lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'CloseHandle',
    );

final _getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>('GetLastError');
