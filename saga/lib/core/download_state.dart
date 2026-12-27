import 'storage/book_download_store.dart';
import 'storage/track_cache_store.dart';

/// A book's download as one answer, for every screen that shows it.
enum BookDownloadKind {
  /// Nothing on the phone and nothing asked for (or being removed).
  none,

  /// Some files on the phone, the rest not asked for: a chapter downloaded
  /// on its own, or files removed.
  partial,

  /// Files queued or downloading.
  downloading,

  /// Files held until something changes ([BookDownloadState.waitingFor]).
  waiting,

  /// Held by the user.
  paused,

  /// Files whose last try failed, and nothing else under way.
  failed,

  /// Every file of the book on the phone.
  done,
}

class BookDownloadState {
  final BookDownloadKind kind;

  /// The status the book is waiting on, when [kind] is `waiting`.
  final FileDownloadStatus? waitingFor;

  /// Files on the phone, of [totalFiles] the book has. Total is null when
  /// the book's file list isn't known (downloaded before the track cache).
  final int doneFiles;
  final int? totalFiles;
  final int failedFiles;

  /// Bytes on the phone and in the whole book, from the server's file sizes.
  /// Null when any file's size is unknown (a cache from before 1.4.0 until
  /// its next online fetch): no figure rather than a wrong one.
  final int? doneBytes;
  final int? totalBytes;

  const BookDownloadState({
    required this.kind,
    this.waitingFor,
    this.doneFiles = 0,
    this.totalFiles,
    this.failedFiles = 0,
    this.doneBytes,
    this.totalBytes,
  });

  static const none = BookDownloadState(kind: BookDownloadKind.none);

  bool get isDone => kind == BookDownloadKind.done;

  /// Some of the book on the phone, whatever else is going on.
  bool get hasFiles => doneFiles > 0;
}

/// Order a book's waiting files are reported in: the reason the user can
/// act on first.
const _waitingOrder = [
  FileDownloadStatus.waitingStorage,
  FileDownloadStatus.waitingWifi,
  FileDownloadStatus.waitingNetwork,
  FileDownloadStatus.waitingApp,
];

/// [bookRatingKey]'s download, read from its record and its file list.
///
/// The one place this is decided: Browse's badges, Book detail's Download
/// button, the offline shelf, Android Auto's downloaded mark and the
/// Downloads screen all ask here. Callers that need to rebuild watch
/// `downloadNotifierProvider`.
///
/// The book's files are the offline track cache's list. Only files on that
/// list count, so a file kept from before the server reissued its tracks
/// doesn't make the book look complete. Without a list (a book downloaded
/// before the cache existed, not yet backfilled), any file on the phone
/// counts as the whole book, as it always has.
BookDownloadState bookDownloadState(String bookRatingKey) =>
    deriveBookDownloadState(
      BookDownloadStore.record(bookRatingKey),
      TrackCacheStore.load(bookRatingKey)
          ?.map((t) => (key: t.ratingKey, bytes: t.partSize))
          .toList(),
    );

/// [bookDownloadState] on given inputs, for tests.
BookDownloadState deriveBookDownloadState(
    BookDownload? record, List<({String key, int? bytes})>? bookFiles) {
  if (record == null || record.intent == BookDownloadIntent.cancelled) {
    return BookDownloadState.none;
  }

  // The book's own files, or the record's when the list is unknown.
  final keys = bookFiles?.map((f) => f.key).toSet() ?? record.files.keys.toSet();
  final statuses = [
    for (final k in keys)
      if (record.files[k] case final f?) f.status,
  ];
  final done = statuses.where((s) => s == FileDownloadStatus.done).length;
  final failed = statuses.where((s) => s == FileDownloadStatus.failed).length;

  int? doneBytes, totalBytes;
  if (bookFiles != null && bookFiles.every((f) => f.bytes != null)) {
    totalBytes = 0;
    doneBytes = 0;
    for (final f in bookFiles) {
      totalBytes = totalBytes! + f.bytes!;
      if (record.files[f.key]?.status == FileDownloadStatus.done) {
        doneBytes = doneBytes! + f.bytes!;
      }
    }
  }

  BookDownloadState make(BookDownloadKind kind,
          {FileDownloadStatus? waitingFor}) =>
      BookDownloadState(
        kind: kind,
        waitingFor: waitingFor,
        doneFiles: done,
        totalFiles: bookFiles?.length,
        failedFiles: failed,
        doneBytes: doneBytes,
        totalBytes: totalBytes,
      );

  if (done > 0 && (bookFiles == null || done == bookFiles.length)) {
    return make(BookDownloadKind.done);
  }
  if (record.intent == BookDownloadIntent.paused &&
      statuses.any((s) => s != FileDownloadStatus.done)) {
    return make(BookDownloadKind.paused);
  }
  if (statuses.any((s) =>
      s == FileDownloadStatus.queued || s == FileDownloadStatus.downloading)) {
    return make(BookDownloadKind.downloading);
  }
  for (final w in _waitingOrder) {
    if (statuses.contains(w)) {
      return make(BookDownloadKind.waiting, waitingFor: w);
    }
  }
  if (failed > 0) return make(BookDownloadKind.failed);
  if (done > 0) return make(BookDownloadKind.partial);
  return BookDownloadState.none;
}

/// What a waiting book shows, on its Download button and in Downloads.
String waitingLabel(FileDownloadStatus waitingFor) => switch (waitingFor) {
      FileDownloadStatus.waitingWifi => 'Waiting for Wi-Fi',
      FileDownloadStatus.waitingStorage => 'Waiting for storage',
      FileDownloadStatus.waitingApp => 'Paused by Android',
      _ => 'Waiting for a network',
    };
