import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saga/core/download_foreground.dart';
import 'package:saga/core/download_state.dart';
import 'package:saga/core/plex/models/plex_track.dart';
import 'package:saga/core/storage/book_download_store.dart';
import 'package:saga/core/storage/download_store.dart';
import 'package:saga/core/storage/settings_store.dart';
import 'package:saga/core/storage/track_cache_store.dart';
import 'package:saga/features/player/download_notifier.dart';

import 'helpers/hive_test_env.dart';

/// A Plex server for downloads: serves [files] by track key, honours or
/// ignores `Range`, and can fail, drop or hang on request.
class FakeServer implements HttpClientAdapter {
  final Map<String, Uint8List> files;
  final List<RequestOptions> requests = [];
  bool honourRange = true;

  /// Answer every request with this status and no body.
  int? status;

  /// Throw this on the next [failTimes] requests.
  Object? error;
  int failTimes = 0;

  /// Send this many bytes of a file, then hold the connection open until
  /// [release] (or a cancel).
  int? hangAfter;
  final Completer<void> release = Completer<void>();

  /// Send this many bytes, then end as if the server had sent it all.
  int? truncateTo;

  FakeServer(this.files);

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? _,
      Future<void>? cancelFuture) async {
    requests.add(o);
    if (failTimes > 0) {
      failTimes--;
      throw error!;
    }
    if (status != null) {
      return ResponseBody(const Stream.empty(), status!);
    }
    final bytes = files[o.uri.pathSegments.last]!;
    final range = RegExp(r'bytes=(\d+)-').firstMatch('${o.headers['Range']}');
    var from = 0;
    var code = 200;
    final headers = <String, List<String>>{};
    if (range != null && honourRange) {
      from = int.parse(range[1]!);
      code = 206;
      headers['content-range'] = ['bytes $from-${bytes.length - 1}/${bytes.length}'];
    }
    var body = bytes.sublist(from);
    headers['content-length'] = ['${body.length}'];
    if (truncateTo != null) body = body.sublist(0, truncateTo);
    final controller = StreamController<Uint8List>();
    () async {
      final cut = hangAfter;
      if (cut != null) {
        controller.add(body.sublist(0, cut));
        await Future.any([release.future, ?cancelFuture]);
        if (!controller.isClosed) {
          if (cancelFuture != null && !release.isCompleted) {
            // What dart:io's abort() does to a flowing response.
            controller.addError(const HttpException('Request has been aborted'));
          } else {
            controller.add(body.sublist(cut));
          }
          await controller.close();
        }
        return;
      }
      for (var i = 0; i < body.length; i += 1000) {
        controller.add(body.sublist(i, (i + 1000).clamp(0, body.length)));
      }
      await controller.close();
    }();
    return ResponseBody(controller.stream, code, headers: headers);
  }

  @override
  void close({bool force = false}) {}
}

/// The download service, as the notifier sees it.
class FakeForeground implements DownloadForeground {
  final shows = <({String title, String text, double? fraction})>[];
  var hides = 0;
  bool get shown => _shown;
  bool _shown = false;
  void Function()? stop, timeout;

  @override
  Future<void> show(
      {required String title, required String text, double? fraction}) async {
    _shown = true;
    shows.add((title: title, text: text, fraction: fraction));
  }

  @override
  Future<void> hide() async {
    _shown = false;
    hides++;
  }

  @override
  set onStop(void Function() f) => stop = f;
  @override
  set onTimeout(void Function() f) => timeout = f;
}

Uint8List bytesOf(int n, int seed) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) (i * 7 + seed) % 251]);

