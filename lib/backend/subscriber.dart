import 'package:open_tv/backend/sql.dart';

/// Whether this is one of our subscribers. Every device makes up an ID and a
/// PIN for itself, so having those means nothing; a subscriber is who logged in
/// with them and got the playlist from our server.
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
      return (await Sql.getSources()).any((s) => _ours(s.url));
    } catch (_) {
      return true;
    }
  }

  static const _offerAfter = 'offerAfter';
  static const _pause = Duration(days: 3);

  /// Our service is offered to those who watch only other playlists. Not on the
  /// first start, before anything was entered: there the login offers it. And
  /// not for three days after [remindLater].
  static Future<bool> seesOffers() async {
    try {
      final sources = await Sql.getSources();
      if (sources.isEmpty || sources.any((s) => _ours(s.url))) return false;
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
