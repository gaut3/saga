/// What a source says about one audio file, for the file details sheet.
///
/// Source-neutral: Plex fills it from a track's metadata today; Audiobookshelf
/// reports the same things for its audio files, and a file on the phone can be
/// read for them. Every field is optional, since no source reports them all.
class AudioFileDetails {
  /// The file's name, without the server's folders.
  final String? fileName;
  final String? container;
  final String? codec;
  final String? profile;
  final int? channels;
  final int? sampleRateHz;
  final int? bitrateKbps;
  final int? sizeBytes;
  final int? durationMs;

  const AudioFileDetails({
    this.fileName,
    this.container,
    this.codec,
    this.profile,
    this.channels,
    this.sampleRateHz,
    this.bitrateKbps,
    this.sizeBytes,
    this.durationMs,
  });

  /// "AAC-LC · mono · 96 kHz · 131 kbps", leaving out what isn't known.
  String get audioLine => [
        if (codec != null)
          profile != null && profile!.isNotEmpty
              ? '${codec!.toUpperCase()}-${profile!.toUpperCase()}'
              : codec!.toUpperCase(),
        if (channels != null)
          switch (channels!) {
            1 => 'mono',
            2 => 'stereo',
            final n => '$n channels',
          },
        if (sampleRateHz != null) fmtSampleRate(sampleRateHz!),
        if (bitrateKbps != null) '$bitrateKbps kbps',
      ].join(' · ');
}

/// 96000 → "96 kHz", 44100 → "44.1 kHz", 22050 → "22.05 kHz".
String fmtSampleRate(int hz) {
  final khz = hz / 1000;
  var s = khz.toStringAsFixed(2);
  s = s.replaceFirst(RegExp(r'\.?0+$'), '');
  return '$s kHz';
}
