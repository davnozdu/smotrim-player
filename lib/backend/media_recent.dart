import 'dart:convert';

import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/sql.dart';

/// Films and seasons watched last, newest first. Kept on the device: the
/// provider's library remembers nothing about the viewer.
class MediaRecent {
  static const _settingKey = 'mediaRecent';
  static const _most = 40;

  static Future<List<PortalItem>> load() async {
    try {
      final text = await Sql.getSetting(_settingKey);
      return text == null ? const [] : parse(text);
    } catch (_) {
      return const []; // unreadable: as if nothing had been watched yet
    }
  }

  static List<PortalItem> parse(String text) => [
    for (final i in jsonDecode(text) as List) ?PortalItem.fromJson(i),
  ];

  static List<PortalItem> withNewest(
    List<PortalItem> list,
    PortalItem item,
  ) => [
    item,
    for (final i in list)
      if (i.id != item.id) i,
  ].take(_most).toList();

  static Future<void> add(PortalItem item) async {
    try {
      final list = withNewest(await load(), item);
      await Sql.setSetting(
        _settingKey,
        jsonEncode([for (final i in list) i.toJson()]),
      );
    } catch (_) {}
  }
}
