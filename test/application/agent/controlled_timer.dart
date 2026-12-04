import 'dart:async';

/// Captures one matching timer and leaves every other clock on its original zone.
ZoneSpecification controlFirstTimerWhere(
  bool Function(Duration) matches,
  void Function(void Function() fire) capture,
) {
  var captured = false;
  return ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
    if (captured || !matches(duration)) {
      return parent.createTimer(zone, duration, callback);
    }
    captured = true;
    final timer = _ControlledTimer(callback);
    capture(timer.fire);
    return timer;
  });
}

final class _ControlledTimer implements Timer {
  _ControlledTimer(this.callback);
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int tick = 0;
  void fire() {
    if (!isActive) return;
    isActive = false;
    tick = 1;
    callback();
  }

  @override
  void cancel() => isActive = false;
}
