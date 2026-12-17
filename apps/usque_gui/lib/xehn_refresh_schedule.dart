/// Times refer to the current account and are supplied by the controller.
class XehnRefreshSchedule {
  DateTime? lastSuccess;
  DateTime? retryAt;
  int failures = 0;

  bool due(DateTime now, {required bool connected, required bool early}) {
    if (retryAt case final retry?) return !now.isBefore(retry);
    final last = lastSuccess;
    return early ||
        last == null ||
        now.isBefore(last) ||
        now.difference(last) >= Duration(minutes: connected ? 10 : 15);
  }

  /// True only for the first failure in a series.
  bool failed(DateTime now) {
    const delays = [2, 4, 8, 15];
    retryAt = now.add(Duration(minutes: delays[failures.clamp(0, 3).toInt()]));
    failures++;
    return failures == 1;
  }

  void succeeded(DateTime now) {
    failures = 0;
    retryAt = null;
    lastSuccess = now;
  }
}
