import 'dart:io';

import '../../core/book_status.dart';
import '../../core/download_state.dart';
import '../../core/local_library.dart';
import '../../core/plex/models/plex_book.dart';
import '../../core/storage/book_download_store.dart';
import '../../core/storage/completed_books_store.dart';
import '../../core/storage/download_store.dart';
import '../../core/utils/format.dart';
import 'download_notifier.dart';

/// The Downloads screen's rows (handoff 07), built from the stores and the
/// notifier's live state, apart from the widgets so they can be tested.

/// One book on the Downloads screen.
class DownloadRow {
  final String bookKey;

  /// Title and cover from the phone's own records; null when the book can't
  /// be named (shown as "Unknown book", never dropped: its files take room).
  final PlexBook? book;
  final BookDownloadState state;

  /// How much of it is on the phone, running files included (0..1).
  final double fraction;

  /// When it was last finished, for "finished 3 weeks ago"; null when it
  /// isn't finished now.
  final DateTime? finishedAt;

  const DownloadRow({
    required this.bookKey,
    required this.book,
    required this.state,
    required this.fraction,
    this.finishedAt,
  });

  String get title => book?.title ?? 'Unknown book';

  /// Under way: downloading, waiting, paused or failed. The rest (done, or
  /// part-downloaded with nothing asked for) are "On this phone".
  bool get inProgress => switch (state.kind) {
        BookDownloadKind.downloading ||
        BookDownloadKind.waiting ||
        BookDownloadKind.paused ||
        BookDownloadKind.failed =>
          true,
        _ => false,
      };
}

/// Every book with a download record, in progress first (in the order they
/// were asked for), then what's on the phone by title.
List<DownloadRow> downloadRows(DownloadState s) {
  final finished = finishedBookKeys();
  final rows = <DownloadRow>[];
  for (final key in BookDownloadStore.booksWithRecords()) {
    final state = liveBookDownloadState(key, s);
    if (state.kind == BookDownloadKind.none) continue;
    rows.add(DownloadRow(
      bookKey: key,
      book: localBook(key),
      state: state,
      fraction: downloadFraction([key], s) ?? 0,
      finishedAt:
          finished.contains(key) ? CompletedBooksStore.lastCompletion(key) : null,
    ));
  }
  int added(DownloadRow r) =>
      BookDownloadStore.record(r.bookKey)?.addedAtMs ?? 0;
  rows.sort((a, b) {
    if (a.inProgress != b.inProgress) return a.inProgress ? -1 : 1;
    if (a.inProgress) return added(a).compareTo(added(b));
    return a.title.toLowerCase().compareTo(b.title.toLowerCase());
  });
  return rows;
}

/// The bytes of the book's files on the phone, from the files themselves.
/// Async stats: this runs over every downloaded file on the UI isolate.
Future<int> downloadedBytesOnDisk(String bookKey) async {
  var size = 0;
  for (final key in BookDownloadStore.trackKeys(bookKey)) {
    final path = DownloadStore.getPath(key);
    if (path == null) continue;
    final stat = await File(path).stat();
    if (stat.type != FileSystemEntityType.notFound) size += stat.size;
  }
  return size;
}

/// A row's one caption: "1.2 of 1.5 GB · 9 of 14 files", "Waiting for
/// Wi-Fi · 0 of 410 MB", "612 MB · finished 3 weeks ago".
///
/// [diskBytes] is what the book's files take on the phone, for books on it;
/// sizes under way come from the server's file sizes.
String downloadCaption(DownloadRow r, {int? diskBytes, DateTime? now}) {
  final s = r.state;
  final files = s.totalFiles == null
      ? '${s.doneFiles} ${s.doneFiles == 1 ? 'file' : 'files'}'
      : '${s.doneFiles} of ${s.totalFiles} files';
  final total = s.totalBytes;
  final bytes = total == null
      ? null
      : '${_amount((r.fraction * total).round(), total)} of ${fmtBytes(total)}';
  return switch (s.kind) {
    BookDownloadKind.downloading => [?bytes, files].join(' · '),
    BookDownloadKind.waiting =>
      [waitingLabel(s.waitingFor!), bytes ?? files].join(' · '),
    BookDownloadKind.paused => 'Paused · $files',
    BookDownloadKind.failed =>
      '${s.failedFiles} ${s.failedFiles == 1 ? 'file' : 'files'} failed · $files',
    BookDownloadKind.partial => [
        if (diskBytes != null) fmtBytes(diskBytes),
        files,
      ].join(' · '),
    _ => [
        if (diskBytes != null) fmtBytes(diskBytes),
        if (r.finishedAt case final at?)
          'finished ${fmtAgo(at, now ?? DateTime.now())}',
      ].join(' · '),
  };
}

/// [bytes] in [total]'s unit, without it: "1.2" of "1.50 GB", "0" of
/// "410 MB", so the two read as one figure.
String _amount(int bytes, int total) {
  const mb = 1024 * 1024, gb = mb * 1024;
  if (total >= gb) return (bytes / gb).toStringAsFixed(bytes >= gb * 10 ? 0 : 1);
  if (total >= mb) return '${(bytes / mb).round()}';
  return fmtBytes(bytes);
}

/// How long ago [then] was, in calendar days: "today", "yesterday",
/// "5 days ago", "3 weeks ago", "4 months ago", "2 years ago".
String fmtAgo(DateTime then, DateTime now) {
  // Local midnights an hour apart across DST: round, never floor.
  final days = (DateTime(now.year, now.month, now.day)
              .difference(DateTime(then.year, then.month, then.day))
              .inHours /
          24)
      .round();
  if (days <= 0) return 'today';
  if (days == 1) return 'yesterday';
  if (days < 14) return '$days days ago';
  if (days < 60) return '${days ~/ 7} weeks ago';
  final months =
      (now.year - then.year) * 12 + now.month - then.month - (now.day < then.day ? 1 : 0);
  if (months < 12) return '${months < 2 ? 2 : months} months ago';
  final years = months ~/ 12;
  return years == 1 ? 'a year ago' : '$years years ago';
}
