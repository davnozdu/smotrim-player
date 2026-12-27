import 'dart:math';

import 'package:open_tv/backend/sql.dart';

/// Slows down whoever tries one PIN after another on this device. The real lock
/// is on our server, which holds whatever is used to ask it; this one keeps a
/// household from ever getting that far.
class LoginLock {
  static const _fails = 'loginFails';
  static const _until = 'loginLockedUntil'; // seconds since 1970
  static const _free = 4;
  static const _waits = [
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 15),
    Duration(hours: 1),
  ];

  /// How long to wait before the next try; null when it may be made now.
  static Future<Duration?> left() async {
    final until = int.tryParse(await Sql.getSetting(_until) ?? '') ?? 0;
    final seconds = until - epochNow();
    if (seconds <= 0) return null;
    if (seconds <= _waits.last.inSeconds) return Duration(seconds: seconds);
    // The clock was set back: the longest wait from now on, not years.
    return _lock(_waits.last);
  }

  /// Our server knows no such ID and PIN. How long to wait now, if at all.
  static Future<Duration?> wrong() async {
    final fails = 1 + (int.tryParse(await Sql.getSetting(_fails) ?? '') ?? 0);
    await Sql.setSetting(_fails, '$fails');
    if (fails <= _free) return null;
    return _lock(_waits[min(fails - _free, _waits.length) - 1]);
  }

  static Future<void> right() async {
    await Sql.setSetting(_fails, null);
    await Sql.setSetting(_until, null);
  }

  static Future<Duration> _lock(Duration wait) async {
    await Sql.setSetting(_until, '${epochNow() + wait.inSeconds}');
    return wait;
  }
}
