/// What Android's player has to hold in memory before an MP4 book plays.
///
/// Media3's Mp4Extractor reads the audio track's whole sample table and builds
/// four arrays with one entry per audio frame (offsets, sizes, timestamps,
/// flags; plus edited timestamps when the file has an edit list) before it
/// plays anything. A long book at a high sample rate runs the app out of heap
/// before the first second of audio. #34: 43 h at 96 kHz is 14.5 M frames,
/// which failed with OutOfMemoryError on a 256 MB heap (Pixel 9 Pro, S24 Ultra).
library;

/// The facts about a file's audio index, read from the file itself (so the
/// same for every source).
class AudioIndexFacts {
  /// Audio frames (AAC: 1,024 samples each) — one index entry apiece.
  final int frames;

  /// The audio track's timescale, which for audio is its sample rate.
  final int? sampleRate;

  /// Whether the index (`moov`) comes before the audio (`mdat`). A streamed
  /// book with its index at the end costs a seek to the end before it plays.
  final bool? indexAtFront;

  final int? fileBytes;

  const AudioIndexFacts({
    required this.frames,
    this.sampleRate,
    this.indexAtFront,
    this.fileBytes,
  });
}

/// Heap the player's index costs per frame. Measured, not derived: on the
/// Pixel 9 Pro a 43 h, 44.1 kHz book (6.68 M frames) left the Java heap at
/// 239 MB of 256 while playing, ~35 B a frame over a ~3 MB idle heap. The
/// arrays alone are 28 B; the rest is the sample table read whole and the
/// edit-list copy.
///
/// So every verdict is an estimate: the heap limit and the frame count are
/// real, this isn't. A file laid out differently (one frame per chunk, no
/// edit list) costs a few bytes more or less, and it belongs to Media3 1.4.1.
/// **Re-measure after a just_audio/Media3 bump**: make the pair
///   ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=$RATE:duration=155058"
///     -c:a aac -profile:a aac_low -ac 1 -b:a 24k out.m4a
/// at 96000 and 44100, put them on a Plex server, play each on a phone with a
/// 256 MB heap, and read `adb shell dumpsys meminfo com.gaut3.saga` (Java Heap)
/// while the 44.1 kHz one plays. The 96 kHz one must still fail with
/// OutOfMemoryError in the diagnostics log's `cause:`.
const int indexBytesPerFrame = 36;

/// Past this share of the heap the book still opened in testing, but leaves
/// too little for everything else the app holds while playing.
const double _tightShare = 0.75;

enum IndexFit {
  /// Comfortably within the heap.
  fits,

  /// Opens, but close to the limit: little room left while playing, and a
  /// phone with less memory may refuse it.
  tight,

  /// More than the heap Android gives the app: it won't open.
  tooLarge,
}

/// The heap [frames] will need, in bytes.
int audioIndexBytes(int frames) => frames * indexBytesPerFrame;

/// Whether a file with [frames] audio frames opens within [heapLimitBytes]
/// (the app's `Runtime.maxMemory()`). The one rule: the file details sheet
/// and anything else that warns go through here.
IndexFit audioIndexFits(int frames, int heapLimitBytes) {
  final need = audioIndexBytes(frames);
  if (need > heapLimitBytes) return IndexFit.tooLarge;
  if (need > heapLimitBytes * _tightShare) return IndexFit.tight;
  return IndexFit.fits;
}
