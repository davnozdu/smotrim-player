import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/epg.dart';

// The guide from the server to the screen: what is kept, what survives a bad
// line, and how often the 40 MB are really downloaded.

final _now = DateTime.now().toUtc();

String _stamp(DateTime t) =>
    '${t.toIso8601String().replaceAll(RegExp(r'[-:T]'), '').substring(0, 14)}'
    ' +0000';

String _show(String channel, int hoursFromNow, String title) =>
    '<programme start="${_stamp(_now.add(Duration(hours: hoursFromNow)))}" '
    'stop="${_stamp(_now.add(Duration(hours: hoursFromNow + 1)))}" '
    'channel="$channel">\n<title lang="ru">$title</title>\n</programme>\n';

String _feed(String shows) =>
    '<?xml version="1.0" encoding="utf-8"?>\n<tv>\n'
    '<channel id="1">\n<display-name lang="ru">Первый канал</display-name>\n'
    '</channel>\n'
    '<channel id="2">\n<display-name lang="ru">НТВ</display-name>\n</channel>\n'
    '<channel id="3">\n<display-name lang="ru">Чужой</display-name>\n'
    '</channel>\n$shows</tv>\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // a real server on this machine
  late HttpServer server;
  late Directory dir;
  late List<int> body;
  late Future<void> Function(HttpResponse) answer;
  var requests = 0;
  String url([String path = 'epg.xml']) =>
      'http://127.0.0.1:${server.port}/$path';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('epg_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    requests = 0;
    answer = (r) async {
      r.add(body);
      await r.close();
    };
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((r) async {
      if (r.method == 'GET') requests++;
      r.response.headers.date = DateTime.now();
      await answer(r.response);
    });
    forgetEpgForTest();
    setEpgScopeForTest({'Первый канал': 7, 'НТВ HD': 0});
  });
  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  List<String> titles(Map<String, List<EpgProgram>> g, String channel) => [
    for (final p in epgProgramsFor(g, channel)) p.title,
  ];

  test('a week back with an archive, today without one', () async {
    body = utf8.encode(
      _feed([
        for (final id in ['1', '2', '3'])
          for (final h in [-300, -150, -30, -7, 0, 30, 60]) _show(id, h, '$h'),
      ].join()),
    );
    final g = await fetchAllPrograms(url());
    expect(titles(g, 'Первый канал'), ['-150', '-30', '-7', '0', '30']);
    expect(titles(g, 'НТВ HD'), ['-7', '0', '30']);
    expect(titles(g, 'Чужой'), isEmpty);
  });

  test('titles are readable, one broken letter costs nothing', () async {
    final shows =
        _show('1', 0, 'Д&#039;Артаньян &amp;amp; Ко &quot;Три&quot; &#x41;') +
        _show('2', 0, 'Сегодня');
    body = utf8.encode(_feed(shows))..[60] = 0xff;
    final g = await fetchAllPrograms(url());
    expect(titles(g, 'Первый канал').single, 'Д\'Артаньян & Ко "Три" A');
    expect(titles(g, 'НТВ'), ['Сегодня']);
  });

  test('a packed guide is known by its content, not its address', () async {
    body = gzip.encode(utf8.encode(_feed(_show('1', 0, 'Новости'))));
    final g = await fetchAllPrograms(url('EPG_LITE?key=1'));
    expect(titles(g, 'Первый канал'), ['Новости']);
  });

  group('the copy on disk', () {
    List<File> files() => dir.listSync().whereType<File>().toList();

    setUp(() async {
      body = utf8.encode(_feed(_show('1', 0, 'Первый показ')));
      await File('${dir.path}/epg_guide_v2_123.json').writeAsString('{}');
      await fetchAllPrograms(url());
    });

    test('is the only one, and serves the next start', () async {
      expect(files(), hasLength(1));
      forgetEpgForTest();
      setEpgScopeForTest({'НТВ HD': 0, 'Первый канал': 7});
      final g = await fetchAllPrograms(url());
      expect(titles(g, 'Первый канал'), ['Первый показ']);
      expect(requests, 1);
    });

    test('serves at once when old, and the new one replaces it', () async {
      files().single.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 40)),
      );
      forgetEpgForTest();
      setEpgScopeForTest({'Первый канал': 7, 'НТВ HD': 0});
      body = utf8.encode(_feed(_show('1', 0, 'Свежее')));
      final replaced = Completer<void>();
      void done() => replaced.complete();
      epgRevision.addListener(done);
      final g = await fetchAllPrograms(url());
      expect(titles(g, 'Первый канал'), ['Первый показ']);
      await replaced.future.timeout(const Duration(seconds: 10));
      epgRevision.removeListener(done);
      final after = await fetchAllPrograms(url(), cachedOnly: true);
      expect(titles(after, 'Первый канал'), ['Свежее']);
      expect(requests, 2);
      expect(files(), hasLength(1));
    });

    test('a new channel list keeps the guide on screen meanwhile', () async {
      body = utf8.encode(
        _feed(_show('1', 0, 'Свежее') + _show('3', 0, 'Новый канал')),
      );
      setEpgScopeForTest({'Первый канал': 7, 'Чужой': 0});
      final replaced = Completer<void>();
      void done() => replaced.complete();
      epgRevision.addListener(done);
      final g = await fetchAllPrograms(url());
      expect(titles(g, 'Первый канал'), ['Первый показ']);
      await replaced.future.timeout(const Duration(seconds: 10));
      epgRevision.removeListener(done);
      final after = await fetchAllPrograms(url(), cachedOnly: true);
      expect(titles(after, 'Чужой'), ['Новый канал']);
      expect(files(), hasLength(1));
    });

    test('is not replaced by half a guide', () async {
      final before = files().single.readAsStringSync();
      final whole = _feed(_show('1', 0, 'Половина') + _show('2', 0, 'Нет'));
      body = utf8.encode(whole.substring(0, whole.indexOf('Нет')));
      forgetEpgForTest();
      files().single.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 40)),
      );
      setEpgScopeForTest({'Первый канал': 7, 'НТВ HD': 0});
      await fetchAllPrograms(url());
      while (requests < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final g = await fetchAllPrograms(url());
      expect(titles(g, 'Первый канал'), ['Первый показ']);
      expect(files().single.readAsStringSync(), before);
      expect(requests, 2, reason: 'a failed download is not repeated at once');
    });
  });

  test('a gentle download hurries up when somebody waits for it', () async {
    // 1.2 MB: six seconds at the gentle speed.
    body = utf8.encode(
      _feed('${_show('1', 0, 'Новости')}<!--${'x' * 1200000}-->\n'),
    );
    final w = Stopwatch()..start();
    final playing = fetchAllPrograms(url(), gentle: true);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final g = await fetchAllPrograms(url());
    expect(w.elapsed, lessThan(const Duration(seconds: 3)));
    expect(titles(g, 'Первый канал'), ['Новости']);
    expect(identical(await playing, g), isTrue);
    expect(requests, 1);
  });

  test('even in the middle of one big piece', () async {
    var hurry = false;
    final w = Stopwatch()..start();
    Timer(const Duration(milliseconds: 300), () => hurry = true);
    final pieces = await throttled(
      Stream.fromIterable([
        List.filled(1000000, 0),
        [1],
      ]),
      200 * 1024, // five seconds for the first piece
      hurry: () => hurry,
    ).length;
    expect(pieces, 2);
    expect(w.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('of two feeds with one name the living one is taken', () {
    EpgProgram p(int h) => EpgProgram(
      _now.add(Duration(hours: h)),
      _now.add(Duration(hours: h + 1)),
      '$h',
    );
    final g = buildGuideForTest(
      {
        'stopped': ['ТНТ4'],
        'living': ['ТНТ4'],
      },
      {
        'stopped': [p(-60), p(-50), p(-40)],
        'living': [p(0)],
      },
    );
    expect(titles(g, 'ТНТ4'), ['0']);
  });
}
