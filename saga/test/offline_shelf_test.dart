import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saga/core/local_library.dart';
import 'package:saga/core/plex/models/plex_track.dart';
import 'package:saga/core/storage/book_download_store.dart';
import 'package:saga/core/storage/book_metadata_store.dart';
import 'package:saga/core/storage/bookmark_store.dart';
import 'package:saga/core/storage/settings_store.dart';
import 'package:saga/core/storage/track_cache_store.dart';

import 'helpers/hive_test_env.dart';

void main() {
  late Directory dir;
  setUp(() async {
    dir = await startHiveTestEnv();
    await SettingsStore.init(testEncKey);
    await BookDownloadStore.init(testEncKey);
    await TrackCacheStore.init(testEncKey);
    await BookMetadataStore.init(testEncKey);
    await BookmarkStore.init(testEncKey);
  });
  tearDown(() => stopHiveTestEnv(dir));

  PlexTrack track(String key, String book, String author) => PlexTrack(
        ratingKey: key,
        key: '/library/metadata/$key',
        title: key,
        bookTitle: book,
        authorName: author,
        durationMs: 1000,
        index: 1,
        partKey: '/library/parts/$key/f.mp3',
      );

  /// A book of [files] tracks with the first [done] on the phone.
  Future<void> book(String key, String title, String author,
      {required int files, required int done}) async {
    await TrackCacheStore.save(key, [
      for (var i = 0; i < files; i++) track('$key$i', title, author),
    ]);
    for (var i = 0; i < done; i++) {
      BookDownloadStore.recordDownload(key, '$key$i');
    }
  }

  test('complete books first, then part-downloaded ones, each by title',
      () async {
    await book('1', 'Zebra', 'Ann', files: 2, done: 2);
    await book('2', 'Apple', 'Bo', files: 14, done: 9);
    await book('3', 'Mango', 'Cy', files: 1, done: 1);
    await book('4', 'Nothing', 'Di', files: 3, done: 0);

    final shelf = offlineShelf();
    expect(shelf.complete.map((b) => b.title), ['Mango', 'Zebra']);
    expect(shelf.partial.map((p) => p.$1.title), ['Apple']);
    expect(shelf.partial.single.$2.doneFiles, 9);
    expect(shelf.partial.single.$2.totalFiles, 14);
  });

  test('search matches title or author, any case', () async {
    await book('1', 'Dune', 'Frank Herbert', files: 1, done: 1);
    await book('2', 'Emma', 'Jane Austen', files: 2, done: 1);

    expect(offlineShelf(query: 'dun').complete.map((b) => b.title), ['Dune']);
    expect(offlineShelf(query: 'AUSTEN').partial.map((p) => p.$1.title),
        ['Emma']);
    final none = offlineShelf(query: 'zzz');
    expect(none.complete, isEmpty);
    expect(none.partial, isEmpty);
  });
}
