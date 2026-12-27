import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/book_refresh.dart';
import '../../core/diagnostics/app_log.dart';
import '../../core/download_foreground.dart';
import '../../core/download_rules.dart';
import '../../core/download_state.dart';
import '../../core/plex/models/plex_track.dart';
import '../../core/plex/rating_key.dart';
import '../../core/providers.dart';
import '../../core/storage/artwork_cache.dart';
import '../../core/storage/book_download_store.dart';
import '../../core/storage/download_store.dart';
import '../../core/storage/free_space.dart';
import '../../core/storage/server_scope.dart';
import '../../core/storage/settings_store.dart';
import '../../core/storage/track_cache_store.dart';

/// Where to fetch one file and how to sign the request. Asked of the book's
/// source when the file starts, not when it's queued: a token can expire
/// while a long queue waits (Audiobookshelf's last an hour).
typedef DownloadRequest = ({String url, Map<String, String> headers});

/// What downloads need from outside, as functions, so tests can run whole
/// downloads against a fake server ([DownloadDeps.live] is the app's).
class DownloadDeps {
  /// Null when the source can't say yet (no server address).
  final DownloadRequest? Function(PlexTrack track) request;
  final Future<String> Function() documentsDir;
  final Future<int?> Function() freeBytes;

  /// Whether the phone is on Wi-Fi or Ethernet now.
  final Future<bool> Function() onWifi;

  /// After a file is on the phone: chapters re-read, cover cached. Its
  /// failures are its own; a download never fails for them.
  final Future<void> Function(PlexTrack track, String bookKey, String path)
      afterFileDone;
  final Dio dio;

  /// The download service and its notification.
  final DownloadForeground foreground;

  /// Pause before try [attempt] + 1 after a transient failure.
  final Duration Function(int attempt) retryDelay;

  /// No bytes for this long and the try counts as a lost connection.
  final Duration stallTimeout;

  DownloadDeps({
    required this.request,
    required this.documentsDir,
    required this.freeBytes,
    required this.onWifi,
    required this.afterFileDone,
    required this.dio,
    required this.foreground,
    this.retryDelay = _defaultRetryDelay,
    this.stallTimeout = const Duration(seconds: 60),
  });

  static Duration _defaultRetryDelay(int attempt) =>
      Duration(seconds: attempt == 1 ? 5 : 15);

  factory DownloadDeps.live(Ref ref) => DownloadDeps(
        request: (track) {
          final client = ref.read(plexClientProvider);
          final url = client.buildDownloadUrl(track.partKey);
          return url == null ? null : (url: url, headers: client.authHeaders);
        },
        documentsDir: () async =>
            (await getApplicationDocumentsDirectory()).path,
        freeBytes: freeStorageBytes,
        onWifi: () async =>
            isWifiOrEthernet(await Connectivity().checkConnectivity()),
        afterFileDone: (track, bookKey, path) async {
          // The file on the phone is now the one being played, so a
          // single-file book's chapters are read from it again. The stored
          // ones may be from a file the server has since replaced (GitHub
          // #28: corrected chapter titles never showed, even after deleting
          // and downloading again). Before the state update, so no screen
          // reads the old list first.
          if (TrackCacheStore.trackCount(bookKey) == 1) {
            await rereadChapters(
                track.ratingKey, () => readEmbeddedChapters('file://$path'));
          }
          // Take the cover while the server is still in reach. Nothing else
          // caches it until the player loads the book, so a book downloaded
          // for a trip and not played before leaving showed a grey tile on
          // the offline shelf. Not awaited; a missing cover never fails a
          // download.
          final client = ref.read(plexClientProvider);
          final thumb = track.thumbPath;
          final serverUri = client.serverUri;
          if (thumb != null && serverUri != null) {
            unawaited(
                ArtworkCache.prefetch(thumb, serverUri, client.authHeaders));
          }
        },
        // One client for every download (it belongs to the operation, not
        // the request). connectTimeout fails fast on an unreachable server;
        // receiveTimeout is an inactivity timeout, so a stalled connection
        // aborts without killing a slow one that's still moving.
        dio: Dio(BaseOptions(
          connectTimeout: const Duration(seconds: 30),
          receiveTimeout: const Duration(seconds: 60),
        )),
        foreground: PlatformDownloadForeground(),
      );
}

class DownloadState {
  final Map<String, double> progress; // trackRatingKey -> 0.0..1.0 (queued or downloading)
  final Set<String> completed;        // trackRatingKeys fully downloaded
  final Set<String> downloadedBooks;  // bookRatingKeys with at least one track
  final Set<String> failed;           // trackRatingKeys whose last attempt failed
  /// trackRatingKey -> what it waits for (Wi-Fi, a network, storage, the app).
  final Map<String, FileDownloadStatus> waiting;

  /// Books with files queued since the queue was last empty: the run the
  /// nav bar's ring shows. Kept until the run ends, so a book finishing
  /// doesn't take its share out of the ring and drop it back.
  final Set<String> batch;

