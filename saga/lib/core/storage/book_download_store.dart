import 'package:hive_flutter/hive_flutter.dart';

import 'server_scope.dart';
import 'user_box.dart';

const _boxName = 'book_downloads';

/// What the user asked for a book's download. Files carry their own status;
/// this is the book-wide wish they are read against.
enum BookDownloadIntent {
  /// Download what's queued (the default, and what an old entry reads as).
  active,

  /// Held by the user: queued files stay queued and don't start.
  paused,

  /// Being removed. Set before the files are cancelled and deleted, and
  /// checked before any "file done" is written, so a download still in
  /// flight can't record itself back (the resurrection bug).
  cancelled,
}

/// Where one of a book's files is. Only `done` means the file is on the
/// phone; every `waiting…` is a pause the queue resumes by itself, never a
/// failure.
enum FileDownloadStatus {
  queued,
  downloading,
  waitingWifi,
  waitingNetwork,
  waitingStorage,

  /// Android stopped the download service (its 6 h a day for data sync).
  /// Carries on when Saga is opened.
  waitingApp,
  failed,
  done;

  bool get isWaiting => switch (this) {
        waitingWifi || waitingNetwork || waitingStorage || waitingApp => true,
        _ => false,
      };
}

class FileDownload {
  final FileDownloadStatus status;

  /// The last failure, for the log and the row's caption. Never a URL.
  final String? error;

  /// The file's size as the server sends it, from its first answer. Not
  /// Plex's `Part.size`: Plex served every file of a book 245,760 bytes
  /// smaller than that (measured 2026-12-27), so a resume is checked
  /// against this, and only `Part.size` is left for estimates.
  final int? servedBytes;

  const FileDownload(this.status, {this.error, this.servedBytes});

  Map<String, dynamic> toMap() => {
        'status': status.name,
        if (error != null) 'error': error,
        if (servedBytes != null) 'servedBytes': servedBytes,
      };

  /// Null for an entry this build can't read (a status a newer build wrote,
  /// a wrong type): the caller skips it rather than throwing at every start.
  static FileDownload? tryFromMap(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['status'];
    final status =
        FileDownloadStatus.values.where((s) => s.name == name).firstOrNull;
    if (status == null) return null;
    final error = raw['error'];
    final served = raw['servedBytes'];
    return FileDownload(status,
        error: error is String ? error : null,
        servedBytes: served is int && served > 0 ? served : null);
  }
}

/// One book's download: the user's wish and a status per file.
///
/// The files are the ones the user asked for (a whole book, or one chapter
/// from the chapter list). The files the book *has* are the offline track
/// cache's list, which also holds each file's expected size; nothing here
/// copies them, so the two can't drift. `bookDownloadState` reads both.
class BookDownload {
  final BookDownloadIntent intent;
  final Map<String, FileDownload> files;

  /// When the first file was asked for, ms since epoch; null for an entry
  /// written before the record existed.
  final int? addedAtMs;

  const BookDownload({
    this.intent = BookDownloadIntent.active,
    this.files = const {},
    this.addedAtMs,
  });

  Set<String> get doneKeys => {
        for (final e in files.entries)
          if (e.value.status == FileDownloadStatus.done) e.key,
      };

  BookDownload copyWith({
    BookDownloadIntent? intent,
    Map<String, FileDownload>? files,
  }) =>
      BookDownload(
        intent: intent ?? this.intent,
        files: files ?? this.files,
        addedAtMs: addedAtMs,
      );

  Map<String, dynamic> toMap() => {
        'intent': intent.name,
        if (addedAtMs != null) 'addedAt': addedAtMs,
        'files': {for (final e in files.entries) e.key: e.value.toMap()},
      };

