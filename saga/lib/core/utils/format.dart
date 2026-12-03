import 'date_math.dart';

String fmtDuration(Duration d, {bool alwaysShowHours = false}) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 || alwaysShowHours ? '$h:$m:$s' : '$m:$s';
}

/// A position in a book, always with the hour: `"0:48:49"`. [fmtDuration]
/// drops the hour under 60 minutes, which is fine on a scrubber but reads as
/// a time of day ("14:44") beside the clock times in a session list.
String fmtBookPositionMs(int ms) =>
    fmtDuration(Duration(milliseconds: ms < 0 ? 0 : ms), alwaysShowHours: true);

String fmtDurationMs(int? ms) {
  if (ms == null || ms <= 0) return '';
  final h = ms ~/ 3600000;
  final m = (ms % 3600000) ~/ 60000;
  if (h > 0 && m > 0) return '${h}h ${m}m';
  if (h > 0) return '${h}h';
  return '${m}m';
}

/// Listening time for the History and Home strips: "2h 5m", "45m", "<1m".
///
/// Distinct from [fmtDurationMs], which formats a book's *length* and returns
/// an empty string below a minute — for time actually listened, "<1m" is the
/// honest answer and blank is not. Home and History each carried a private
/// copy of this, character for character identical.
String fmtListenedMs(int ms) {
  final h = ms ~/ 3600000;
  final m = (ms % 3600000) ~/ 60000;
  if (h > 0) return '${h}h ${m}m';
  if (m > 0) return '${m}m';
  return '<1m';
}

String fmtTime(DateTime dt) =>
    '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

/// "Today" / "Yesterday" / "d/m/yyyy" for [dt].
///
/// Three screens had their own version. Two compared day counts, one compared
/// `today.subtract(const Duration(days: 1))` against a midnight value with `==`
/// — which on the two days a year the clocks change yields 23:00 of the day
/// before and matches nothing, quietly turning "Yesterday" into a bare date.
/// Calendar days come from [addDays], never from a [Duration].
String relativeDayLabel(DateTime dt, {DateTime? now}) {
  final day = dayOnly(dt);
  final today = dayOnly(now ?? DateTime.now());
  if (day == today) return 'Today';
  if (day == addDays(today, -1)) return 'Yesterday';
  return '${dt.day}/${dt.month}/${dt.year}';
}

/// Replaces the host of [uri] with bullets for privacy display.
/// Protocol and port remain visible so the tile still reads as "connected".
///
/// Built by hand: `Uri.replace(host: '••••')` percent-encodes the bullets,
/// and the tile read `https://%E2%80%A2%E2%80%A2…`.
String maskAddress(String uri) {
  try {
    final parsed = Uri.parse(uri);
    final port = parsed.hasPort ? ':${parsed.port}' : '';
    return '${parsed.scheme}://••••••••$port';
  } catch (_) {
    return '[address hidden]';
  }
}

/// A file size: "2.41 GB", "630 MB", "12 KB". Binary units, as Plex shows
/// them (its 2.41 GB is 2,590,000,000 bytes).
String fmtBytes(int bytes) {
  const kb = 1024, mb = kb * 1024, gb = mb * 1024;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
  if (bytes >= mb) return '${(bytes / mb).round()} MB';
  if (bytes >= kb) return '${(bytes / kb).round()} KB';
  return '$bytes B';
}