  const DownloadState({
    this.progress = const {},
    this.completed = const {},
    this.downloadedBooks = const {},
    this.failed = const {},
    this.waiting = const {},
    this.batch = const {},
  });

  DownloadState copyWith({
    Map<String, double>? progress,
    Set<String>? completed,
    Set<String>? downloadedBooks,
    Set<String>? failed,
    Map<String, FileDownloadStatus>? waiting,
    Set<String>? batch,
  }) =>
      DownloadState(
        progress: progress ?? this.progress,
        completed: completed ?? this.completed,
        downloadedBooks: downloadedBooks ?? this.downloadedBooks,
        failed: failed ?? this.failed,
        waiting: waiting ?? this.waiting,
        batch: batch ?? this.batch,
      );
}

/// How much of [books] is on the phone, 0..1, counting each running file's
/// progress: the Download button's mark for one book, the nav bar's ring
/// for the books of a run. Bytes when every file's size is known, so a
/// 400 MB file weighs more than a 4 MB one; files otherwise. Null when
/// none of the books has a file list.
double? downloadFraction(Iterable<String> books, DownloadState s) {
  final files = [
    for (final b in books) ...?TrackCacheStore.load(b),
  ];
  if (files.isEmpty) return null;
  final bySize = files.every((t) => t.partSize != null);
  var have = 0.0, total = 0.0;
  for (final t in files) {
    final w = bySize ? t.partSize!.toDouble() : 1.0;
    total += w;
    have += w *
        (s.completed.contains(t.ratingKey)
            ? 1.0
            : (s.progress[t.ratingKey] ?? 0.0));
  }
  return total > 0 ? (have / total).clamp(0.0, 1.0) : null;
}

/// [bookDownloadState] as it stands now: "downloading" also needs one of
/// the book's files queued or running in [s]. A record a killed process left
/// "downloading" is picked up at start; until then it reads as paused, not as
/// a spinner nothing moves. The screens' one answer.
BookDownloadState liveBookDownloadState(String bookRatingKey, DownloadState s) {
  final recorded = bookDownloadState(bookRatingKey);
  if (recorded.kind != BookDownloadKind.downloading) return recorded;
  final files = BookDownloadStore.record(bookRatingKey)?.files.keys ?? const [];
  if (files.any(s.progress.containsKey)) return recorded;
  return BookDownloadState(
    kind: BookDownloadKind.paused,
    doneFiles: recorded.doneFiles,
    totalFiles: recorded.totalFiles,
    failedFiles: recorded.failedFiles,
    doneBytes: recorded.doneBytes,
    totalBytes: recorded.totalBytes,
  );
}

/// True when every track of the book is downloaded ([bookDownloadState]).
/// Callers must watch [downloadNotifierProvider] for reactivity.
bool isBookFullyDownloaded(String bookRatingKey) =>
    bookDownloadState(bookRatingKey).isDone;

typedef _Job = ({PlexTrack track, String book});

/// Runs downloads, one saved record per book (`BookDownloadStore`).
///
/// Every file's status is written as it changes, so a restart picks the
/// queue up where it was; waiting is never failing; a removed book can't
/// record itself back. Design: `planning/Download record design.md`.
class DownloadNotifier extends StateNotifier<DownloadState> {
  final DownloadDeps _deps;

  /// Cap on simultaneous downloads. A whole-book "download" enqueues every
  /// track at once; without a cap that opens dozens of parallel connections,
  /// saturating the link (and a home server also serving its owner's TV).
  static const _maxConcurrent = 3;

  /// Tries per file before a transient failure becomes "waiting for a
  /// network". Capped: a retry loop once spent someone's mobile data
  /// (AntennaPod #7836).
  static const _maxAttempts = 3;

  final List<_Job> _queue = [];
  final Map<String, Future<void>> _running = {};

  /// The book of each running file.
  final Map<String, String> _runningJobs = {};
  final Map<String, CancelToken> _tokens = {};
  final Map<String, Completer<void>> _sleeps = {};

  /// Why a running file was cancelled, when it's to wait rather than stop
  /// (Wi-Fi lost under Wi-Fi only).
  final Map<String, FileDownloadStatus> _holdOnCancel = {};

  /// Files whose size didn't match once; a second mismatch fails them.
  final Set<String> _sizeRetried = {};
  final List<Completer<void>> _idleWaiters = [];

  late final Future<void> ready;

  bool _fgShown = false;

  /// Each run book's title, from the track it came with: the notification
  /// shows before the book's file list is saved.
  final Map<String, String> _titles = {};

  /// After Android's timeout: no new start until a tap or the app opening,
  /// which Android would refuse anyway.
  bool _fgSuspended = false;
  DateTime _fgShownAt = DateTime(0);
  Timer? _fgTimer;

  DownloadNotifier(this._deps) : super(const DownloadState()) {
    _deps.foreground
      ..onStop = stopRun
      ..onTimeout = _onServiceTimeout;
    addListener(_syncForeground, fireImmediately: false);
    _loadExisting();
    ready = _start();
  }

  bool get _busy => _queue.isNotEmpty || _running.isNotEmpty;

