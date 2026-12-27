import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saga/core/download_state.dart';
import 'package:saga/core/plex/models/plex_track.dart';
import 'package:saga/core/storage/book_download_store.dart';
import 'package:saga/core/storage/book_metadata_store.dart';
import 'package:saga/core/storage/bookmark_store.dart';
import 'package:saga/core/storage/completed_books_store.dart';
import 'package:saga/core/storage/settings_store.dart';
import 'package:saga/core/storage/track_cache_store.dart';
import 'package:saga/features/player/download_notifier.dart';
import 'package:saga/features/player/download_overview.dart';

import 'helpers/hive_test_env.dart';

void main() {
  group('fmtAgo', () {
    final now = DateTime(2026, 12, 27, 15);
    test('days, weeks, months, years', () {
      expect(fmtAgo(DateTime(2026, 12, 27, 1), now), 'today');
      expect(fmtAgo(DateTime(2026, 12, 26, 23), now), 'yesterday');
      expect(fmtAgo(DateTime(2026, 12, 22), now), '5 days ago');
      expect(fmtAgo(DateTime(2026, 12, 6), now), '3 weeks ago');
      expect(fmtAgo(DateTime(2026, 8, 20), now), '4 months ago');
      expect(fmtAgo(DateTime(2025, 11, 1), now), 'a year ago');
      expect(fmtAgo(DateTime(2023, 1, 1), now), '3 years ago');
    });

    test('a DST change doesn\'t turn yesterday into today', () {
      // Europe's clocks went back on 25 Oct 2026: that day had 25 hours.
      expect(fmtAgo(DateTime(2026, 10, 25, 12), DateTime(2026, 10, 26, 0, 30)),
          'yesterday');
      expect(fmtAgo(DateTime(2026, 3, 28, 12), DateTime(2026, 3, 29, 23)),
          'yesterday');
    });
  });

  group('downloadCaption', () {
    DownloadRow row(BookDownloadState s,
            {double fraction = 0, DateTime? finishedAt}) =>
        DownloadRow(
            bookKey: '1',
            book: null,
            state: s,
            fraction: fraction,
            finishedAt: finishedAt);
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;

    test('under way: bytes in the total\'s unit, and files', () {
      expect(
          downloadCaption(row(
              const BookDownloadState(
                  kind: BookDownloadKind.downloading,
                  doneFiles: 9,
                  totalFiles: 14,
                  totalBytes: 3 * gb ~/ 2),
              fraction: 0.8)),
          '1.2 of 1.50 GB · 9 of 14 files');
    });

    test('waiting says what for, never failed', () {
      expect(
          downloadCaption(row(const BookDownloadState(
              kind: BookDownloadKind.waiting,
              waitingFor: FileDownloadStatus.waitingWifi,
              totalFiles: 3,
              totalBytes: 410 * mb))),
          'Waiting for Wi-Fi · 0 of 410 MB');
    });

    test('sizes unknown: files only', () {
      expect(
          downloadCaption(row(const BookDownloadState(
              kind: BookDownloadKind.downloading,
              doneFiles: 2,
              totalFiles: 5))),
          '2 of 5 files');
      expect(
          downloadCaption(row(const BookDownloadState(
              kind: BookDownloadKind.paused, doneFiles: 2, totalFiles: 5))),
          'Paused · 2 of 5 files');
      expect(
          downloadCaption(row(const BookDownloadState(
              kind: BookDownloadKind.failed,
              doneFiles: 2,
              totalFiles: 5,
              failedFiles: 1))),
          '1 file failed · 2 of 5 files');
    });

    test('on the phone: its size on disk, and when it was finished', () {
      final now = DateTime(2026, 12, 27);
      expect(
          downloadCaption(
              row(const BookDownloadState(
                      kind: BookDownloadKind.done, doneFiles: 3, totalFiles: 3),
                  finishedAt: DateTime(2026, 12, 6)),
              diskBytes: 612 * mb,
              now: now),
          '612 MB · finished 3 weeks ago');
      expect(
          downloadCaption(
              row(const BookDownloadState(
                  kind: BookDownloadKind.partial, doneFiles: 9, totalFiles: 14)),
              diskBytes: 612 * mb),
          '612 MB · 9 of 14 files');
    });
  });

  group('downloadRows', () {
    late Directory dir;
    setUp(() async {
      dir = await startHiveTestEnv();
      await SettingsStore.init(testEncKey);
      await BookDownloadStore.init(testEncKey);
      await TrackCacheStore.init(testEncKey);
      await BookMetadataStore.init(testEncKey);
      await BookmarkStore.init(testEncKey);
      await CompletedBooksStore.init(testEncKey);
    });
    tearDown(() => stopHiveTestEnv(dir));

    PlexTrack track(String key, String book) => PlexTrack(
          ratingKey: key,
          key: '/library/metadata/$key',
          title: key,
          bookTitle: book,
          durationMs: 1000,
          index: 1,
          partKey: '/library/parts/$key/f.mp3',
          partSize: 100,
        );

    Future<void> book(String key, String title,
        Map<String, FileDownloadStatus> files) async {
      await TrackCacheStore.save(
          key, [for (final f in files.keys) track(f, title)]);
      for (final e in files.entries) {
        await BookDownloadStore.setFile(key, e.key, e.value);
      }
    }

    test('in progress first, then the phone\'s books by title', () async {
      const d = FileDownloadStatus.done;
      await book('1', 'Zebra', {'11': d});
      await book('2', 'Apple', {'21': d, '22': d});
      await book('3', 'Waiting', {'31': FileDownloadStatus.waitingWifi});
      await book('4', 'Part', {'41': d, '42': FileDownloadStatus.failed});

      final rows = downloadRows(const DownloadState());
      expect(rows.map((r) => r.title).toList(),
          ['Waiting', 'Part', 'Apple', 'Zebra']);
      expect(rows.map((r) => r.inProgress).toList(),
          [true, true, false, false]);
    });

    test('a record left "downloading" with nothing running reads as paused',
        () async {
      await book('1', 'Book', {
        '11': FileDownloadStatus.done,
        '12': FileDownloadStatus.downloading,
      });
      expect(liveBookDownloadState('1', const DownloadState()).kind,
          BookDownloadKind.paused);
      expect(
          liveBookDownloadState(
                  '1', const DownloadState(progress: {'12': 0.3}))
              .kind,
          BookDownloadKind.downloading);
    });
  });
}