  /// Reads both shapes this box has held, and never throws:
  /// - before 1.4.0, a list of the book's downloaded track keys, which reads
  ///   as those files `done` (no migration: the first write stores the new
  ///   shape, the same trick as `ServerScope`'s bare keys);
  /// - since, the map [toMap] writes. A file entry this build can't read is
  ///   skipped, an unknown intent reads as `active`.
  ///
  /// Null when [raw] is neither.
  static BookDownload? tryFromStored(Object? raw) {
    if (raw is List) {
      return BookDownload(files: {
        for (final k in raw.whereType<String>())
          k: const FileDownload(FileDownloadStatus.done),
      });
    }
    if (raw is! Map) return null;
    final files = <String, FileDownload>{};
    final rawFiles = raw['files'];
    if (rawFiles is Map) {
      for (final e in rawFiles.entries) {
        final key = e.key;
        final file = FileDownload.tryFromMap(e.value);
        if (key is String && file != null) files[key] = file;
      }
    }
    final intentName = raw['intent'];
    final addedAt = raw['addedAt'];
    return BookDownload(
      intent: BookDownloadIntent.values
              .where((i) => i.name == intentName)
              .firstOrNull ??
          BookDownloadIntent.active,
      files: files,
      addedAtMs: addedAt is int ? addedAt : null,
    );
  }
}

/// Each book's download record ([BookDownload]), by book rating key.
///
/// The "has a download" questions ([hasDownload], [trackKeys],
/// [booksWithDownloads], [downloadedCount]) count `done` files only, as they
/// did when this box held nothing else: a book with only queued files has a
/// record but no download yet.
class BookDownloadStore {
  static late Box _box;

  static Future<void> init(List<int> encKey) async {
    _box = await openCacheBox(_boxName, encKey);
  }

  /// The book's record, or null when it has none. Scoped by server — see
  /// server_scope.dart: without it, a second server's book 12345 would
  /// report the first server's files, and the player would resolve a local
  /// file belonging to a different book.
  static BookDownload? record(String bookRatingKey) =>
      BookDownload.tryFromStored(_box.get(ServerScope.key(bookRatingKey)));

  /// Sets one file's status, creating the book's record if it has none.
  /// The file's [FileDownload.servedBytes] is kept unless a new one is
  /// given. Not awaited by callers that were synchronous before the record;
  /// Hive applies the write to memory at once.
  static Future<void> setFile(
      String bookRatingKey, String trackRatingKey, FileDownloadStatus status,
      {String? error, int? servedBytes}) {
    final now = record(bookRatingKey) ??
        BookDownload(addedAtMs: DateTime.now().millisecondsSinceEpoch);
    return _write(
        bookRatingKey,
        now.copyWith(files: {
          ...now.files,
          trackRatingKey: FileDownload(status,
              error: error,
              servedBytes:
                  servedBytes ?? now.files[trackRatingKey]?.servedBytes),
        }));
  }

  static Future<void> setIntent(
      String bookRatingKey, BookDownloadIntent intent) async {
    final now = record(bookRatingKey);
    if (now == null) return;
    await _write(bookRatingKey, now.copyWith(intent: intent));
  }

  /// Forgets the book's record entirely.
  static Future<void> delete(String bookRatingKey) =>
      _box.delete(ServerScope.key(bookRatingKey));

  static void recordDownload(String bookRatingKey, String trackRatingKey) {
    setFile(bookRatingKey, trackRatingKey, FileDownloadStatus.done);
  }

  /// Takes the file off the record; the record goes with its last file.
  static void removeDownload(String bookRatingKey, String trackRatingKey) {
    final now = record(bookRatingKey);
    if (now == null) return;
    final files = {...now.files}..remove(trackRatingKey);
    if (files.isEmpty) {
      delete(bookRatingKey);
    } else {
      _write(bookRatingKey, now.copyWith(files: files));
    }
  }

  static int downloadedCount(String bookRatingKey) =>
      trackKeys(bookRatingKey).length;

  static Set<String> trackKeys(String bookRatingKey) =>
      record(bookRatingKey)?.doneKeys ?? {};

  static bool hasDownload(String bookRatingKey) =>
      trackKeys(bookRatingKey).isNotEmpty;

  /// Books with at least one file on the phone.
  static Set<String> booksWithDownloads() => {
        for (final rk in booksWithRecords())
          if (hasDownload(rk)) rk,
      };

  /// Books with a record of any kind: downloaded, queued, waiting, failed.
  static Set<String> booksWithRecords() => {
        for (final key in _box.keys)
          if (ServerScope.ratingKeyOf(key.toString()) case final rk?) rk,
      };

  /// Raw storage keys, prefixes included, all servers — see
  /// [BookmarkStore.rawKeys] for who is allowed to want this.
  static Set<String> rawKeys() => {for (final k in _box.keys) k.toString()};

  static Future<void> _write(String bookRatingKey, BookDownload record) =>
      _box.put(ServerScope.key(bookRatingKey), record.toMap());
}
