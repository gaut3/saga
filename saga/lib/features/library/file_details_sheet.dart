import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:saga_native/saga_native.dart';

import '../../core/audio/audio_file_details.dart';
import '../../core/audio/audio_index.dart';
import '../../core/plex/plex_client.dart';
import '../../core/providers.dart';
import '../../core/theme/saga_theme.dart';
import '../../core/utils/format.dart';
import '../../shared/widgets/saga_sheet.dart';

/// What a book's file is, and whether Android's player can open it.
///
/// Opened from the book's ⋯, and from the toast when a book wouldn't start
/// because the player ran out of memory ([failedTooLarge]): the toast has room
/// for a headline, this for the explanation (#34). The facts come from the
/// source (Plex today); the frame count from the file itself.
Future<void> showFileDetailsSheet(
  BuildContext context, {
  required String bookRatingKey,
  bool failedTooLarge = false,
}) {
  final bottomPad = MediaQuery.paddingOf(context).bottom;
  return showSagaSheet<void>(
    context,
    (_) => Padding(
      padding: EdgeInsets.only(bottom: bottomPad),
      child: _FileDetailsSheet(
          bookRatingKey: bookRatingKey, failedTooLarge: failedTooLarge),
    ),
  );
}

class _FileDetailsSheet extends ConsumerStatefulWidget {
  final String bookRatingKey;
  final bool failedTooLarge;

  const _FileDetailsSheet(
      {required this.bookRatingKey, required this.failedTooLarge});

  @override
  ConsumerState<_FileDetailsSheet> createState() => _FileDetailsSheetState();
}

