import 'package:open_tv/backend/epg_timezone.dart';
import 'package:open_tv/models/autostart_action.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/view_type.dart';

class Settings {
  ViewType defaultView;
  bool refreshOnStart;
  bool showLivestreams;
  bool lowLatency;
  bool showMovies;
  bool showSeries;
  bool forceTVMode;
  bool fillLogosFromEpg;
  String epgUrl;
  int bufferSeconds;
  bool extendedArchive;
  // Timezone the programme guide and archive times are shown in. Auto follows
  // the device (including its summer/winter switch); the fixed options exist
  // for boxes shipped with the wrong region.
  EpgTimezone epgTimezone;
  // Categories the user chose to hide (by group name).
  Set<String> hiddenCategories;
  // Parental control: group name -> 4-digit PIN.
  Map<String, String> categoryPins;
  // Ask "Still watching?" after this many minutes of remote inactivity.
  // 0 = never (disabled).
  int inactivityMinutes;
  // When a channel hangs, go to another stream of it without asking.
  bool autoSwitchStream;
  // Keep a reserve of the live stream for a bad line (see StreamKeeper).
  bool steadyMode;
  // Resume the last channel if the box was turned off while watching it.
  bool resumePlayback;
  // Launch the app automatically after the device boots.
  bool autostartOnBoot;
  // What to play when launched from boot.
  AutostartAction autostartAction;
  int? autostartCategoryId;
  int? autostartChannelId;
  String? autostartChannelName; // shown in settings
  String? autostartCategoryName; // shown in settings
  // Hotel/kiosk mode: hides Settings and any management actions, leaving only
  // channels, guide, favorites and history. Protected by an 8-digit PIN.
  bool hotelMode;
  String? hotelPin;
  // Hide the subscriber ID shown in the corner of the home screen.
  bool hideId;
  // Interface language: 'system' follows the device, otherwise 'ru'/'uk'/'en'.
  // Boxes are often shipped with the wrong Android locale, and then the whole
  // UI (not just the guide) comes out in a language the client cannot read.
  String appLang;
  Settings({
    this.defaultView = ViewType.all,
    this.refreshOnStart = false,
    this.showLivestreams = true,
    this.lowLatency = false,
    this.showMovies = true,
    this.showSeries = true,
    this.forceTVMode = false,
    this.fillLogosFromEpg = true,
    this.epgUrl = 'http://epg.one/epg.xml',
    this.bufferSeconds = 0, // 0 = Auto (adaptive buffer)
    // true = the full week feed (7-day archive list, slower first open),
    // false = the same-day feed (fast, ~1 day of history).
    this.extendedArchive = true,
    this.epgTimezone = EpgTimezone.auto,
    Set<String>? hiddenCategories,
    Map<String, String>? categoryPins,
    this.inactivityMinutes = 180, // default: 3 hours
    this.autoSwitchStream = false,
    this.steadyMode = false,
    this.resumePlayback = true,
    this.autostartOnBoot = false,
    this.autostartAction = AutostartAction.menu,
    this.autostartCategoryId,
    this.autostartChannelId,
    this.autostartChannelName,
    this.autostartCategoryName,
    this.hotelMode = false,
    this.hotelPin,
    this.hideId = false,
    this.appLang = 'system',
  })  : hiddenCategories = hiddenCategories ?? <String>{},
        categoryPins = categoryPins ?? <String, String>{};

  List<MediaType> getMediaTypes() {
    return [
      if (showLivestreams) MediaType.livestream,
      if (showMovies) MediaType.movie,
      if (showSeries) MediaType.serie,
    ];
  }

  bool isHidden(String? group) =>
      group != null && hiddenCategories.contains(group);

  bool hasPin(String? group) =>
      group != null && (categoryPins[group]?.isNotEmpty ?? false);
}
