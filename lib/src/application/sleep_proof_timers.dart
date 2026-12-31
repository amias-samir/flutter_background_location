import 'dart:async';

/// Timers of an app whose phone may sleep while a route records.
///
/// A Dart timer counts only the time the processor runs, so after a sleep it
/// fires as much later. [catchUp] runs what came due meanwhile; call it
/// whenever the phone reports something, which it does at least with every
/// check of its own clock.
final class SleepProofTimers {
  SleepProofTimers(this._clock);

  final DateTime Function() _clock;
  final Set<_SleepProofTimer> _active = <_SleepProofTimer>{};

  Timer start(Duration delay, void Function() callback) {
    final timer = _SleepProofTimer(
      this,
      _clock().add(delay),
      Zone.current.bindCallbackGuarded(callback),
    );
    timer._timer = Timer(delay, timer._fire);
    _active.add(timer);
    return timer;
  }

  void catchUp() {
    final now = _clock();
    for (final timer in List<_SleepProofTimer>.of(_active)) {
      if (timer.isActive && !timer._dueAt.isAfter(now)) timer._fire();
    }
  }

  void cancelAll() {
    for (final timer in List<_SleepProofTimer>.of(_active)) {
      timer.cancel();
    }
  }
}

final class _SleepProofTimer implements Timer {
  _SleepProofTimer(this._owner, this._dueAt, this._callback);

  final SleepProofTimers _owner;
  final DateTime _dueAt;
  final void Function() _callback;
  late final Timer _timer;

  void _fire() {
    cancel();
    _callback();
  }

  @override
  void cancel() {
    _timer.cancel();
    _owner._active.remove(this);
  }

  @override
  bool get isActive => _timer.isActive || _owner._active.contains(this);

  @override
  int get tick => _timer.tick;
}
