import 'dart:collection';
import 'dart:convert';

import 'package:open_tv/backend/epg_timezone.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/models/autostart_action.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/models/view_type.dart';

const defaultView = "defaultView";
const refreshOnStart = "refreshOnStart";
const showLivestreams = "showLivestreams";
const showMovies = "showMovies";
const showSeries = "showSeries";
const forceTvMode = "forceTVMode";
const lowLatencyProp = "streamCaching";
const fillLogosFromEpgProp = "fillLogosFromEpg";
const epgUrlProp = "epgUrl";
const bufferSecondsProp = "bufferSeconds";
const extendedArchiveProp = "extendedArchive";
// Marks that this install has already been moved onto the week EPG feed.
const epgWeekMigratedProp = "epgWeekMigrated";
const epgTimezoneProp = "epgTimezone";
const hiddenCategoriesProp = "hiddenCategories";
const categoryPinsProp = "categoryPins";
const inactivityMinutesProp = "inactivityMinutes";
const resumePlaybackProp = "resumePlayback";
const autoSwitchStreamProp = "autoSwitchStream";
const steadyModeProp = "steadyMode";
const autostartOnBootProp = "autostartOnBoot";
const autostartActionProp = "autostartAction";
const autostartCategoryIdProp = "autostartCategoryId";
const autostartChannelIdProp = "autostartChannelId";
const autostartChannelNameProp = "autostartChannelName";
const autostartCategoryNameProp = "autostartCategoryName";
const hotelModeProp = "hotelMode";
const hotelPinProp = "hotelPin";
const hideIdProp = "hideId";
const appLangProp = "appLang";

class SettingsService {
  static Future<Settings> getSettings() async {
    var settingsMap = await Sql.getSettings();
    var settings = Settings();
    var view = settingsMap[defaultView];
    var refresh = settingsMap[refreshOnStart];
    var live = settingsMap[showLivestreams];
    var movies = settingsMap[showMovies];
    var series = settingsMap[showSeries];
    var forceTV = settingsMap[forceTvMode];
    var lowLatency = settingsMap[lowLatencyProp];
    var fillLogos = settingsMap[fillLogosFromEpgProp];
    var epg = settingsMap[epgUrlProp];
    var buffer = settingsMap[bufferSecondsProp];
    var extArchive = settingsMap[extendedArchiveProp];
    var tz = settingsMap[epgTimezoneProp];
    var hidden = settingsMap[hiddenCategoriesProp];
    var pins = settingsMap[categoryPinsProp];
    var inactivity = settingsMap[inactivityMinutesProp];
    if (view != null) {
      settings.defaultView = ViewType.values[int.parse(view)];
    }
    if (refresh != null) {
      settings.refreshOnStart = int.parse(refresh) == 1;
    }
    if (live != null) {
      settings.showLivestreams = int.parse(live) == 1;
    }
    if (movies != null) {
      settings.showMovies = int.parse(movies) == 1;
    }
    if (series != null) {
      settings.showSeries = int.parse(series) == 1;
    }
    if (forceTV != null) {
      settings.forceTVMode = int.parse(forceTV) == 1;
    }
    if (lowLatency != null) {
      settings.lowLatency = int.parse(lowLatency) == 1;
    }
    if (fillLogos != null) {
      settings.fillLogosFromEpg = int.parse(fillLogos) == 1;
    }
    if (epg != null) {
      settings.epgUrl = epg;
    }
    if (buffer != null) {
      settings.bufferSeconds = int.parse(buffer);
    }
    if (extArchive != null) {
      settings.extendedArchive = int.parse(extArchive) == 1;
    }
    // One-time move onto the week feed. Until now "extended archive" pointed at
    // a public feed with no past, so it shipped off and turned on made history
    // *shorter*; every install that predates this build is switched on once and
    // marked, so a later manual switch-off stays put.
    if (settingsMap[epgWeekMigratedProp] == null) {
      settings.extendedArchive = true;
      await Sql.setSetting(extendedArchiveProp, '1');
      await Sql.setSetting(epgWeekMigratedProp, '1');
    }
    settings.epgTimezone = epgTimezoneFromName(tz);
    // Publish it so epgLocal() — called from widgets that never see Settings —
    // formats in the chosen zone.
    epgTimezone = settings.epgTimezone;
    if (hidden != null && hidden.isNotEmpty) {
      try {
        settings.hiddenCategories =
            (jsonDecode(hidden) as List).map((e) => e as String).toSet();
      } catch (_) {}
    }
    if (pins != null && pins.isNotEmpty) {
      try {
        settings.categoryPins = (jsonDecode(pins) as Map)
            .map((k, v) => MapEntry(k as String, v as String));
      } catch (_) {}
    }
    if (inactivity != null) {
      settings.inactivityMinutes = int.parse(inactivity);
    }
    settings.autoSwitchStream = settingsMap[autoSwitchStreamProp] == "1";
    settings.steadyMode = settingsMap[steadyModeProp] == "1";
    var resume = settingsMap[resumePlaybackProp];
    if (resume != null) {
      settings.resumePlayback = int.parse(resume) == 1;
    }
    var autoBoot = settingsMap[autostartOnBootProp];
    if (autoBoot != null) {
      settings.autostartOnBoot = int.parse(autoBoot) == 1;
    }
    var autoAction = settingsMap[autostartActionProp];
    if (autoAction != null) {
      final i = int.tryParse(autoAction) ?? 0;
      if (i >= 0 && i < AutostartAction.values.length) {
        settings.autostartAction = AutostartAction.values[i];
      }
    }
    settings.autostartCategoryId =
        int.tryParse(settingsMap[autostartCategoryIdProp] ?? '');
    settings.autostartChannelId =
        int.tryParse(settingsMap[autostartChannelIdProp] ?? '');
    final cn = settingsMap[autostartChannelNameProp];
    if (cn != null && cn.isNotEmpty) settings.autostartChannelName = cn;
    final gn = settingsMap[autostartCategoryNameProp];
    if (gn != null && gn.isNotEmpty) settings.autostartCategoryName = gn;
    var hotel = settingsMap[hotelModeProp];
    if (hotel != null) {
      settings.hotelMode = int.parse(hotel) == 1;
    }
    final hpin = settingsMap[hotelPinProp];
    if (hpin != null && hpin.isNotEmpty) settings.hotelPin = hpin;
    final lang = settingsMap[appLangProp];
    if (lang != null && lang.isNotEmpty) settings.appLang = lang;
    var hideId = settingsMap[hideIdProp];
    if (hideId != null) {
      settings.hideId = int.parse(hideId) == 1;
    }
    return settings;
  }

