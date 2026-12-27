import 'package:open_tv/backend/portal_sync.dart';
import 'package:open_tv/backend/sql.dart';

enum Subscription {
  /// No playlist at all yet: the first start.
  unknown,

  /// Watches only somebody else's playlist.
  none,
  active,

  /// Was one of ours, but our server says no, or hasn't been heard for long.
  lapsed,
}

/// Whether this is one of our subscribers. Every device makes up an ID and a
/// PIN for itself, so having those means nothing: a subscriber logged in with
/// them and got the playlist from our server.
///
/// Having logged in once is not enough either. Our server gives out a pass for
/// [_passFor], renewed whenever it is asked (see [PortalSync]): at every start
/// and every few hours. When it says no the pass is gone at once. When it
/// cannot be reached the pass simply runs on: neither a dead line nor a dead
/// server may take anything from somebody who has paid.
class Subscriber {
  static const _pass = 'subscriberPass'; // valid until, seconds since 1970
  static const _passFor = Duration(days: 30);
  static const _offerAfter = 'offerAfter';
  static const _pause = Duration(days: 3);

  /// Known without the network. In doubt a subscriber: a paying customer must
  /// never be taken for a stranger.
  static Future<Subscription> status() async {
    try {
      final sources = await Sql.getSources();
      if (sources.isEmpty) return Subscription.unknown;
      if (!sources.any((s) => PortalSync.isOurs(s.url))) {
        return Subscription.none;
      }
      final until = int.tryParse(await Sql.getSetting(_pass) ?? '');
      if (until == null) {
        // Logged in with a version that knew no passes.
        await confirmed();
        return Subscription.active;
      }
      return epochNow() < until ? Subscription.active : Subscription.lapsed;
    } catch (_) {
      return Subscription.active;
    }
  }

  /// Our server knows this subscriber.
  static Future<void> confirmed() => _until(epochNow() + _passFor.inSeconds);

  /// Our server does not, or not any more.
  static Future<void> refused() => _until(0);

  static Future<void> _until(int second) async {
    try {
      await Sql.setSetting(_pass, '$second');
    } catch (_) {}
  }

  /// Our service is offered to those without a subscription. Not on the first
  /// start, before anything was entered: there the login offers it. And not for
  /// three days after [remindLater].
  static Future<bool> seesOffers() async {
    switch (await status()) {
      case Subscription.unknown || Subscription.active:
        return false;
      case Subscription.none || Subscription.lapsed:
        try {
          final after = await Sql.getSetting(_offerAfter);
          return epochNow() >= (int.tryParse(after ?? '') ?? 0);
        } catch (_) {
          return false;
        }
    }
  }

  static Future<void> remindLater() async {
    try {
      final after = epochNow() + _pause.inSeconds;
      await Sql.setSetting(_offerAfter, '$after');
    } catch (_) {}
  }
}