  /// The download service is up exactly while files are queued or running:
  /// started at once, updated at most once a second, stopped when the queue
  /// is done (or all of it waits).
  void _syncForeground(DownloadState s) {
    if (!_busy && s.progress.isEmpty) {
      _fgTimer?.cancel();
      _fgTimer = null;
      if (_fgShown) {
        _fgShown = false;
        unawaited(_deps.foreground.hide());
      }
      return;
    }
    if (_fgSuspended) return;
    if (!_fgShown) {
      _fgShown = true;
      // The next turn, not now: the file that started this saves its book's
      // file list a moment later (memory first, at once), and the first
      // words should count it.
      _fgTimer = Timer(Duration.zero, () {
        _fgTimer = null;
        if (_fgShown) _pushForeground();
      });
      return;
    }
    if (_fgTimer != null) return;
    final wait = const Duration(seconds: 1) -
        DateTime.now().difference(_fgShownAt);
    if (wait <= Duration.zero) {
      _pushForeground();
    } else {
      _fgTimer = Timer(wait, () {
        _fgTimer = null;
        if (_fgShown) _pushForeground();
      });
    }
  }

  void _pushForeground() {
    _fgShownAt = DateTime.now();
    final books = state.batch;
    final files = [
      for (final b in books) ...?TrackCacheStore.load(b),
    ];
    final done = files.where((t) => state.completed.contains(t.ratingKey)).length;
    final title = books.length == 1
        ? 'Downloading ${_titles[books.first] ?? files.firstOrNull?.bookTitle ?? 'a book'}'
        : 'Downloading ${books.length} books';
    unawaited(_deps.foreground.show(
      title: title,
      text: files.isEmpty ? '' : '$done of ${files.length} files',
      fraction: downloadFraction(books, state),
    ));
  }

  /// The notification's Stop: every book in the run pauses ([pauseBooks]).
  Future<void> stopRun() async {
    final books = {
      ...state.batch,
      ..._queue.map((j) => j.book),
    };
    AppLog.log('download', 'stopped from the notification: ${books.length} books');
    await pauseBooks(books);
  }

  /// [books] pause: their files stay as they are (half-done ones kept to
  /// resume from); Download on the book carries on, a restart doesn't.
  Future<void> pauseBooks(Set<String> books) async {
    for (final b in books) {
      await BookDownloadStore.setIntent(b, BookDownloadIntent.paused);
    }
    _queue.removeWhere((j) => books.contains(j.book));
    final running = <String>{};
    for (final f in _runningJobs.entries) {
      if (books.contains(f.value)) {
        running.add(f.key);
        _tokens[f.key]?.cancel();
        if (_sleeps[f.key] case final c? when !c.isCompleted) c.complete();
      }
    }
    state = state.copyWith(
      progress: {
        for (final e in state.progress.entries)
          if (!_bookOf(e.key, books) || running.contains(e.key)) e.key: e.value,
      },
    );
    _pump();
  }

  /// Whether [trackKey] belongs to one of [books], by the queue's and the
  /// running files' books, else the track caches.
  bool _bookOf(String trackKey, Set<String> books) {
    if (_runningJobs[trackKey] case final b?) return books.contains(b);
    for (final b in books) {
      if (TrackCacheStore.load(b)?.any((t) => t.ratingKey == trackKey) ??
          false) {
        return true;
      }
    }
    return false;
  }

  /// Android ended the download service: data sync's 6 h a day (Android
  /// 15+). Everything under way waits until Saga is opened, which resets it.
  void _onServiceTimeout() {
    AppLog.log('download', 'Android stopped the download service (daily limit)');
    _fgShown = false;
    _fgSuspended = true;
    for (final key in _tokens.keys.toList()) {
      _holdOnCancel[key] = FileDownloadStatus.waitingApp;
      _tokens[key]?.cancel();
    }
    final queued = [..._queue];
    _queue.clear();
    for (final j in queued) {
      unawaited(_setFile(j.book, j.track.ratingKey, FileDownloadStatus.waitingApp));
    }
  }

  Future<void> _start() async {
    try {
      await reconcile();
      // Whatever was queued, downloading or waiting when the app last
      // stopped carries on, under the same rules as a tap on Download.
      _resumeSaved(waitingOnly: false, includeApp: true);
    } catch (e) {
      AppLog.log('download', 'resume at start failed: $e');
    }
  }

  void _loadExisting() {
    final failed = <String>{};
    final waiting = <String, FileDownloadStatus>{};
    for (final book in BookDownloadStore.booksWithRecords()) {
      final r = BookDownloadStore.record(book);
      if (r == null || r.intent != BookDownloadIntent.active) continue;
      for (final e in r.files.entries) {
        if (e.value.status == FileDownloadStatus.failed) failed.add(e.key);
        if (e.value.status.isWaiting) waiting[e.key] = e.value.status;
      }
    }
    state = state.copyWith(
      completed: DownloadStore.allDownloads().keys.toSet(),
      downloadedBooks: BookDownloadStore.booksWithDownloads(),
      failed: failed,
      waiting: waiting,
    );
  }

