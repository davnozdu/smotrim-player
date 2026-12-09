import 'dart:ui' show Locale;

import 'package:flutter/foundation.dart';

/// Interface language the user picked: 'system' (follow Android) or 'ru'/'uk'/'en'.
///
/// A global notifier, because the language has to be applied at the very top of
/// the tree (`MaterialApp.locale`) and changed from deep inside the settings
/// screen without restarting the app.
final ValueNotifier<String> appLang = ValueNotifier<String>('system');

/// Turns a stored value into the locale for [MaterialApp] (null = follow device).
Locale? localeFor(String lang) {
  switch (lang) {
    case 'ru':
      return const Locale('ru');
    case 'uk':
      return const Locale('uk');
    case 'en':
      return const Locale('en');
    default:
      return null;
  }
}
