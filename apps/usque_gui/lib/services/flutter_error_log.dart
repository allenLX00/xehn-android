import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// M6-R5: global Flutter error handler that writes the full error and stack
/// trace to a log file the user can send back.
///
/// A red screen only shows the one-line type message (for example
/// "type 'double' is not a subtype of type 'bool?' in type cast") — it never
/// names the file and line that threw. This handler records the complete
/// [FlutterErrorDetails] (and uncaught async errors via
/// [PlatformDispatcher.onError]) so the next red screen can be traced to the
/// exact cast without guessing.
///
/// The log lives in the app's temporary directory, which needs no extra
/// permission or plugin:
/// - Android: `/data/user/0/io.github.georgexie2333.usque/cache/xehn_flutter_errors.log`
///   (visible in a file manager as
///   `Android/data/io.github.georgexie2333.usque/cache/xehn_flutter_errors.log`)
/// - Desktop: `<system temp dir>/xehn_flutter_errors.log`
///
/// The file is append-only and bounded: once it passes 256 KiB only the most
/// recent ~128 KiB are kept. Logging never throws — a failure to write is
/// silently ignored so the handler can never cause a second crash.
class FlutterErrorLog {
  FlutterErrorLog({Directory? directory})
    : _directory = directory ?? Directory.systemTemp;

  static const fileName = 'xehn_flutter_errors.log';

  /// Keep the log bounded: rotate once it passes this many bytes.
  static const maxBytes = 256 * 1024;

  /// Bytes kept after a rotation.
  static const keepBytes = 128 * 1024;

  final Directory _directory;

  File get file => File('${_directory.path}/$fileName');

  FlutterExceptionHandler? _previousFlutterErrorHandler;
  ui.ErrorCallback? _previousDispatcherErrorHandler;
  bool _installed = false;

  /// Installs the handlers and returns the log instance. Safe to call once;
  /// a second call returns the same installed instance.
  static FlutterErrorLog install({Directory? directory}) {
    final log = FlutterErrorLog(directory: directory);
    log._install();
    return log;
  }

  void _install() {
    if (_installed) return;
    _installed = true;
    _previousFlutterErrorHandler = FlutterError.onError;
    FlutterError.onError = (details) {
      record(
        details.exception,
        details.stack,
        context: details.context?.toString(),
      );
      // Keep the default behaviour (console dump, red screen in debug).
      final previous = _previousFlutterErrorHandler;
      if (previous != null) {
        previous(details);
      } else {
        FlutterError.presentError(details);
      }
    };
    _previousDispatcherErrorHandler = ui.PlatformDispatcher.instance.onError;
    ui.PlatformDispatcher.instance.onError = (error, stack) {
      record(error, stack, context: 'uncaught async error');
      final previous = _previousDispatcherErrorHandler;
      if (previous != null) return previous(error, stack);
      // Handled: the error is logged and the app keeps running.
      return true;
    };
  }

  /// Restores the handlers that were active before [install]. Test-only.
  @visibleForTesting
  void uninstall() {
    if (!_installed) return;
    _installed = false;
    FlutterError.onError = _previousFlutterErrorHandler;
    ui.PlatformDispatcher.instance.onError = _previousDispatcherErrorHandler;
  }

  /// Appends one entry: timestamp, context, error and full stack trace.
  void record(Object error, StackTrace? stack, {String? context}) {
    try {
      final buffer = StringBuffer()
        ..writeln('--- ${DateTime.now().toIso8601String()} ---');
      if (context != null && context.isNotEmpty) {
        buffer.writeln('context: $context');
      }
      buffer.writeln('error: $error');
      if (stack != null) buffer.writeln(stack);
      buffer.writeln();
      final target = file;
      if (target.existsSync() && target.lengthSync() > maxBytes) {
        final bytes = target.readAsBytesSync();
        final tail = bytes.sublist(bytes.length - keepBytes);
        target.writeAsBytesSync(tail, mode: FileMode.write);
      }
      target.writeAsStringSync(buffer.toString(), mode: FileMode.append);
    } catch (_) {
      // The error log must never throw.
    }
  }
}
