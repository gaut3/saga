import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saga/core/plex/models/plex_track.dart';
import 'package:saga/core/storage/settings_store.dart';
import 'package:saga/core/storage/track_cache_store.dart';

import 'helpers/hive_test_env.dart';

void main() {
  group('PlexTrack toMap/fromMap', () {
    test('round-trips every field', () {
      const track = PlexTrack(
        ratingKey: '4711',
        key: '/library/metadata/4711',
        title: 'Kapittel 1 — Æresgjesten',
        bookTitle: 'En bok',
        authorName: 'Forfatter Navn',
        thumbPath: '/library/metadata/4700/thumb/123',
        durationMs: 3723000,
        index: 1,
        partKey: '/library/parts/999/file.m4b',
        partFile: '/data/books/file.m4b',
        partSize: 1610612736,
      );

      final restored = PlexTrack.fromMap(track.toMap());

      expect(restored.ratingKey, track.ratingKey);
      expect(restored.key, track.key);
      expect(restored.title, track.title);
      expect(restored.bookTitle, track.bookTitle);
      expect(restored.authorName, track.authorName);
      expect(restored.thumbPath, track.thumbPath);
      expect(restored.durationMs, track.durationMs);
      expect(restored.index, track.index);
      expect(restored.partKey, track.partKey);
      expect(restored.partFile, track.partFile);
      expect(restored.partSize, track.partSize);
    });

    test('round-trips null optionals', () {
      const track = PlexTrack(
        ratingKey: '1',
        key: '/library/metadata/1',
        title: 't',
        durationMs: 0,
        index: 0,
        partKey: '/parts/1',
      );

      final restored = PlexTrack.fromMap(track.toMap());

      expect(restored.bookTitle, isNull);
      expect(restored.authorName, isNull);
      expect(restored.thumbPath, isNull);
      expect(restored.partFile, isNull);
      expect(restored.partSize, isNull);
    });

    test('missing keys in a stored map fall back instead of throwing', () {
      final restored = PlexTrack.fromMap(const {});
      expect(restored.ratingKey, '');
      expect(restored.durationMs, 0);
      expect(restored.index, 0);
    });
  });

  group('PlexTrack.partSize', () {
    Map<String, dynamic> json(Object? size) => {
          'ratingKey': '4711',
          'key': '/library/metadata/4711',
          'title': 't',
          'Media': [
            {
              'Part': [
                {'key': '/library/parts/999/file.m4b', 'size': size},
              ],
            },
          ],
        };

    test('is read from Part.size', () {
      expect(PlexTrack.fromJson(json(734003200)).partSize, 734003200);
      // Some servers send numbers as floats or strings.
      expect(PlexTrack.fromJson(json(734003200.0)).partSize, 734003200);
      expect(PlexTrack.fromJson(json('734003200')).partSize, 734003200);
    });

    test('is null for a size that is missing or unusable', () {
      for (final bad in [null, 0, -5, 1.5, double.nan, double.infinity,
          'big', true, <int>[]]) {
        expect(PlexTrack.fromJson(json(bad)).partSize, isNull,
            reason: 'size $bad');
      }
      expect(PlexTrack.fromMap(const {'partSize': 'x'}).partSize, isNull);
      expect(PlexTrack.fromMap(const {'partSize': -1}).partSize, isNull);
    });
  });

  group('TrackCacheStore keeps partSize', () {
    late Directory dir;
    setUp(() async {
      dir = await startHiveTestEnv();
      await SettingsStore.init(testEncKey);
      await TrackCacheStore.init(testEncKey);
    });
    tearDown(() => stopHiveTestEnv(dir));

    PlexTrack track(String rk, int? size) => PlexTrack(
          ratingKey: rk,
          key: '/library/metadata/$rk',
          title: rk,
          durationMs: 1000,
          index: 1,
          partKey: '/library/parts/$rk/f.mp3',
          partSize: size,
        );

    test('across a cold restart, a big size included', () async {
      // Over 2^32, as a 43-hour 96 kHz book can be.
      await TrackCacheStore.save(
          'b', [track('1', 5000000000), track('2', null)]);
      await coldRestartHive();
      await SettingsStore.init(testEncKey);
      await TrackCacheStore.init(testEncKey);

      final tracks = TrackCacheStore.load('b')!;
      expect(tracks[0].partSize, 5000000000);
      expect(tracks[1].partSize, isNull);
    });

    test('a cache written before partSize existed reads as unknown', () async {
      final old = track('1', null).toMap()..remove('partSize');
      expect(PlexTrack.fromMap(old).partSize, isNull);
    });
  });
}