  // Toggles hotel mode and stores its PIN without rewriting every other
  // setting (used from the lean hotel shell where no full Settings is loaded).
  static Future<void> setHotelMode(bool enabled, String? pin) async {
    await Sql.setSetting(hotelModeProp, enabled ? '1' : '0');
    await Sql.setSetting(hotelPinProp, pin ?? '');
  }

  static Future<void> updateSettings(Settings settings) async {
    HashMap<String, String> settingsMap = HashMap();
    settingsMap[defaultView] = settings.defaultView.index.toString();
    settingsMap[refreshOnStart] = (settings.refreshOnStart ? 1 : 0).toString();
    settingsMap[showLivestreams] = (settings.showLivestreams ? 1 : 0)
        .toString();
    settingsMap[showMovies] = (settings.showMovies ? 1 : 0).toString();
    settingsMap[showSeries] = (settings.showSeries ? 1 : 0).toString();
    settingsMap[forceTvMode] = (settings.forceTVMode ? 1 : 0).toString();
    settingsMap[lowLatencyProp] = (settings.lowLatency ? 1 : 0).toString();
    settingsMap[fillLogosFromEpgProp] = (settings.fillLogosFromEpg ? 1 : 0)
        .toString();
    settingsMap[epgUrlProp] = settings.epgUrl;
    settingsMap[bufferSecondsProp] = settings.bufferSeconds.toString();
    settingsMap[extendedArchiveProp] = (settings.extendedArchive ? 1 : 0)
        .toString();
    settingsMap[epgTimezoneProp] = epgTimezoneName(settings.epgTimezone);
    // Apply immediately: the guide and the player format through the global.
    epgTimezone = settings.epgTimezone;
    settingsMap[hiddenCategoriesProp] =
        jsonEncode(settings.hiddenCategories.toList());
    settingsMap[categoryPinsProp] = jsonEncode(settings.categoryPins);
    settingsMap[inactivityMinutesProp] = settings.inactivityMinutes.toString();
    settingsMap[autoSwitchStreamProp] = settings.autoSwitchStream ? "1" : "0";
    settingsMap[steadyModeProp] = settings.steadyMode ? "1" : "0";
    settingsMap[resumePlaybackProp] = (settings.resumePlayback ? 1 : 0)
        .toString();
    settingsMap[autostartOnBootProp] = (settings.autostartOnBoot ? 1 : 0)
        .toString();
    settingsMap[autostartActionProp] = settings.autostartAction.index
        .toString();
    settingsMap[autostartCategoryIdProp] =
        settings.autostartCategoryId?.toString() ?? '';
    settingsMap[autostartChannelIdProp] =
        settings.autostartChannelId?.toString() ?? '';
    settingsMap[autostartChannelNameProp] = settings.autostartChannelName ?? '';
    settingsMap[autostartCategoryNameProp] =
        settings.autostartCategoryName ?? '';
    settingsMap[hotelModeProp] = (settings.hotelMode ? 1 : 0).toString();
    settingsMap[hotelPinProp] = settings.hotelPin ?? '';
    settingsMap[hideIdProp] = (settings.hideId ? 1 : 0).toString();
    settingsMap[appLangProp] = settings.appLang;
    await Sql.updateSettings(settingsMap);
  }
}
