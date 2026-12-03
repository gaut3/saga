import '../../audio/audio_file_details.dart';

/// One track's file facts from its full Plex record
/// (`/library/metadata/<track>`): `Media` carries the summary, its first
/// `Part` the file, and the part's audio `Stream` (streamType 2) the sample
/// rate and profile, which the list endpoints leave out.
///
/// Tolerant of every field being missing, a string, or a float: a partially
/// analysed item has most of them absent.
AudioFileDetails audioFileDetailsFromPlex(Map<String, dynamic> metadata) {
  final media = _firstMap(metadata['Media']);
  final part = _firstMap(media?['Part']);
  Map<String, dynamic>? audio;
  final streams = part?['Stream'];
  if (streams is List) {
    for (final s in streams) {
      if (s is Map && _int(s['streamType']) == 2) {
        audio = Map<String, dynamic>.from(s);
        break;
      }
    }
  }

  final file = part?['file'];
  return AudioFileDetails(
    fileName: file is String ? _baseName(file) : null,
    container: _str(part?['container']) ?? _str(media?['container']),
    codec: _str(audio?['codec']) ?? _str(media?['audioCodec']),
    profile: _str(audio?['profile']) ?? _str(media?['audioProfile']),
    channels: _int(audio?['channels']) ?? _int(media?['audioChannels']),
    sampleRateHz: _int(audio?['samplingRate']),
    bitrateKbps: _int(audio?['bitrate']) ?? _int(media?['bitrate']),
    sizeBytes: _int(part?['size']),
    durationMs: _int(part?['duration']) ?? _int(media?['duration']),
  );
}

Map<String, dynamic>? _firstMap(Object? list) {
  if (list is! List || list.isEmpty) return null;
  final first = list.first;
  return first is Map ? Map<String, dynamic>.from(first) : null;
}

String? _str(Object? v) => v is String && v.isNotEmpty ? v : null;

int? _int(Object? v) => switch (v) {
      final num n => n.toInt(),
      final String s => num.tryParse(s)?.toInt(),
      _ => null,
    };

/// Plex reports the path as the server sees it: `/` or `\` (a Windows server:
/// `D:\EBooks\…`).
String _baseName(String path) {
  final i = path.lastIndexOf(RegExp(r'[/\\]'));
  return i < 0 ? path : path.substring(i + 1);
}