  /// Completes when nothing is queued or running. For tests.
  @visibleForTesting
  Future<void> get idle {
    if (_queue.isEmpty && _running.isEmpty) return Future.value();
    final c = Completer<void>();
    _idleWaiters.add(c);
    return c.future;
  }

  /// Drops download metadata whose files no longer exist on disk. Historic
  /// cause: the storage manager's delete used to remove folders without
  /// clearing the stores, so Browse showed "downloaded" for books with no
  /// files. Runs at startup and before every storage scan.
  Future<int> reconcile() async {
    var purged = 0;
    for (final book in BookDownloadStore.booksWithDownloads().toList()) {
      for (final key in BookDownloadStore.trackKeys(book).toList()) {
        final path = DownloadStore.getPath(key);
        if (path == null || !File(path).existsSync()) {
          await DownloadStore.remove(key);
          BookDownloadStore.removeDownload(book, key);
          purged++;
        }
      }
      if (BookDownloadStore.record(book) == null) {
        await TrackCacheStore.delete(book);
      }
    }
    if (purged > 0) {
      AppLog.log('download',
          'reconciled $purged download entries with missing files');
      _loadExisting();
    }
    // Sweep .part files left by a process death mid-download — hundreds of
    // MB each, invisible to every store-driven view — except those of files
    // still to come, which resume from them. Only while nothing runs: a live
    // download owns its .part.
    if (_running.isEmpty) {
      try {
        final docs = await _deps.documentsDir();
        final keep = _resumableParts(docs);
        final root = Directory('$docs/downloads');
        if (root.existsSync()) {
          var swept = 0;
          await for (final f in root.list(recursive: true)) {
            if (f is File && f.path.endsWith('.part') && !keep.contains(f.path)) {
              try {
                await f.delete();
                swept++;
              } catch (_) {}
            }
          }
          if (swept > 0) {
            AppLog.log('download', 'swept $swept orphaned partial downloads');
          }
        }
      } catch (_) {
        // Sweeping is housekeeping — never let it fail the reconcile.
      }
    }
    return purged;
  }

  Set<String> _resumableParts(String docs) => {
        for (final book in BookDownloadStore.booksWithRecords())
          if (BookDownloadStore.record(book) case final r?
              when r.intent != BookDownloadIntent.cancelled)
            for (final t in TrackCacheStore.load(book) ?? const <PlexTrack>[])
              if (r.files[t.ratingKey]?.status case final s?
                  when s != FileDownloadStatus.done &&
                      s != FileDownloadStatus.failed)
                '${_filePath(docs, t)}.part',
      };

  /// Enqueues every not-yet-downloaded track of a book. When the phone
  /// hasn't room for what's left plus the free-space floor, the files wait
  /// for storage instead.
  Future<void> downloadBook(
      String bookRatingKey, List<PlexTrack> tracks) async {
    final left = [
      for (final t in tracks)
        if (!state.completed.contains(t.ratingKey)) t,
    ];
    final need = left.fold<int>(0, (n, t) => n + (t.partSize ?? 0));
    if (left.isNotEmpty &&
        !hasRoomFor(freeBytes: await _deps.freeBytes(), needBytes: need)) {
      AppLog.log('download',
          'book $bookRatingKey waits for storage: ${left.length} files, $need bytes');
      await _saveTrackCache(bookRatingKey, tracks);
      for (final t in left) {
        if (_isQueuedOrRunning(t.ratingKey)) continue;
        await _setFile(bookRatingKey, t.ratingKey,
            FileDownloadStatus.waitingStorage);
      }
      return;
    }
    for (final track in left) {
      await downloadTrack(track, bookRatingKey, tracks);
    }
  }

  /// Enqueues [track] for download. Returns immediately; the job runs when a
  /// concurrency slot frees up. Safe to call repeatedly — already-downloaded,
  /// queued, or in-flight tracks are ignored.
  ///
  /// [bookTracks] is the book's *full* track list, required on every path so
  /// the offline track cache can't be skipped: it makes the book openable with
  /// the server unreachable, and it's the only record of how many files the
  /// book has (the per-chapter download button once lit the completed badge
  /// on the first file of a 20-file book without it).
  Future<void> downloadTrack(PlexTrack track, String bookRatingKey,
      List<PlexTrack> bookTracks) async {
    // Dedupe and mark queued BEFORE the first await: on a book's first
    // download every entrant reached the awaits below before the guards —
    // a double-tap then wrote the same file from two calls at once.
    final key = track.ratingKey;
    if (state.completed.contains(key) || _isQueuedOrRunning(key)) return;
    final intent = BookDownloadStore.record(bookRatingKey)?.intent;
    // Being removed: a tap now would race the removal for the files.
    if (intent == BookDownloadIntent.cancelled) return;
    _fgSuspended = false; // a tap: the app is open

    // 0.0 marks it as queued so the UI shows a pending spinner immediately —
    // and makes a concurrent caller hit the guard above.
    // Joins the run in the same update: the notification's first words
    // come from it.
    if (track.bookTitle case final t?) _titles[bookRatingKey] = t;
    state = state.copyWith(
      progress: {...state.progress, key: 0.0},
      failed: {...state.failed}..remove(key),
      waiting: {...state.waiting}..remove(key),
      batch: {...state.batch, bookRatingKey},
    );

    if (!await _saveTrackCache(bookRatingKey, bookTracks)) {
      await _fail((track: track, book: bookRatingKey), 'Couldn\'t save the book\'s file list');
      return;
    }
    if (intent == BookDownloadIntent.paused) {
      await BookDownloadStore.setIntent(
          bookRatingKey, BookDownloadIntent.active);
    }
    await BookDownloadStore.setFile(
        bookRatingKey, key, FileDownloadStatus.queued);
    _queue.add((track: track, book: bookRatingKey));
    _pump();
  }

