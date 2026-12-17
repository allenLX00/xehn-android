import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/services/flutter_error_log.dart';

/// M6-R5: the global Flutter error handler writes the full error and stack
/// trace to `xehn_flutter_errors.log` so a future red screen names the
/// exact file and line instead of only the one-line type message.
void main() {
  late Directory tempDir;
  late FlutterErrorLog log;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('m6r5_error_log_');
    log = FlutterErrorLog.install(directory: tempDir);
    addTearDown(log.uninstall);
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
  });

  test('FlutterError.onError records the error and full stack trace', () {
    // The exact device error: a JSON number where a bool was expected.
    Object? deviceError;
    try {
      final Object value = 1.0;
      value as bool?;
    } catch (e) {
      deviceError = e;
    }
    expect(deviceError, isNotNull);
    expect(
      '$deviceError',
      contains("type 'double' is not a subtype of type 'bool?'"),
    );
    final stack = StackTrace.fromString(
      '#0 EngineSnapshot.fromMap (package:usque/models/app_models.dart:2682:42)',
    );
    final details = FlutterErrorDetails(
      exception: deviceError!,
      stack: stack,
      context: ErrorDescription('during home build'),
    );
    FlutterError.onError!(details);
    final content = log.file.readAsStringSync();
    expect(content, contains("type 'double' is not a subtype of type 'bool?'"));
    expect(content, contains('app_models.dart:2682:42'));
    expect(content, contains('during home build'));
    expect(log.file.path, endsWith(FlutterErrorLog.fileName));
  });

  test('uncaught async errors are recorded via PlatformDispatcher', () {
    final handler = ui.PlatformDispatcher.instance.onError;
    expect(handler, isNotNull);
    final stack = StackTrace.fromString(
      '#0 _refreshSnapshotOnce (package:usque/state/app_controller.dart:1920:7)',
    );
    final handled = handler!(StateError('snapshot parse failed'), stack);
    expect(handled, isTrue);
    final content = log.file.readAsStringSync();
    expect(content, contains('snapshot parse failed'));
    expect(content, contains('app_controller.dart:1920:7'));
    expect(content, contains('uncaught async error'));
  });

  test('the previous FlutterError handler still runs', () {
    var previousCalled = false;
    // Reinstall with a known previous handler: uninstall first, set the
    // probe as the current handler, then install again.
    log.uninstall();
    final probe = FlutterError.onError;
    FlutterError.onError = (details) {
      previousCalled = true;
      probe?.call(details);
    };
    log = FlutterErrorLog.install(directory: tempDir);
    FlutterError.onError!(FlutterErrorDetails(exception: Exception('probe')));
    expect(previousCalled, isTrue);
  });

  test('the log rotates once it passes the size cap', () {
    final filler = 'x' * (FlutterErrorLog.maxBytes + 1024);
    log.file.writeAsStringSync(filler);
    log.record(Exception('after rotation'), StackTrace.empty);
    final content = log.file.readAsStringSync();
    expect(content, contains('after rotation'));
    expect(log.file.lengthSync(), lessThan(FlutterErrorLog.maxBytes));
    expect(log.file.lengthSync(), greaterThan(FlutterErrorLog.keepBytes));
  });

  test('recording never throws when the directory is unusable', () {
    final broken = FlutterErrorLog(
      directory: Directory('/nonexistent/m6r5/probe'),
    );
    expect(
      () => broken.record(Exception('no crash'), StackTrace.empty),
      returnsNormally,
    );
  });
}
