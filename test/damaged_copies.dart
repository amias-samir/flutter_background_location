import 'dart:io';

/// Where the phone keeps the copy from [number] copies before the newest
/// damaged one of the route database at [path].
String olderDamagedCopy(String path, int number) =>
    '$path.damaged-older${number == 1 ? '' : '-$number'}';

/// Makes room for the next damaged copy as the phone does (`keepOlder` in
/// Kotlin, `keep` in Swift): the copies before it move on, up to the first
/// place that is free or holds a copy whose routes were all read.
void keepOlderDamagedCopies(String path) {
  if (!File('$path.damaged').existsSync()) return;
  void move(String from, String to) {
    for (final suffix in const <String>['.unread', '-wal', '-journal', '']) {
      final old = File('$to$suffix');
      if (old.existsSync()) old.deleteSync();
      final file = File('$from$suffix');
      if (file.existsSync()) file.renameSync(old.path);
    }
  }

  bool isWaiting(int number) {
    final copy = olderDamagedCopy(path, number);
    return File(copy).existsSync() && File('$copy.unread').existsSync();
  }

  var free = 1;
  while (isWaiting(free)) {
    free += 1;
  }
  for (var number = free; number > 1; number -= 1) {
    final copy = olderDamagedCopy(path, number - 1);
    if (File(copy).existsSync()) move(copy, olderDamagedCopy(path, number));
  }
  move('$path.damaged', olderDamagedCopy(path, 1));
}
