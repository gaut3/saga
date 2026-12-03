import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saga/core/audio/audio_file_details.dart';
import 'package:saga/core/audio/audio_index.dart';
import 'package:saga/core/audio/m4b_chapter_reader.dart';
import 'package:saga/core/plex/models/plex_file_details.dart';
import 'package:saga/core/utils/format.dart';

/// #34: a 43 h, 96 kHz book (14.5 M frames) wouldn't open because Media3's
/// MP4 index ran Saga out of heap. These pin the frame count read from the
/// file, the rule that turns it into "will it open", and the facts the file
/// details sheet shows.

List<int> _u32(int v) =>
    [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF];

List<int> box(String type, List<int> payload) =>
    [..._u32(8 + payload.length), ...type.codeUnits, ...payload];

List<int> trak(String handler, {required int timescale, int frames = 0}) => box(
      'trak',
      box('mdia', [
        // mdhd v0: version+flags, created, modified, timescale, duration.
        ...box('mdhd', [..._u32(0), ..._u32(0), ..._u32(0), ..._u32(timescale), ..._u32(0)]),
        // hdlr: version+flags, pre_defined, handler type, reserved, name.
        ...box('hdlr', [..._u32(0), ..._u32(0), ...handler.codeUnits, ..._u32(0), ..._u32(0), ..._u32(0), 0]),
        ...box('minf', box('stbl', [
          ...box('stsd', _u32(0)),
          // stsz: version+flags, sample_size (0 = per-sample table), count.
          ...box('stsz', [..._u32(0), ..._u32(0), ..._u32(frames)]),
        ])),
      ]),
    );

Uint8List mp4({required bool moovFirst, int frames = 14536689}) {
  final ftyp = box('ftyp', 'M4A '.codeUnits);
  final mdat = box('mdat', List.filled(64, 0));
  final moov = box('moov', [
    // A chapter track first, as many m4b files have: the walk must pass it.
    ...trak('text', timescale: 1000, frames: 168),
    ...trak('soun', timescale: 96000, frames: frames),
  ]);
  return Uint8List.fromList(
      [...ftyp, ...(moovFirst ? [...moov, ...mdat] : [...mdat, ...moov])]);
}

/// A reader over [d] that records how much each read asked for.
(ByteRangeReader, List<int>) recording(Uint8List d) {
  final lengths = <int>[];
  Future<Uint8List?> read(int start, int length) async {
    lengths.add(length);
    if (start < 0 || start >= d.length || length <= 0) return null;
    final end = start + length;
    return Uint8List.sublistView(d, start, end > d.length ? d.length : end);
  }

  return (read, lengths);
}

void main() {
  group('audio index walk', () {
    test('counts the audio track\'s frames, not the chapter track\'s', () async {
      final d = mp4(moovFirst: false);
      final (read, _) = recording(d);
      final facts = await M4bChapterReader.audioIndexWithReader(read, d.length);
      expect(facts, isNotNull);
      expect(facts!.frames, 14536689);
      expect(facts.sampleRate, 96000);
      expect(facts.fileBytes, d.length);
    });

    test('says where the index sits', () async {
      for (final moovFirst in [true, false]) {
        final d = mp4(moovFirst: moovFirst);
        final (read, _) = recording(d);
        final facts =
            await M4bChapterReader.audioIndexWithReader(read, d.length);
        expect(facts!.indexAtFront, moovFirst);
      }
    });

    test('reads headers only, never a table', () async {
      // The whole point: stsz is 58 MB on #34's book. Box headers are 16
      // bytes, mdhd's head 32; nothing bigger may be asked for.
      final d = mp4(moovFirst: false);
      final (read, lengths) = recording(d);
      await M4bChapterReader.audioIndexWithReader(read, d.length);
      expect(lengths, everyElement(lessThanOrEqualTo(32)));
    });

    test('a file that is not an MP4 gives no facts', () async {
      final d = Uint8List.fromList([...'ID3'.codeUnits, ...List.filled(200, 7)]);
      final (read, _) = recording(d);
      expect(await M4bChapterReader.audioIndexWithReader(read, d.length),
          isNull);
    });
  });

  group('will it open (measured on a Pixel 9 Pro, 256 MB heap)', () {
    const pixelHeap = 256 * 1024 * 1024;

    test('43 h at 96 kHz is too large: it failed with OutOfMemoryError', () {
      expect(audioIndexFits(14536689, pixelHeap), IndexFit.tooLarge);
    });

    test('43 h at 44.1 kHz is tight: it opened with 17 MB of heap to spare',
        () {
      expect(audioIndexFits(6677792, pixelHeap), IndexFit.tight);
    });

    test('a 20 h book at 44.1 kHz fits', () {
      expect(audioIndexFits(3100000, pixelHeap), IndexFit.fits);
    });
  });

  test('Plex track metadata becomes file details', () {
    // Shaped like #34's Get Info: a Windows server path, Media summary, and
    // the audio stream carrying sample rate and profile.
    final d = audioFileDetailsFromPlex({
      'ratingKey': '289724',
      'Media': [
        {
          'audioCodec': 'aac',
          'audioChannels': 1,
          'bitrate': 131,
          'container': 'mp4',
          'duration': 155058000,
          'Part': [
            {
              'file': r'D:\EBooks\Zogarth\The Primal Hunter\Book 17.m4a',
              'size': 2590000000,
              'container': 'mp4',
              'Stream': [
                {'streamType': 1, 'codec': 'mjpeg'},
                {
                  'streamType': 2,
                  'codec': 'aac',
                  'channels': 1,
                  'bitrate': 131,
                  'samplingRate': 96000,
                  'profile': 'lc',
                },
              ],
            },
          ],
        },
      ],
    });
    expect(d.fileName, 'Book 17.m4a');
    expect(d.audioLine, 'AAC-LC · mono · 96 kHz · 131 kbps');
    expect(d.sizeBytes, 2590000000);
    expect(d.durationMs, 155058000);
  });

  test('a partly analysed Plex item still parses', () {
    final d = audioFileDetailsFromPlex({
      'Media': [
        {'audioCodec': 'mp3', 'bitrate': '64.0'}
      ]
    });
    expect(d.audioLine, 'MP3 · 64 kbps');
    expect(d.fileName, isNull);
    expect(audioFileDetailsFromPlex({}).audioLine, '');
  });

  test('sizes and sample rates read the way Plex shows them', () {
    expect(fmtBytes(2590000000), '2.41 GB');
    expect(fmtBytes(660428686), '630 MB');
    expect(fmtSampleRate(96000), '96 kHz');
    expect(fmtSampleRate(44100), '44.1 kHz');
    expect(fmtSampleRate(22050), '22.05 kHz');
  });
}