  Future<bool> _saveTrackCache(String book, List<PlexTrack> tracks) async {
    try {
      if (TrackCacheStore.trackCount(book) != tracks.length) {
        await TrackCacheStore.save(book, tracks);
      }
      return true;
    } catch (e) {
      AppLog.log('download', 'track cache save failed for $book: $e');
      return false;
    }
  }

  bool _isQueuedOrRunning(String key) =>
      state.progress.containsKey(key) ||
      _running.containsKey(key) ||
      _queue.any((j) => j.track.ratingKey == key);

  /// Files that were waiting try again: the network changed, the app came
  /// back, or space was freed. Each is checked again as it starts, so one
  /// still blocked goes straight back to waiting.
  ///
  /// Files Android paused at the service's daily limit resume only when
  /// Saga is opened ([appOpened]): from the background Android wouldn't let
  /// the service start, and the limit resets on opening.
  void resumeWaiting({bool appOpened = false}) {
    if (appOpened) _fgSuspended = false;
    _resumeSaved(waitingOnly: true, includeApp: appOpened);
  }

  /// The phone's network changed. Under Wi-Fi only, files running over a
  /// connection that's no longer Wi-Fi stop and wait for it, rather than
  /// carry on over mobile data; on Wi-Fi again, waiting files resume.
  void onConnectivityChanged(List<ConnectivityResult> now) {
    if (SettingsStore.downloadWifiOnly && !isWifiOrEthernet(now)) {
      for (final key in _tokens.keys.toList()) {
        _holdOnCancel[key] = FileDownloadStatus.waitingWifi;
        _tokens[key]?.cancel();
      }
      return;
    }
    resumeWaiting();
  }

  void _resumeSaved({required bool waitingOnly, required bool includeApp}) {
    var resumed = 0;
    for (final book in BookDownloadStore.booksWithRecords()) {
      final r = BookDownloadStore.record(book);
      if (r == null || r.intent != BookDownloadIntent.active) continue;
      final tracks = TrackCacheStore.load(book);
      if (tracks == null) continue;
      for (final t in tracks) {
        final s = r.files[t.ratingKey]?.status;
        if (s == null ||
            s == FileDownloadStatus.done ||
            s == FileDownloadStatus.failed) {
          continue;
        }
        if (waitingOnly && !s.isWaiting) continue;
        if (s == FileDownloadStatus.waitingApp && !includeApp) continue;
        if (state.completed.contains(t.ratingKey) ||
            _isQueuedOrRunning(t.ratingKey)) {
          continue;
        }
        if (t.bookTitle case final title?) _titles[book] = title;
        state = state.copyWith(
          progress: {...state.progress, t.ratingKey: 0.0},
          waiting: {...state.waiting}..remove(t.ratingKey),
          batch: {...state.batch, book},
        );
        BookDownloadStore.setFile(book, t.ratingKey, FileDownloadStatus.queued);
        _queue.add((track: t, book: book));
        resumed++;
      }
    }
    if (resumed > 0) {
      AppLog.log('download', 'resumed $resumed files');
      _pump();
    }
  }

  void _pump() {
    while (_running.length < _maxConcurrent && _queue.isNotEmpty) {
      final job = _queue.removeAt(0);
      final key = job.track.ratingKey;
      _runningJobs[key] = job.book;
      _running[key] = _run(job).whenComplete(() {
        _running.remove(key);
        _runningJobs.remove(key);
        _pump();
      });
    }
    if (_queue.isEmpty && _running.isEmpty) {
      _titles.clear();
      if (state.batch.isNotEmpty) state = state.copyWith(batch: const {});
      _syncForeground(state);
      for (final c in _idleWaiters) {
        c.complete();
      }
      _idleWaiters.clear();
    }
  }

  bool _wanted(String book) =>
      BookDownloadStore.record(book)?.intent == BookDownloadIntent.active;

