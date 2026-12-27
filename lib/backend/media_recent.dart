import 'dart:convert';

import 'package:open_tv/backend/intro.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/sql.dart';

/// A film or a season the viewer has watched, and the episode they were at.
class RecentItem {
  final PortalItem item;

  /// When, in seconds since 1970.
  final int at;
  final int? episode;
  final String episodeTitle;
  final Intro? intro;

  const RecentItem(
    this.item, {
    required this.at,
    this.episode,
    this.episodeTitle = '',
    this.intro,
  });

  Map<String, Object?> toJson() => {
    ...item.toJson(),
    'seen_at': at,
    'episode': ?episode,
    if (episodeTitle.isNotEmpty) 'episode_title': episodeTitle,
    'intro': ?intro?.toJson(),
  };

  static RecentItem? fromJson(Object? json) {
    final item = PortalItem.fromJson(json);
    if (item == null || json is! Map) return null;
    final at = json['seen_at'], episode = json['episode'];
    return RecentItem(
      item,
      at: at is int ? at : epochNow(), // written before days were kept
      episode: episode is int ? episode : null,
      episodeTitle: '${json['episode_title'] ?? ''}',
      intro: Intro.fromJson(json['intro']),
    );
  }
}

/// Films and seasons watched last, newest first. Kept on the device: the
/// provider's library remembers nothing about the viewer.
class MediaRecent {
  static const _settingKey = 'mediaRecent';
  static const _most = 40;

  static Future<List<RecentItem>> load() async {
    try {
      return _kept(await Sql.getSetting(_settingKey));
    } catch (_) {
      return const [];
    }
  }

  static List<RecentItem> _kept(String? text) {
    if (text == null) return const [];
    final oldest = epochNow() - Sql.historyDays * 24 * 3600;
    try {
      return [
        for (final r in parse(text))
          if (r.at >= oldest) r,
      ];
    } catch (_) {
      return const []; // unreadable: as if nothing had been watched yet
    }
  }

  static List<RecentItem> parse(String text) => [
    for (final i in jsonDecode(text) as List) ?RecentItem.fromJson(i),
  ];

  static List<RecentItem> withNewest(List<RecentItem> list, RecentItem item) =>
      [
        item,
        for (final i in list)
          if (i.item.id != item.item.id) i,
      ].take(_most).toList();

  /// [item] is being watched; of a season, the [episode] called [title].
  static Future<void> opened(
    PortalItem item, {
    int? episode,
    String title = '',
  }) => _change((list) {
    final before = list.where((r) => r.item.id == item.id).firstOrNull;
    return withNewest(
      list,
      RecentItem(
        item,
        at: epochNow(),
        episode: episode,
        episodeTitle: title,
        intro: before?.intro,
      ),
    );
  });

  /// Where the titles of a season are; null = not known any more.
  static Future<void> intro(int season, Intro? intro) => _change(
    (list) => [
      for (final r in list)
        r.item.id != season
            ? r
            : RecentItem(
                r.item,
                at: r.at,
                episode: r.episode,
                episodeTitle: r.episodeTitle,
                intro: intro,
              ),
    ],
  );

  static Future<void> _change(
    List<RecentItem> Function(List<RecentItem>) f,
  ) async {
    try {
      await Sql.changeSetting(
        _settingKey,
        (text) => jsonEncode([for (final r in f(_kept(text))) r.toJson()]),
      );
    } catch (_) {}
  }
}