void main() {
  late Directory dir;
  late String docs;
  late FakeServer server;
  late FakeForeground fg;
  int? free;
  var onWifi = true;

  Future<void> openStores() async {
    await SettingsStore.init(testEncKey);
    await DownloadStore.init(testEncKey, documentsDir: docs);
    await BookDownloadStore.init(testEncKey);
    await TrackCacheStore.init(testEncKey);
  }

  DownloadNotifier notifier() => DownloadNotifier(DownloadDeps(
        request: (t) =>
            (url: 'http://server/parts/${t.ratingKey}', headers: {'X-Plex-Token': 'tok'}),
        documentsDir: () async => docs,
        freeBytes: () async => free,
        onWifi: () async => onWifi,
        afterFileDone: (_, _, _) async {},
        dio: Dio()..httpClientAdapter = server,
        foreground: fg,
        retryDelay: (_) => Duration.zero,
        stallTimeout: const Duration(seconds: 5),
      ));

  PlexTrack track(String key, {int? size}) => PlexTrack(
        ratingKey: key,
        key: '/library/metadata/$key',
        title: key,
        bookTitle: 'The Book',
        durationMs: 1000,
        index: int.parse(key),
        partKey: '/library/parts/$key/f.mp3',
        partFile: '/books/f.mp3',
        partSize: size ?? server.files[key]!.length,
      );

  late List<PlexTrack> book;

  setUp(() async {
    dir = await startHiveTestEnv();
    docs = '${dir.path}/docs';
    server = FakeServer({
      '11': bytesOf(5000, 1),
      '12': bytesOf(7300, 2),
      '13': bytesOf(2100, 3),
    });
    free = null;
    onWifi = true;
    fg = FakeForeground();
    await openStores();
    book = [track('11'), track('12'), track('13')];
  });
  tearDown(() => stopHiveTestEnv(dir));

  Future<DownloadNotifier> started() async {
    final n = notifier();
    await n.ready;
    return n;
  }

  void expectFileIs(String key) {
    final path = DownloadStore.getPath(key)!;
    expect(File(path).readAsBytesSync(), server.files[key], reason: key);
  }

  test('downloads a book: files on disk, recorded done, sent the token',
      () async {
    final n = await started();
    await n.downloadBook('10', book);
    await n.idle;

    for (final k in ['11', '12', '13']) {
      expectFileIs(k);
    }
    expect(bookDownloadState('10').kind, BookDownloadKind.done);
    expect(n.state.completed, {'11', '12', '13'});
    expect(n.state.progress, isEmpty);
    expect(server.requests.first.headers['X-Plex-Token'], 'tok');
    expect(Directory('$docs/downloads').listSync(recursive: true)
        .where((f) => f.path.endsWith('.part')), isEmpty);
  });

  test('a removed book stays removed, even with a file in flight', () async {
    server.hangAfter = 1000;
    final n = await started();
    await n.downloadBook('10', book);
    // Let the first files get under way.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(n.state.progress, isNotEmpty);

    await n.deleteBook('10', book);
    server.release.complete(); // the server would have finished now
    await n.idle;
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(BookDownloadStore.record('10'), isNull);
    expect(TrackCacheStore.load('10'), isNull);
    expect(n.state.completed, isEmpty);
    expect(n.state.progress, isEmpty);
    for (final k in ['11', '12', '13']) {
      expect(DownloadStore.getPath(k), isNull);
    }
    final left = Directory('$docs/downloads').existsSync()
        ? Directory('$docs/downloads').listSync(recursive: true)
            .whereType<File>()
        : const <File>[];
    expect(left, isEmpty);
  });

  test('a lost network waits instead of failing, then carries on', () async {
    for (final k in ['14', '15', '16']) {
      server.files[k] = bytesOf(1500, int.parse(k));
    }
    final six = [...book, track('14'), track('15'), track('16')];
    server.error = DioException(
        requestOptions: RequestOptions(),
        type: DioExceptionType.connectionError);
    server.failTimes = 1 << 30; // down until switched back on
    final n = await started();
    await n.downloadBook('10', six);
    await n.idle;

    expect(n.state.failed, isEmpty);
    expect(n.state.waiting.length, 6);
    expect(n.state.waiting.values.toSet(), {FileDownloadStatus.waitingNetwork});
    expect(bookDownloadState('10').kind, BookDownloadKind.waiting);
    // The three running files spent their three tries each; the three
    // queued behind them were held without asking the server.
    expect(server.requests.length, 9);

    server.failTimes = 0; // the network is back
    n.resumeWaiting();
    await n.idle;
    for (final t in six) {
      expectFileIs(t.ratingKey);
    }
    expect(n.state.waiting, isEmpty);
  });

  test('Wi-Fi only on mobile data waits for Wi-Fi without asking the server',
      () async {
    await SettingsStore.setDownloadWifiOnly(true);
    onWifi = false;
    final n = await started();
    await n.downloadBook('10', book);
    await n.idle;

    expect(server.requests, isEmpty);
    expect(bookDownloadState('10').waitingFor, FileDownloadStatus.waitingWifi);
    expect(n.state.failed, isEmpty);

    onWifi = true;
    n.resumeWaiting();
    await n.idle;
    expect(bookDownloadState('10').kind, BookDownloadKind.done);
  });

  test('Wi-Fi lost mid-file under Wi-Fi only: the file waits, its part kept',
      () async {
    await SettingsStore.setDownloadWifiOnly(true);
    server.hangAfter = 1000;
    final n = await started();
    await n.downloadBook('10', book);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    onWifi = false;
    n.onConnectivityChanged([ConnectivityResult.mobile]);
    await n.idle;
    expect(n.state.waiting.values.toSet(), {FileDownloadStatus.waitingWifi});
    expect(n.state.failed, isEmpty);
    final parts = Directory('$docs/downloads').listSync(recursive: true)
        .where((f) => f.path.endsWith('.part'));
    expect(parts, isNotEmpty, reason: 'kept to resume from');

    server.hangAfter = null;
    onWifi = true;
    final asked = server.requests.length;
    n.onConnectivityChanged([ConnectivityResult.wifi]);
    await n.idle;
    for (final k in ['11', '12', '13']) {
      expectFileIs(k);
    }
    expect(server.requests.skip(asked).first.headers['Range'], 'bytes=1000-');
  });

  test('not enough room waits for storage before anything is fetched',
      () async {
    free = 500 * 1000 * 1000 + 1000; // the floor, plus less than the book
    final n = await started();
    await n.downloadBook('10', book);
    await n.idle;

    expect(server.requests, isEmpty);
    expect(bookDownloadState('10').waitingFor,
        FileDownloadStatus.waitingStorage);
    expect(n.state.waiting.length, 3);
  });

  test('a restart resumes a part-done file from where it stopped', () async {
    // What a killed process leaves: the record says downloading, and the
    // first 3000 bytes are in the .part.
    await TrackCacheStore.save('10', book);
    for (final k in ['11', '12', '13']) {
      await BookDownloadStore.setFile('10', k,
          k == '11' ? FileDownloadStatus.downloading : FileDownloadStatus.queued);
    }
    final path =
        '$docs/downloads/The Book/${DownloadNotifier.downloadFileName('11', 'mp3')}';
    await Directory(File(path).parent.path).create(recursive: true);
    await File('$path.part').writeAsBytes(server.files['11']!.sublist(0, 3000));
    await coldRestartHive();
    await openStores();

    final n = await started();
    await n.idle;

    final first = server.requests.firstWhere((r) => r.uri.path.endsWith('/11'));
    expect(first.headers['Range'], 'bytes=3000-');
    for (final k in ['11', '12', '13']) {
      expectFileIs(k);
    }
  });

  test('a server that ignores Range gets the file written from the start',
      () async {
    server.honourRange = false;
    await TrackCacheStore.save('10', [book.first]);
    await BookDownloadStore.setFile('10', '11', FileDownloadStatus.queued);
    final path =
        '$docs/downloads/The Book/${DownloadNotifier.downloadFileName('11', 'mp3')}';
    await Directory(File(path).parent.path).create(recursive: true);
    await File('$path.part').writeAsBytes(server.files['11']!.sublist(0, 3000));

    final n = await started();
    await n.idle;
    expectFileIs('11');
  });

  test('a short file is tried again once, then failed, and stays failed',
      () async {
    server.truncateTo = 100;
    final n = await started();
    await n.downloadTrack(book.first, '10', book);
    await n.idle;

    expect(server.requests.length, 2);
    expect(n.state.failed, {'11'});
    expect(DownloadStore.getPath('11'), isNull);
    expect(BookDownloadStore.record('10')!.files['11']!.error,
        'Size didn\'t match the server\'s');

    // Failed survives a restart: the button still says Retry.
    await coldRestartHive();
    await openStores();
    final again = await started();
    await again.idle;
    expect(again.state.failed, {'11'});
    expect(server.requests.length, 2, reason: 'failed files don\'t resume');
  });

  test('the nav ring only moves forward through a multi-file run', () async {
    // More files than run at once, so some wait in the queue at 0%.
    for (final k in ['14', '15', '16']) {
      server.files[k] = bytesOf(3000, int.parse(k));
    }
    book = [...book, track('14'), track('15'), track('16')];
    final n = await started();
    final seen = <double>[];
    final oldRing = <double>[]; // the average the ring showed before
    n.addListener((s) {
      if (s.progress.isNotEmpty) {
        seen.add(downloadFraction(s.batch, s) ?? 0);
        oldRing.add(s.progress.values.fold(0.0, (a, b) => a + b) /
            s.progress.length);
      }
    }, fireImmediately: false);
    await n.downloadBook('10', book);
    await n.idle;

    expect(seen, isNotEmpty);
    for (var i = 1; i < seen.length; i++) {
      expect(seen[i], greaterThanOrEqualTo(seen[i - 1] - 1e-9),
          reason: 'step $i: ${seen[i - 1]} -> ${seen[i]}');
    }
    expect(seen.last, greaterThan(0.9));
    // What was reported: the old average fell back as files finished.
    expect([for (var i = 1; i < oldRing.length; i++) oldRing[i] < oldRing[i - 1]],
        contains(true));
    expect(n.state.batch, isEmpty, reason: 'the run ends with the queue');
  });

  test('downloadFraction weighs files by size, or counts them', () async {
    await TrackCacheStore.save('10', book); // 5000 + 7300 + 2100 bytes
    var s = const DownloadState(
        completed: {'12'}, progress: {'11': 0.5, '13': 0.0});
    expect(downloadFraction(['10'], s), closeTo((7300 + 2500) / 14400, 1e-9));

    await TrackCacheStore.save(
        '20', [track('11', size: 1), PlexTrack.fromMap(const {'ratingKey': '99'})]);
    s = const DownloadState(completed: {'11'});
    expect(downloadFraction(['20'], s), 0.5, reason: 'a size unknown: files');
    expect(downloadFraction(['nothing'], s), isNull);
  });

  test('the service is up exactly while the book downloads', () async {
    final n = await started();
    expect(fg.shows, isEmpty, reason: 'nothing to download at start');
    await n.downloadBook('10', book);
    expect(fg.shown, isTrue);
    expect(fg.shows.first.title, 'Downloading The Book');
    await n.idle;

    expect(fg.shown, isFalse);
    expect(fg.hides, 1);
    // Updated at most once a second: a quick book shows once or twice.
    expect(fg.shows.length, lessThanOrEqualTo(2));
    expect(fg.shows.first.text, matches(RegExp(r'^\d of 3 files$')));
  });

  test('Stop pauses the run; a restart leaves it, Download carries on',
      () async {
    server.hangAfter = 1000;
    final n = await started();
    await n.downloadBook('10', book);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    fg.stop!();
    await n.idle;
    expect(fg.shown, isFalse);
    expect(n.state.progress, isEmpty);
    expect(n.state.completed, isEmpty);
    expect(BookDownloadStore.record('10')!.intent, BookDownloadIntent.paused);
    expect(bookDownloadState('10').kind, BookDownloadKind.paused);

    server.hangAfter = null;
    final asked = server.requests.length;
    await coldRestartHive();
    await openStores();
    final again = await started();
    await again.idle;
    expect(server.requests.length, asked, reason: 'paused stays paused');

    await again.downloadBook('10', book);
    await again.idle;
    for (final k in ['11', '12', '13']) {
      expectFileIs(k);
    }
  });

  test('Android\'s timeout: files wait until Saga is opened', () async {
    server.hangAfter = 1000;
    final n = await started();
    await n.downloadBook('10', book);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final shownBefore = fg.shows.length;

    fg.timeout!();
    await n.idle;
    expect(n.state.waiting.values.toSet(), {FileDownloadStatus.waitingApp});
    expect(fg.shows.length, shownBefore,
        reason: 'no restart Android would refuse');

    server.hangAfter = null;
    final asked = server.requests.length;
    n.resumeWaiting(); // a network change in the background
    await n.idle;
    expect(server.requests.length, asked);

    n.resumeWaiting(appOpened: true);
    await n.idle;
    for (final k in ['11', '12', '13']) {
      expectFileIs(k);
    }
  });

  test('a server sending less than Part.size still resumes (Plex, 2026-12-27)',
      () async {
    // Plex listed every file 245,760 bytes larger than it served them, so a
    // resume checked against Part.size always started over.
    book = [
      for (final k in ['11', '12', '13'])
        track(k, size: server.files[k]!.length + 245760),
    ];
    server.hangAfter = 1000;
    final n = await started();
    await n.downloadBook('10', book);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await n.stopRun();
    await n.idle;

    await coldRestartHive();
    await openStores();
    server.hangAfter = null;
    final asked = server.requests.length;
    final again = await started();
    await again.downloadBook('10', book);
    await again.idle;

    final resumed = server.requests.skip(asked).toList();
    expect(resumed.map((r) => r.headers['Range']).toSet(), {'bytes=1000-'},
        reason: 'each file carried on from its part, once');
    expect(resumed.length, 3);
    for (final k in ['11', '12', '13']) {
      expectFileIs(k);
    }
  });

  test('a 404 fails at once, without retries', () async {
    server.status = 404;
    final n = await started();
    await n.downloadTrack(book.first, '10', book);
    await n.idle;
    expect(server.requests.length, 1);
    expect(bookDownloadState('10').kind, BookDownloadKind.failed);
  });

  test('a queued book carries on after a restart', () async {
    await TrackCacheStore.save('10', book);
    for (final k in ['11', '12', '13']) {
      await BookDownloadStore.setFile('10', k, FileDownloadStatus.queued);
    }
    await coldRestartHive();
    await openStores();

    final n = await started();
    await n.idle;
    expect(bookDownloadState('10').kind, BookDownloadKind.done);
  });
}