  Future<void> _run(_Job job) async {
    final key = job.track.ratingKey;
    try {
      for (var attempt = 1;; attempt++) {
        final transient = await _tryFile(job);
        if (transient == null) return;
        if (attempt >= _maxAttempts) {
          AppLog.log('download', 'track $key waits for a network: $transient');
          await _hold(job, FileDownloadStatus.waitingNetwork, error: transient);
          return;
        }
        await _sleep(key, _deps.retryDelay(attempt));
        if (!_wanted(job.book)) {
          _drop(key);
          return;
        }
      }
    } catch (e) {
      // A store write failing, say. Never leave a spinner nothing clears.
      AppLog.log('download', 'track $key failed: $e');
      _drop(key);
    } finally {
      _sizeRetried.remove(key);
    }
  }

  /// A delay a removal can cut short.
  Future<void> _sleep(String key, Duration d) {
    final c = Completer<void>();
    _sleeps[key] = c;
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future.whenComplete(() {
      t.cancel();
      _sleeps.remove(key);
    });
  }

  /// One try at a file. Null when the file's outcome is decided and
  /// recorded (done, failed, waiting, or no longer wanted); otherwise the
  /// transient failure's label, and the caller tries again.
  Future<String?> _tryFile(_Job job) async {
    final track = job.track;
    final key = track.ratingKey;
    if (!_wanted(job.book)) {
      _drop(key);
      return null;
    }
    // Checked before every try, not once per book, so a retry can't carry
    // on over mobile data after Wi-Fi dropped.
    if (SettingsStore.downloadWifiOnly && !await _deps.onWifi()) {
      AppLog.log('download', 'track $key waits for Wi-Fi (Wi-Fi only is on)');
      await _hold(job, FileDownloadStatus.waitingWifi);
      return null;
    }
    // Tracks from the server are checked when parsed; one read back from a
    // cache written before that check is refused here, since the key is
    // about to be a filename.
    if (!isRatingKey(key)) {
      AppLog.log('download', 'track skipped: its key is not a usable id');
      await _fail(job, 'Not a usable file id');
      return null;
    }
    final req = _deps.request(track);
    if (req == null) {
      AppLog.log('download', 'track $key waits: no server address yet');
      await _hold(job, FileDownloadStatus.waitingNetwork,
          error: 'No server address');
      return null;
    }

    final docs = await _deps.documentsDir();
    final filePath = _filePath(docs, track);
    final part = File('$filePath.part');
    await part.parent.create(recursive: true);
    // What the server sent for this file before, else Plex's estimate.
    final expected =
        BookDownloadStore.record(job.book)?.files[key]?.servedBytes ??
            track.partSize;
    final from = resumeFrom(
        partBytes: part.existsSync() ? part.lengthSync() : 0,
        expectedBytes: expected);
    if (from == 0 && part.existsSync()) await part.delete();

    if (!hasRoomFor(
        freeBytes: await _deps.freeBytes(),
        needBytes: (expected ?? 0) - from)) {
      AppLog.log('download', 'track $key waits for storage');
      await _hold(job, FileDownloadStatus.waitingStorage);
      return null;
    }

    await _setFile(job.book, key, FileDownloadStatus.downloading);
    final token = CancelToken();
    _tokens[key] = token;
    // A removal marks the book before it cancels tokens, so one that came
    // while this file had none yet is seen here, not after the whole file.
    if (!_wanted(job.book)) {
      _tokens.remove(key);
      _drop(key);
      return null;
    }
    try {
      return await _transfer(job, req, part, filePath, from, expected, token);
    } catch (e) {
      // Asked of the token, not the error: once bytes flow, Dio cancels by
      // aborting the request, which surfaces as a plain HttpException.
      if (token.isCancelled) {
        final hold = _holdOnCancel.remove(key);
        if (hold != null && _wanted(job.book)) {
          await _hold(job, hold);
        } else {
          _drop(key);
        }
        return null;
      }
      final f = classifyDownloadError(e);
      AppLog.log('download', 'track $key: ${f.label}: $e');
      if (f.transient) return f.label;
      if (f.status == FileDownloadStatus.waitingStorage) {
        await _hold(job, f.status, error: f.label);
        return null;
      }
      await _deleteQuietly(part.path);
      await _fail(job, f.label);
      return null;
    } finally {
      _tokens.remove(key);
      _holdOnCancel.remove(key);
    }
  }

