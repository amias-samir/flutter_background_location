import 'dart:async';

/// Keeps exports and erasing apart. A file that is still being written while
/// its route is erased would stay behind, and nobody would know of it.
/// Internal.
final class RunningExports {
  RunningExports({this.limit = const Duration(seconds: 30)});

  final Set<RunningExport> _running = <RunningExport>{};
  Future<void>? _erasing;

  /// Longer than any export takes. One that hangs must not keep somebody from
  /// erasing their routes.
  final Duration limit;

  /// Begins an export once nothing is being erased. Whoever calls it ends it.
  Future<RunningExport> begin() async {
    while (_erasing != null) {
      await _erasing;
    }
    final export = RunningExport._();
    _running.add(export);
    unawaited(export._ended.future.then((_) => _running.remove(export)));
    return export;
  }

  Future<T> run<T>(Future<T> Function() write) async {
    final export = await begin();
    try {
      return await write();
    } finally {
      export.end();
    }
  }

  /// Runs [erase] while no export runs. It hears whether they all ended in
  /// time.
  Future<T> without<T>(Future<T> Function(bool allEnded) erase) async {
    while (_erasing != null) {
      await _erasing;
    }
    final over = Completer<void>();
    _erasing = over.future;
    try {
      for (final export in _running) {
        unawaited(export.cancel?.call().catchError((Object _) {}));
      }
      if (_running.isNotEmpty) {
        await Future.wait(<Future<void>>[
          for (final export in _running) export._ended.future,
        ]).timeout(limit, onTimeout: () => const <void>[]);
      }
      return await erase(_running.isEmpty);
    } finally {
      _erasing = null;
      over.complete();
    }
  }
}

final class RunningExport {
  RunningExport._();

  final Completer<void> _ended = Completer<void>();

  /// Stops it early, if that is possible.
  Future<void> Function()? cancel;

  void end() {
    if (!_ended.isCompleted) _ended.complete();
  }
}
