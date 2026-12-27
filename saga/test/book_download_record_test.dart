import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:saga/core/download_state.dart';
import 'package:saga/core/storage/book_download_store.dart';
import 'package:saga/core/storage/settings_store.dart';

import 'helpers/hive_test_env.dart';

void main() {
  group('BookDownloadStore record', () {
    late Directory dir;

    Future<void> open() async {
      await SettingsStore.init(testEncKey);
      await BookDownloadStore.init(testEncKey);
    }

    Future<void> restart() async {
      await coldRestartHive();
      await open();
    }

    setUp(() async {
      dir = await startHiveTestEnv();
      await open();
    });
    tearDown(() => stopHiveTestEnv(dir));

    test('an entry from before 1.4.0 reads as its files done, no migration',
        () async {
      // What every earlier build wrote: the book's downloaded track keys.
      await Hive.box('book_downloads').put('10', ['11', '12']);
      await restart();

      expect(BookDownloadStore.trackKeys('10'), {'11', '12'});
      expect(BookDownloadStore.hasDownload('10'), isTrue);
      expect(BookDownloadStore.booksWithDownloads(), {'10'});
      expect(BookDownloadStore.record('10')!.intent, BookDownloadIntent.active);
      // Read only: the stored entry is still the old list.
      expect(Hive.box('book_downloads').get('10'), isA<List>());
    });

    test('the first write keeps an old entry\'s files and stores the new shape',
        () async {
      await Hive.box('book_downloads').put('10', ['11']);
      await restart();

      await BookDownloadStore.setFile('10', '12', FileDownloadStatus.queued);
      await restart();

      expect(Hive.box('book_downloads').get('10'), isA<Map>());
      final r = BookDownloadStore.record('10')!;
      expect(r.files['11']!.status, FileDownloadStatus.done);
      expect(r.files['12']!.status, FileDownloadStatus.queued);
      expect(BookDownloadStore.trackKeys('10'), {'11'});
    });

    test('every field survives a cold restart', () async {
      await BookDownloadStore.setFile('10', '11', FileDownloadStatus.done);
      await BookDownloadStore.setFile('10', '12', FileDownloadStatus.failed,
          error: 'HTTP 404');
      await BookDownloadStore.setFile(
          '10', '13', FileDownloadStatus.waitingWifi);
      await BookDownloadStore.setIntent('10', BookDownloadIntent.paused);
      await restart();

      final r = BookDownloadStore.record('10')!;
      expect(r.intent, BookDownloadIntent.paused);
      expect(r.addedAtMs, isNotNull);
      expect(r.files['11']!.status, FileDownloadStatus.done);
      expect(r.files['12']!.status, FileDownloadStatus.failed);
      expect(r.files['12']!.error, 'HTTP 404');
      expect(r.files['13']!.status, FileDownloadStatus.waitingWifi);
    });

    test('a book with only queued files has a record but no download',
        () async {
      await BookDownloadStore.setFile('10', '11', FileDownloadStatus.queued);
      await BookDownloadStore.setFile('20', '21', FileDownloadStatus.done);

      expect(BookDownloadStore.booksWithRecords(), {'10', '20'});
      expect(BookDownloadStore.booksWithDownloads(), {'20'});
      expect(BookDownloadStore.hasDownload('10'), isFalse);
      expect(BookDownloadStore.downloadedCount('10'), 0);
    });

    test('the record goes with its last file', () async {
      BookDownloadStore.recordDownload('10', '11');
      BookDownloadStore.recordDownload('10', '12');
      BookDownloadStore.removeDownload('10', '11');
      expect(BookDownloadStore.trackKeys('10'), {'12'});
      BookDownloadStore.removeDownload('10', '12');
      expect(BookDownloadStore.record('10'), isNull);
      expect(BookDownloadStore.booksWithRecords(), isEmpty);
    });

    test('a bad entry is skipped, never thrown', () async {
      final box = Hive.box('book_downloads');
      await box.put('1', 42);
      await box.put('2', {
        'intent': 'someday', // a newer build's intent
        'files': {
          'a': {'status': 'done'},
          'b': {'status': 'teleporting'}, // a newer build's status
          'c': 'done', // wrong type
          'd': {'status': 'failed', 'error': 7},
        },
        'addedAt': 'yesterday',
      });
      await box.put('3', ['x', 5, null]);
      await restart();

      expect(BookDownloadStore.record('1'), isNull);
      final r = BookDownloadStore.record('2')!;
      expect(r.intent, BookDownloadIntent.active);
      expect(r.files.keys, {'a', 'd'});
      expect(r.files['d']!.error, isNull);
      expect(r.addedAtMs, isNull);
      expect(BookDownloadStore.trackKeys('3'), {'x'});
      expect(BookDownloadStore.booksWithDownloads(), {'2', '3'});
    });
  });

  group('deriveBookDownloadState', () {
    BookDownload rec(Map<String, FileDownloadStatus> files,
            [BookDownloadIntent intent = BookDownloadIntent.active]) =>
        BookDownload(
            intent: intent,
            files: {for (final e in files.entries) e.key: FileDownload(e.value)});
    const d = FileDownloadStatus.done;
    const q = FileDownloadStatus.queued;
    const f = FileDownloadStatus.failed;
    List<({String key, int? bytes})> book(List<String> keys, [int? each = 100]) =>
        [for (final k in keys) (key: k, bytes: each)];

    BookDownloadKind kind(BookDownload? r, List<({String key, int? bytes})>? b) =>
        deriveBookDownloadState(r, b).kind;

    test('no record, or one being removed, is none', () {
      expect(kind(null, book(['1'])), BookDownloadKind.none);
      expect(kind(rec({'1': d}, BookDownloadIntent.cancelled), book(['1'])),
          BookDownloadKind.none);
    });

    test('done only when every file of the book is', () {
      expect(kind(rec({'1': d, '2': d}), book(['1', '2'])),
          BookDownloadKind.done);
      expect(kind(rec({'1': d}), book(['1', '2'])), BookDownloadKind.partial);
    });

    test('without the book\'s file list, any file counts as the book', () {
      expect(kind(rec({'1': d}), null), BookDownloadKind.done);
    });

    test('a file the server no longer lists doesn\'t complete the book', () {
      // Track keys reissued: the old file is on the phone, the book's files
      // are new keys.
      expect(kind(rec({'old': d}), book(['new'])), BookDownloadKind.none);
      expect(kind(rec({'old': d, 'new': d}), book(['new'])),
          BookDownloadKind.done);
    });

    test('active files win over waiting, waiting over failed', () {
      expect(kind(rec({'1': d, '2': q, '3': f}), book(['1', '2', '3'])),
          BookDownloadKind.downloading);
      expect(
          kind(rec({'1': FileDownloadStatus.waitingNetwork, '2': f}),
              book(['1', '2'])),
          BookDownloadKind.waiting);
      expect(kind(rec({'1': d, '2': f}), book(['1', '2'])),
          BookDownloadKind.failed);
    });

    test('waiting names the reason the user can act on first', () {
      final s = deriveBookDownloadState(
          rec({
            '1': FileDownloadStatus.waitingNetwork,
            '2': FileDownloadStatus.waitingStorage,
            '3': FileDownloadStatus.waitingWifi,
          }),
          book(['1', '2', '3']));
      expect(s.waitingFor, FileDownloadStatus.waitingStorage);
    });

    test('paused while files remain; a finished book stays done', () {
      expect(kind(rec({'1': d, '2': q}, BookDownloadIntent.paused),
          book(['1', '2'])), BookDownloadKind.paused);
      expect(kind(rec({'1': d}, BookDownloadIntent.paused), book(['1'])),
          BookDownloadKind.done);
    });

    test('counts and bytes', () {
      final s = deriveBookDownloadState(
          rec({'1': d, '2': d, '3': q, '4': f}), book(['1', '2', '3', '4', '5']));
      expect(s.doneFiles, 2);
      expect(s.totalFiles, 5);
      expect(s.failedFiles, 1);
      expect(s.doneBytes, 200);
      expect(s.totalBytes, 500);
    });

    test('no byte figures when any file\'s size is unknown', () {
      final s = deriveBookDownloadState(
          rec({'1': d}), [(key: '1', bytes: 100), (key: '2', bytes: null)]);
      expect(s.doneBytes, isNull);
      expect(s.totalBytes, isNull);
      expect(s.doneFiles, 1);
    });
  });
}