  Future<String?> _transfer(_Job job, DownloadRequest req, File part,
      String filePath, int from, int? expected, CancelToken token) async {
    final key = job.track.ratingKey;
    final resp = await _deps.dio.get<ResponseBody>(
      req.url,
      options: Options(
        responseType: ResponseType.stream,
        headers: {...req.headers, if (from > 0) 'Range': 'bytes=$from-'},
        // Every status is read below; none is an exception.
        validateStatus: (_) => true,
      ),
      cancelToken: token,
    );
    final code = resp.statusCode ?? 0;
    final body = resp.data;
    if (body == null) return 'Empty answer';

    if (code == 416) {
      // The part is past what the server has: the file changed, or the part
      // is bad. Start over from nothing (ABS #1970).
      await _discard(body);
      await _deleteQuietly(part.path);
      return 'Range not satisfiable (HTTP 416)';
    }
    if (code != 200 && code != 206) {
      await _discard(body);
      final f = classifyHttpStatus(code);
      AppLog.log('download', 'track $key: ${f.label}');
      if (f.transient) return f.label;
      await _deleteQuietly(part.path);
      await _fail(job, f.label);
      return null;
    }
    final contentRange = resp.headers.value('content-range');
    final offset = bodyOffset(
        requestedFrom: from,
        statusCode: code,
        contentRange: contentRange,
        expectedBytes: expected);
    if (offset == null) {
      await _discard(body);
      await _deleteQuietly(part.path);
      // The details say which check failed (sizes and offsets only).
      AppLog.log('download',
          'track $key: resume refused, starting over (asked from $from of '
          '${expected ?? '?'}, HTTP $code, range ${contentRange ?? 'none'}, '
          'length ${resp.headers.value('content-length') ?? 'none'})');
      return 'Resume refused';
    }
    if (from > 0) {
      AppLog.log('download',
          offset > 0 ? 'track $key resumed at $offset' : 'track $key: server sent the whole file');
    }
    final total = responseTotalBytes(
          statusCode: code,
          offset: offset,
          contentRange: contentRange,
          contentLength: int.tryParse(resp.headers.value('content-length') ?? ''),
        ) ??
        expected;
    // Kept for a later resume: its 206 must describe this same file.
    if (total != null) {
      await BookDownloadStore.setFile(
          job.book, key, FileDownloadStatus.downloading, servedBytes: total);
    }

    final sink = part.openWrite(
        mode: offset > 0 ? FileMode.writeOnlyAppend : FileMode.writeOnly);
    var received = offset;
    var shown = -1.0;
    try {
      await for (final Uint8List chunk
          in body.stream.timeout(_deps.stallTimeout)) {
        sink.add(chunk);
        received += chunk.length;
        if (total != null && total > 0) {
          final f = received / total;
          if (f - shown >= 0.005 || f >= 1) {
            shown = f;
            if (state.progress.containsKey(key)) {
              state = state.copyWith(progress: {...state.progress, key: f});
            }
          }
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    // The bytes on disk are the bytes the server said it would send
    // (AntennaPod and ABS reject a mismatch; Plex offers no checksum).
    final onDisk = part.lengthSync();
    if (onDisk != received || (total != null && onDisk != total)) {
      await _deleteQuietly(part.path);
      AppLog.log('download',
          'track $key: size mismatch ($onDisk of ${total ?? '?'} bytes)');
      if (_sizeRetried.add(key)) return 'Size mismatch';
      await _fail(job, 'Size didn\'t match the server\'s');
      return null;
    }

    // Removed while the last bytes came in: the file goes, nothing is
    // recorded. A removal waits for this function, so it sees the outcome.
    if (!_wanted(job.book)) {
      await _deleteQuietly(part.path);
      _drop(key);
      return null;
    }
    await part.rename(filePath);
    await DownloadStore.save(key, filePath);
    await BookDownloadStore.setFile(job.book, key, FileDownloadStatus.done);
    try {
      await _deps.afterFileDone(job.track, job.book, filePath);
    } catch (e) {
      AppLog.log('download', 'after-download step failed for $key: $e');
    }
    state = state.copyWith(
      progress: {...state.progress}..remove(key),
      completed: {...state.completed, key},
      downloadedBooks: {...state.downloadedBooks, job.book},
      failed: {...state.failed}..remove(key),
      waiting: {...state.waiting}..remove(key),
    );
    return null;
  }

  Future<void> _discard(ResponseBody body) async {
    try {
      await body.stream.listen(null).cancel();
    } catch (_) {}
  }

  /// Writes [status] and mirrors it in the state the screens watch.
  Future<void> _setFile(String book, String key, FileDownloadStatus status,
      {String? error}) async {
    await BookDownloadStore.setFile(book, key, status, error: error);
    final progress = {...state.progress};
    final failed = {...state.failed}..remove(key);
    final waiting = {...state.waiting}..remove(key);
    if (status == FileDownloadStatus.failed) {
      progress.remove(key);
      failed.add(key);
    } else if (status.isWaiting) {
      progress.remove(key);
      waiting[key] = status;
    }
    state = state.copyWith(progress: progress, failed: failed, waiting: waiting);
  }

  Future<void> _fail(_Job job, String label) => _setFile(
      job.book, job.track.ratingKey, FileDownloadStatus.failed, error: label);

  /// [job]'s file waits for [status], and so does every file queued behind
  /// it: what stopped this one (no Wi-Fi, no network, no room) stops them
  /// too, and each would otherwise spend its tries finding that out.
  Future<void> _hold(_Job job, FileDownloadStatus status,
      {String? error}) async {
    final held = [job, ..._queue];
    _queue.clear();
    for (final j in held) {
      await _setFile(j.book, j.track.ratingKey, status, error: error);
    }
  }

  /// Off the screens' lists without a new status: the book isn't wanted
  /// (removed or paused), and its record says what's left.
  void _drop(String key) {
    if (!state.progress.containsKey(key)) return;
    state = state.copyWith(progress: {...state.progress}..remove(key));
  }

  Future<void> _deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  }

  static const _audioExtensions = {
    'mp3', 'm4b', 'm4a', 'ogg', 'flac', 'opus', 'aac', 'wav'
  };

  /// The file a track downloads to, inside its book's folder.
  String _filePath(String docs, PlexTrack track) {
    final rawExt = (track.partFile?.split('.').last ?? '').toLowerCase();
    final ext = _audioExtensions.contains(rawExt) ? rawExt : 'mp3';
    return '$docs/downloads/${bookDirName(track)}/'
        '${downloadFileName(track.ratingKey, ext)}';
  }

  /// Named by the track's *scoped* key: two servers can each have a book of
  /// the same title whose track has the same number, and they shared one
  /// path, so downloading one overwrote the other and deleting one deleted
  /// both. The first server's names are unchanged (its keys are unscoped).
  @visibleForTesting
  static String downloadFileName(String trackRatingKey, String ext) =>
      '${ServerScope.key(trackRatingKey).replaceAll('|', '_')}.$ext';

  /// The book's folder name: its title, made safe for a path.
  @visibleForTesting
  static String bookDirName(PlexTrack track) {
    final raw = track.bookTitle ?? track.ratingKey;
    final sanitized = raw
        .replaceAll('..', '_')
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .trim();
    // 80 characters stays under the filesystem's 255-byte name limit in any
    // script; past it the folder couldn't be created and the book could
    // never be downloaded.
    final clipped =
        sanitized.length > 80 ? sanitized.substring(0, 80).trim() : sanitized;
    return clipped.isEmpty ? track.ratingKey : clipped;
  }

  Future<void> deleteBook(String bookRatingKey, List<PlexTrack> tracks) =>
      deleteBookByKeys(bookRatingKey, tracks.map((t) => t.ratingKey));

  /// Removes the book's download: every file, its record, its track cache.
  /// ALL download deletion goes through here, so files, stores and screens
  /// can never diverge (a raw `Directory.delete` once left Browse showing
  /// "downloaded" for books whose files were gone).
  ///
  /// Marked cancelled first, so a file finishing meanwhile can't record
  /// itself back (the resurrection bug); then its running files are stopped
  /// and waited for, so their outcome is known before anything is deleted.
  Future<void> deleteBookByKeys(
      String bookRatingKey, Iterable<String> trackRatingKeys) async {
    final record = BookDownloadStore.record(bookRatingKey);
    final keys = {...trackRatingKeys, ...?record?.files.keys};
    if (record != null) {
      await BookDownloadStore.setIntent(
          bookRatingKey, BookDownloadIntent.cancelled);
    }
    _queue.removeWhere((j) => j.book == bookRatingKey);
    for (final k in keys) {
      _tokens[k]?.cancel();
      if (_sleeps[k] case final c? when !c.isCompleted) c.complete();
    }
    try {
      await Future.wait([
        for (final k in keys)
          if (_running[k] case final f?) f,
      ]);
    } catch (_) {}

    final tracks = TrackCacheStore.load(bookRatingKey) ?? const <PlexTrack>[];
    final docs = await _deps.documentsDir();
    final paths = {
      ...keys.map(DownloadStore.getPath).whereType<String>(),
      for (final t in tracks)
        if (keys.contains(t.ratingKey)) '${_filePath(docs, t)}.part',
    };

    // Store metadata BEFORE the state update: the settings storage list
    // rebuilds from the stores when this state changes, and with state first
    // it re-scanned while the stores still listed the book (issue #2).
    for (final key in keys) {
      await DownloadStore.remove(key);
    }
    await BookDownloadStore.delete(bookRatingKey);
    await TrackCacheStore.delete(bookRatingKey);

    state = state.copyWith(
      progress: {...state.progress}..removeWhere((k, _) => keys.contains(k)),
      completed: {...state.completed}..removeAll(keys),
      downloadedBooks: {...state.downloadedBooks}..remove(bookRatingKey),
      failed: {...state.failed}..removeAll(keys),
      waiting: {...state.waiting}..removeWhere((k, _) => keys.contains(k)),
      batch: {...state.batch}..remove(bookRatingKey),
    );

    // Delete the actual files, then any book folders left empty.
    for (final path in paths) {
      await _deleteQuietly(path);
    }
    for (final dirPath in paths.map((p) => File(p).parent.path).toSet()) {
      try {
        final dir = Directory(dirPath);
        if (dir.existsSync() && dir.listSync().isEmpty) {
          await dir.delete();
        }
      } catch (_) {} // best-effort cleanup only
    }
    // Room freed: files waiting for storage may fit now.
    resumeWaiting();
  }

  @override
  void dispose() {
    _fgTimer?.cancel();
    for (final t in _tokens.values) {
      t.cancel();
    }
    for (final c in _sleeps.values) {
      if (!c.isCompleted) c.complete();
    }
    super.dispose();
  }
}

final downloadNotifierProvider =
    StateNotifierProvider<DownloadNotifier, DownloadState>((ref) {
  return DownloadNotifier(DownloadDeps.live(ref));
});