class _FileDetailsSheetState extends ConsumerState<_FileDetailsSheet> {
  bool _loading = true;
  int _fileCount = 0;
  AudioFileDetails? _details;
  AudioIndexFacts? _index;
  int? _heapLimit;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final tracks =
          await ref.read(tracksProvider(widget.bookRatingKey).future);
      final first = tracks.isEmpty ? null : tracks.first;
      final api = ref.read(plexApiProvider);
      // A multi-file book's parts are short; only a single file can carry an
      // index too large to open.
      final url = first != null && tracks.length == 1
          ? PlexClient.instance.resolveTrackUrl(first)
          : null;
      final details = first == null
          ? Future<AudioFileDetails?>.value()
          : api
              .fetchFileDetails(first.ratingKey)
              .then<AudioFileDetails?>((d) => d, onError: (_) => null);
      final index = url == null
          ? Future<AudioIndexFacts?>.value()
          : readAudioIndex(url);
      final heap = SagaWidgetBridge.heapLimitBytes();
      _fileCount = tracks.length;
      _details = await details;
      _index = await index;
      _heapLimit = await heap;
    } catch (_) {
      // Whatever arrived is shown; the rest says it couldn't be read.
    }
    if (mounted) setState(() => _loading = false);
  }

  IndexFit? get _fit {
    final index = _index;
    final heap = _heapLimit;
    if (index == null || heap == null) return null;
    return audioIndexFits(index.frames, heap);
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(sagaThemeVariantProvider);
    final fit = _fit;
    final tooLarge = widget.failedTooLarge || fit == IndexFit.tooLarge;
    return SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SagaSheetTitle('File details'),
          if (tooLarge)
            _Warning(title: _tooLargeTitle, body: _tooLargeText())
          else if (fit == IndexFit.tight)
            _Warning(title: 'Close to the limit', body: _tightText()),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            )
          else
            ..._facts(),
        ],
      ),
    );
  }

  List<Widget> _facts() {
    final d = _details;
    final index = _index;
    if (d == null && index == null) {
      return [
        _Line('Couldn\'t read this book\'s file details. '
            'Is the server reachable?'),
      ];
    }
    final size = d?.sizeBytes ?? index?.fileBytes;
    final audio = d?.audioLine ?? '';
    final lengthAndSize = [
      if (d?.durationMs != null) fmtDuration(Duration(milliseconds: d!.durationMs!)),
      if (size != null) fmtBytes(size),
    ].join(' · ');
    return [
      if (_fileCount > 1)
        _Caption('File 1 of $_fileCount'),
      if (d?.fileName != null) _Line(d!.fileName!, strong: true),
      if (audio.isNotEmpty) _Line(audio),
      if (lengthAndSize.isNotEmpty) _Line(lengthAndSize),
      if (index != null)
        _Line([
          '${_frames(index.frames)} audio frames',
          if (index.indexAtFront != null)
            index.indexAtFront! ? 'index at the start' : 'index at the end',
        ].join(' · ')),
    ];
  }

  int? get _sampleRate => _index?.sampleRate ?? _details?.sampleRateHz;

  String _advice() {
    final rate = _sampleRate;
    final fix = rate != null && rate > 48000
        ? 'Re-encoding it at 44.1 kHz, or splitting it into parts'
        : 'Splitting it into parts, or re-encoding it at a lower sample rate';
    return '$fix, on your server fixes it. Saga can\'t change the file itself.';
  }

  /// The estimate's honesty line. The phone's limit and the frame count are
  /// real; the memory per frame is ours, measured once (audio_index.dart).
  static const _estimate = 'This is an estimate from the file\'s frame count '
      'and this phone\'s memory limit; close to the limit it can go either way.';

  String get _tooLargeTitle => widget.failedTooLarge
      ? 'Too large for Android\'s player'
      : 'Probably too large for Android\'s player';

  String _tooLargeText() {
    final index = _index;
    final heap = _heapLimit;
    // After a failed start this is what happened; from the frame count alone
    // it's a prediction, and says so.
    final happened = widget.failedTooLarge
        ? 'Android\'s player ran out of memory opening this file. '
        : '';
    if (index != null && heap != null) {
      return '${happened}Android\'s player indexes every audio frame before '
          'it plays. This file has ${_frames(index.frames)} frames, which need '
          'about ${_mb(audioIndexBytes(index.frames))} of memory, and Android '
          'gives Saga ${_mb(heap)}. ${_advice()}'
          '${widget.failedTooLarge ? '' : '\n\n$_estimate'}';
    }
    return 'Android\'s player ran out of memory reading this file\'s index, '
        'which lists every audio frame. A long book at a high sample rate '
        'needs more than Android gives an app. ${_advice()}';
  }

  String _tightText() {
    final index = _index!;
    return 'Android\'s player indexes every audio frame before it plays. '
        'This file\'s ${_frames(index.frames)} frames need about '
        '${_mb(audioIndexBytes(index.frames))} of the ${_mb(_heapLimit!)} '
        'Android gives Saga. It should open, but leaves little memory while '
        'it plays, and may not open on a phone with less. ${_advice()}'
        '\n\n$_estimate';
  }

  static String _frames(int n) => n >= 1000000
      ? '${(n / 1000000).toStringAsFixed(1)} million'
      : '$n';

  static String _mb(int bytes) => '${(bytes / (1024 * 1024)).round()} MB';
}

class _Warning extends StatelessWidget {
  final String title;
  final String body;

  const _Warning({required this.title, required this.body});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1, right: 12),
            child: Icon(Icons.warning_amber_rounded,
                color: SagaColors.accent, size: 22),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        color: SagaColors.fg,
                        fontSize: 15,
                        fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(body,
                    style: TextStyle(
                        color: SagaColors.fgMuted, fontSize: 14, height: 1.4)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Caption extends StatelessWidget {
  final String text;
  const _Caption(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: Text(text,
            style: TextStyle(color: SagaColors.fgSubtle, fontSize: 12)),
      );
}

class _Line extends StatelessWidget {
  final String text;
  final bool strong;
  const _Line(this.text, {this.strong = false});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 2),
        child: Text(text,
            style: TextStyle(
                color: strong ? SagaColors.fg : SagaColors.fgMuted,
                fontSize: 14,
                fontWeight: strong ? FontWeight.w600 : FontWeight.normal)),
      );
}
