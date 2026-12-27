import 'package:open_tv/backend/sql.dart';

/// Whether this is one of our subscribers. Every device makes up an ID and a
/// PIN for itself, so having those means nothing; a subscriber is whose ID and
/// PIN our server has confirmed by returning the playlist. Once is enough, and
/// for good: whether the subscription still runs is not for the player to judge.
class Subscriber {
  static const _domain = 'smotrim.cz';

  static bool _ours(String? url) {
    final host = Uri.tryParse(url ?? '')?.host.toLowerCase() ?? '';
    return host == _domain || host.endsWith('.$_domain');
  }

  /// Known without the network. In doubt yes: a paying customer must never be
  /// taken for a stranger.
  static Future<bool> isOne() async {
    try {
      if (await Sql.getSetting(_confirmed) != null) return true;
      // Logged in with a version that didn't write it down.
      return (await Sql.getSources()).any((s) => _ours(s.url));
    } catch (_) {
      return true;
    }
  }

  static const _confirmed = 'subscriberConfirmed';

  static Future<void> confirmed() async {
    try {
      await Sql.setSetting(_confirmed, '1');
    } catch (_) {}
  }

  static const _offerAfter = 'offerAfter';
  static const _pause = Duration(days: 3);

  /// Our service is offered to those who watch other playlists and never logged
  /// in with ours. Not on the first start, before anything was entered: there
  /// the login offers it. And not for three days after [remindLater].
  static Future<bool> seesOffers() async {
    try {
      if ((await Sql.getSources()).isEmpty || await isOne()) return false;
      final after = int.tryParse(await Sql.getSetting(_offerAfter) ?? '') ?? 0;
      return epochNow() >= after;
    } catch (_) {
      return false;
    }
  }

  static Future<void> remindLater() async {
    try {
      final after = epochNow() + _pause.inSeconds;
      await Sql.setSetting(_offerAfter, '$after');
    } catch (_) {}
  }
}
