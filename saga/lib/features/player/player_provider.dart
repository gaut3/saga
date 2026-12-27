import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/audio/m4b_chapter_reader.dart';
import '../../core/cast/cast_service.dart';
import '../../core/diagnostics/app_log.dart';
import '../../core/plex/plex_client.dart';
import '../../core/providers.dart';
import '../../core/storage/book_metadata_store.dart';
import '../../core/storage/settings_store.dart';
import '../../shared/widgets/saga_toast.dart';
import 'book_launch.dart';
import 'download_notifier.dart';
import 'finished_downloads.dart';
import 'sync_prompt.dart';
import 'play_next.dart';
import 'player_service.dart';

export 'download_notifier.dart';

// Initialized in main.dart before runApp
AudioPlayerService? _serviceInstance;

final playerServiceProvider = Provider<AudioPlayerService>((ref) {
  final service = _serviceInstance!;
  service.onBookCompleted = () {
    ref.read(completionRevisionProvider.notifier).state++;
    final finished = service.currentBookRatingKey;
    if (finished != null) unawaited(noteFinishedDownload(finished));
    _maybeAutoAdvance(ref, service);
  };
  // The finished book's download goes when the player holds something else
  // (another book, or nothing after a dismissal), and once at startup for a
  // finish the process didn't outlive. See finished_downloads.dart.
  final loadedBookSub = service.mediaItem
      .map((_) => service.currentBookRatingKey)
      .distinct()
      .listen((_) => _sweepFinishedDownloads(ref, service));
  ref.onDispose(loadedBookSub.cancel);
  service.onBookmarkSaved = () {
    ref.read(bookmarkRevisionProvider.notifier).state++;
  };
  service.onHistoryRecorded = () {
    ref.read(historyRevisionProvider.notifier).state++;
  };
  // Sync rule 9, on the root overlay: an in-app play can be waiting on the
  // server from the player, Home or the book page.
  service.onSyncApplied = ({required serverMs, required undo}) {
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    showSyncAppliedToast(ctx, serverMs: serverMs, undo: () => undo());
  };
  service.onSyncAsk = (
      {required serverMs,
      required localMs,
      required finished,
      required startsOver}) async {
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return null;
    return showSyncAskSheet(ctx,
        serverMs: serverMs,
        localMs: localMs,
        finished: finished,
        startsOver: startsOver);
  };
  service.onSyncOffer = ({required serverMs, required hereMs}) async {
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return null;
    return showSyncOfferSheet(ctx, serverMs: serverMs, hereMs: hereMs);
  };
  service.onStreamError = (bookRatingKey, position) async {
    try {
      AppLog.log('playback',
          'auto-reload after stream error: book $bookRatingKey');
      final tracks = await ref.read(tracksProvider(bookRatingKey).future);
      if (tracks.isEmpty) return;
      // A streamed file died, often because the network changed under it
      // (leaving home), and the address it came from is the one that just
      // stopped answering. Reloading straight away went back to that address,
      // failed, and stayed paused. Re-check first: the same shared run as the
      // shell's network-change one, so the two arriving together cost one.
      // Not for a downloaded book, which the server has no part in.
      if (tracks.any((t) => PlexClient.localTrackPath(t) == null)) {
        await ref.read(recheckServerProvider)('stream error');
      }
      await startBook(
        service: service,
        bookRatingKey: bookRatingKey,
        tracks: tracks,
        // The live position captured when the stream died, which is fresher
        // than the saved one; no rewind, because no time has passed. Falls
        // back to the saved position if the error arrived before one existed.
        from: position != null
            ? BookStartPoint.atTrack(position.trackRatingKey,
                positionMs: position.positionMs)
            : const BookStartPoint.resume(),
        isAutoReload: true,
      );
    } catch (e) {
      // Server still unreachable — player stays paused, user can retry manually
      AppLog.log('playback', 'auto-reload failed: $e');
    }
  };
  return service;
});

void setPlayerServiceInstance(AudioPlayerService s) {
  _serviceInstance = s;
}

/// The Cast bridge, owned by the audio handler: casting is a target the
/// handler routes every control to, and the handler has to own it in a
/// headless engine (widget, headset, car) that never builds providers. The
/// position writeback lives there too, in its session-end path.
final castServiceProvider = Provider<CastService>((ref) {
  return ref.read(playerServiceProvider).cast;
});

/// Seconds the finished panel counts down before the next book starts.
Future<void> _sweepFinishedDownloads(
    Ref ref, AudioPlayerService service) async {
  try {
    final removed = await sweepFinishedDownloads(
      loadedBook: service.currentBookRatingKey,
      delete: ref.read(downloadNotifierProvider.notifier).deleteBookByKeys,
    );
    if (removed.isEmpty) return;
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final title = removed.length == 1
        ? BookMetadataStore.load(removed.single)?.title
        : null;
    showSagaToast(
        ctx,
        removed.length > 1
            ? 'Removed the downloads of ${removed.length} finished books'
            : 'Removed the download of ${title ?? 'a finished book'}');
  } catch (e) {
    AppLog.log('download', 'finished-download sweep failed: $e');
  }
}

const _kAutoAdvanceSeconds = 5;

/// Starts the next book in the collection when one finishes, if the user has
/// opted in.
///
/// This lives here rather than in the finished panel because the panel only
/// exists while `PlayerScreen` is on screen — and books usually finish with the
/// phone in a pocket. Completion is observed here, so the decision is too.
///
/// The 5-second countdown is the escape hatch for the case where the user *is*
/// looking: the panel renders it with a Cancel. With the screen off it just
/// elapses.
void _maybeAutoAdvance(Ref ref, AudioPlayerService service) {
  if (!SettingsStore.autoPlayNextBook) return;
  final bookKey = service.currentBookRatingKey;
  if (bookKey == null) return;

  Future<void>(() async {
    try {
      final libraryKey = await ref.read(activeLibraryKeyProvider.future);
      if (libraryKey == null) return;
      // Only resolves for books in a user-made collection — there's no
      // Plex-metadata series fallback yet. The setting's subtitle says so.
      final next =
          await ref.read(nextInSeriesProvider('$libraryKey|$bookKey').future);
      if (next == null) return;
      // The user may have acted while the lookup was in flight: dismissed the
      // finished panel (its X clears justFinishedBook), started another book,
      // or hit play to hear this one again (both routes go through loadBook,
      // which clears it and cancels any armed advance). Deliberately no
      // `playing` check here: just_audio keeps playing=true through completion
      // until the concurrent stop() lands, and a cache-warm lookup reliably
      // won that race — the old check read the completion transient as "user
      // pressed play" and silently killed exactly the countdowns the user was
      // watching (warm caches and a watched screen arrive together).
      if (service.justFinishedBook.value != bookKey) return;
      if (service.currentBookRatingKey != bookKey) return;

      service.scheduleAutoAdvance(_kAutoAdvanceSeconds, () async {
        AppLog.log('playback', 'auto-advancing to ${next.$2.ratingKey}');
        final ok = await playNextBook(
          service: service,
          book: next.$2,
          loadTracks: (key) => ref.read(tracksProvider(key).future),
        );
        if (!ok) {
          // The finished panel shows this where the countdown was — when it's
          // still up. A failure inside the load itself dismisses the panel
          // first (any load clears the finished state), so say it on the root
          // overlay as well; otherwise the countdown just vanished.
          service.autoAdvanceFailed.value = next.$2.ratingKey;
          final ctx = rootNavigatorKey.currentContext;
          if (ctx != null && ctx.mounted) {
            showSagaToast(
                ctx,
                'Couldn\'t start the next book — is the server reachable?',
                isError: true);
          }
        }
      });
    } catch (e) {
      AppLog.log('playback', 'auto-advance lookup failed: $e');
    }
  });
}

// ── Download notifier: download_notifier.dart (exported above) ──────────────

/// Emits the ratingKey of the book actively playing, or null when paused/stopped.
final nowPlayingKeyProvider = StreamProvider<String?>((ref) async* {
  final service = ref.watch(playerServiceProvider);
  await for (final state in service.playbackState.stream) {
    yield state.playing ? service.currentBookRatingKey : null;
  }
});

// ── Sleep timer ───────────────────────────────────────────────────────────────

typedef _PlaybackPhase = ({bool playing, AudioProcessingState processing});

/// Said when [SleepTimerNotifier.setEndOfChapter] refuses — one wording for
/// both places that set it.
const kEndOfChapterUnknownMessage =
    'Chapter length isn\'t known yet — try again in a moment.';

/// A sleep countdown's time left after a step of [delta]: never under a
/// minute (a step down must not be a cancel, or an instant pause) and never
/// over [kMaxSleepTimer].
Duration adjustedSleepRemaining(Duration remaining, Duration delta) {
  final next = remaining + delta;
  if (next < kMinSleepTimer) return kMinSleepTimer;
  if (next > kMaxSleepTimer) return kMaxSleepTimer;
  return next;
}

const kMinSleepTimer = Duration(minutes: 1);
const kMaxSleepTimer = Duration(hours: 3);

class SleepTimerNotifier extends StateNotifier<DateTime?> {
  // Fade the last moments of the countdown instead of cutting mid-sentence.
  // Floor of 0.05 rather than 0: the pause lands before silence, and a true
  // zero would trip loadBook's stray-mute restore if a book loaded mid-fade.
  static const _fadeWindow = Duration(seconds: 15);

  // How long a finished book's frozen countdown waits for playback to resume
  // (auto-advance: lookup + 5 s countdown + load) before ending for real.
  static const _completionGrace = Duration(seconds: 30);

  Timer? _timer;
  Timer? _fadeTicker;
  Timer? _graceTimer;
  bool _faded = false;
  // The window the fade actually spans: `min(countdown, _fadeWindow)`, so an
  // end-of-chapter countdown shorter than 15 s ramps smoothly from full
  // volume instead of jumping to a mid-fade level on its first tick.
  Duration _fadeBase = _fadeWindow;
  StreamSubscription<_PlaybackPhase>? _playbackSub;
  StreamSubscription<MediaItem?>? _mediaSub;
  // End-of-chapter mode: what the target was computed from, so a seek or
  // speed change can recompute it. Null for a fixed-length timer.
  ({String? bookKey, List<M4bChapter>? chapters})? _chapterMode;
  int? _presetMinutes;
  List<StreamSubscription<Object?>> _retargetSubs = const [];
  final AudioPlayerService _service;

  // Set while playback is paused mid-countdown: the frozen time remaining, so
  // the timer measures *listening* time, not wall-clock. Restored on resume.
  Duration? _pausedRemaining;

  SleepTimerNotifier(this._service) : super(null);

  void set(Duration duration) {
    _cancelAll();
    _service.logSleepTimer();
    _presetMinutes = duration.inMinutes;
    _arm(duration);
    _watchPlayback();
  }

  /// The length a running timer was set with, until [adjust] moves it off
  /// that; null for end of chapter. What the sheet marks as chosen.
  int? get presetMinutes => state == null ? null : _presetMinutes;

  bool get isEndOfChapter => state != null && _chapterMode != null;

  /// Moves a running timed countdown by [delta], at once. Nothing for an
  /// end-of-chapter timer: its end is the chapter's, not a length to tune.
  void adjust(Duration delta) {
    if (state == null || _chapterMode != null) return;
    final r = remaining;
    if (r == null) return;
    final next = adjustedSleepRemaining(r, delta);
    _presetMinutes = null;
    // Stepping up out of the fade must bring the volume back (see _retarget).
    _restoreVolume();
    if (_pausedRemaining != null) {
      // Frozen (paused): resuming re-arms with this.
      _pausedRemaining = next;
      _fadeBase = next < _fadeWindow ? next : _fadeWindow;
      // The end time means nothing while frozen ([remaining] reads the
      // frozen value); set anyway so watchers redraw.
      state = DateTime.now().add(next);
      return;
    }
    _arm(next);
  }

  /// Pauses at the end of the current chapter/track. Returns false — leaving
  /// any running timer alone — when the end can't be known: neither the
  /// player nor the track's metadata has a length. This used to arm an
  /// arbitrary 60 s countdown instead, pausing mid-chapter.
  ///
  /// For M4B single-file books pass [m4bChapters] so the timer fires at the
  /// next chapter boundary; for multi-track books leave it null and the timer
  /// fires when the current track finishes.
  ///
  /// The countdown follows the audio, not the clock it was set by: a seek
  /// (scrubber, skip buttons, chapter tap, undo) or a speed change re-targets
  /// it to the end of whichever chapter playback is now in. It used to be
  /// computed once, so seeking back paused mid-chapter and speeding up let
  /// half the next chapter play.
  bool setEndOfChapter({List<M4bChapter>? m4bChapters}) {
    final remaining = _endOfChapterRemaining(m4bChapters);
    if (remaining == null) return false;
    _cancelAll();
    if (remaining <= Duration.zero) {
      _service.pause();
      return true;
    }
    _service.logSleepTimer();
    _chapterMode = (
      bookKey: _service.currentBookRatingKey,
      chapters: m4bChapters,
    );
    _arm(remaining);
    _watchPlayback();
    _watchRetarget();
    return true;
  }

  /// Listening time to the end of the current chapter at the current speed,
  /// or null when that end isn't known.
  Duration? _endOfChapterRemaining(List<M4bChapter>? m4bChapters) {
    // The player's duration, else the track's own from Plex metadata (a
    // stream still buffering, or a TV, reports none), and refusing outright
    // left no way to set the timer at all.
    final durationMs = _service.currentTrackDurationMs;
    final positionMs = _service.trackPositionMs;

    int? targetMs;
    if (m4bChapters != null && m4bChapters.isNotEmpty) {
      // The first chapter starting after the current position. In the last
      // chapter there is none, and the target is the end of the file — not
      // "fire immediately" (the old orElse: () => last bug).
      final upcoming =
          m4bChapters.where((c) => c.start.inMilliseconds > positionMs);
      targetMs =
          upcoming.isNotEmpty ? upcoming.first.start.inMilliseconds : durationMs;
    } else {
      targetMs = durationMs;
    }
    if (targetMs == null) return null;

    final audioRemainingMs = (targetMs - positionMs).clamp(0, 1 << 31);
    final speed = _service.player.speed;
    return Duration(
        milliseconds:
            (speed > 0 ? audioRemainingMs / speed : audioRemainingMs).round());
  }

  /// Re-target an end-of-chapter countdown when the position or speed moves
  /// under it. Jumps the listener made, once landed ([AudioPlayerService.jumps])
  /// — not the automatic move to the next file, which *is* the chapter end in
  /// a multi-file book: re-targeting on it could beat the timer and push the
  /// pause a whole chapter on.
  void _watchRetarget() {
    for (final sub in _retargetSubs) {
      sub.cancel();
    }
    _retargetSubs = [
      _service.jumps.listen((_) => _retarget()),
      // skip(1): the speed stream replays its current value on listen.
      _service.player.speedStream.skip(1).listen((_) => _retarget()),
    ];
  }

  void _retarget() {
    final mode = _chapterMode;
    if (mode == null || state == null) return;
    // A different book is the completion handoff carrying the countdown into
    // the next book; its chapters aren't the ones this was set against.
    if (_service.currentBookRatingKey != mode.bookKey) return;
    final r = _endOfChapterRemaining(mode.chapters);
    if (r == null || r <= Duration.zero) return;
    // Jumping back out of a fade must bring the volume back: _arm keeps the
    // level, and the fade ticker only lowers it inside the new window — so it
    // stayed at the faded level for the whole re-targeted chapter.
    _restoreVolume();
    if (_pausedRemaining != null) {
      // Frozen (paused): resuming re-arms with this instead of the stale value.
      _pausedRemaining = r;
      _fadeBase = r < _fadeWindow ? r : _fadeWindow;
      return;
    }
    _arm(r);
  }

  void cancel() => _cancelAll();

  Duration? get remaining {
    if (_pausedRemaining != null) return _pausedRemaining;
    final end = state;
    if (end == null) return null;
    final r = end.difference(DateTime.now());
    return r.isNegative ? null : r;
  }

  /// (Re)starts the countdown for [remaining], scheduling the pause.
  ///
  /// [freshFadeBase] is false when reclaiming a frozen countdown (pause,
  /// completion handoff): the fade must span the window it was *armed* with.
  /// Recomputing it from the frozen remaining made the first tick after a
  /// mid-fade resume read `r ≈ base` — a jump back to full volume, then a
  /// second full fade, where 1.1.1 promised the fade picks up where it left
  /// off.
  void _arm(Duration remaining, {bool freshFadeBase = true}) {
    _timer?.cancel();
    _graceTimer?.cancel(); // resumed playback reclaims a completion-frozen timer
    _graceTimer = null;
    _pausedRemaining = null;
    if (freshFadeBase) {
      _fadeBase = remaining < _fadeWindow ? remaining : _fadeWindow;
    }
    state = DateTime.now().add(remaining);
    _timer = Timer(remaining, () async {
      // Volume is restored only after the pause, so the fade's tail never
      // jumps back to full volume while still audible.
      _cancelAll(restoreVolume: false);
      try {
        await _service.pause();
      } finally {
        // Restore even when the pause throws (Doze, recycled service) — a
        // throw here used to strand playback at the 5% fade floor, with the
        // book inaudible and no visible cause.
        _restoreVolume();
      }
    });
    _fadeTicker ??=
        Timer.periodic(const Duration(milliseconds: 500), (_) => _fadeTick());
  }

  /// Eases volume down over the countdown's final [_fadeBase]. Runs while
  /// the countdown is live (cancelled while frozen mid-pause) and is a no-op
  /// until the fade window begins.
  void _fadeTick() {
    final r = remaining;
    if (r == null || r > _fadeBase) return;
    _faded = true;
    _service.setFadeLevel(
        (r.inMilliseconds / _fadeBase.inMilliseconds).clamp(0.05, 1.0));
  }

  void _restoreVolume() {
    if (!_faded) return;
    _faded = false;
    _service.setFadeLevel(1.0);
  }

  /// Pauses the countdown when playback pauses and resumes it when playback
  /// resumes, so the timer can't fire while paused or drift after an
  /// interruption. The countdown then measures listening time, not wall time.
  /// Ends the timer outright when playback ends, which pausing can't be told
  /// apart from otherwise.
  void _watchPlayback() {
    _playbackSub?.cancel();
    _playbackSub = _service.playbackState
        .map((s) => (playing: s.playing, processing: s.processingState))
        .distinct()
        .listen((phase) {
      if (state == null) return; // no active timer
      // `idle` is deliberately NOT an end signal here: every loadBook
      // broadcasts one transient idle (setAudioSource emits it synchronously
      // at its top), so cancelling on idle silently killed an armed timer on
      // chapter taps and stream-error auto-reloads — and the book then played
      // all night. The user-stop case is covered by the mediaItem
      // subscription below.
      if (phase.processing == AudioProcessingState.completed) {
        // The book finished. If auto-advance (or the user, straight off the
        // finished panel) rolls into another book, the countdown must survive
        // into it — pausing whatever is playing at bedtime is the feature's
        // whole job, and completion is exactly where it used to die: the
        // cancel here always beat the advance, whose lookup and 5 s countdown
        // are still ahead (first 1.1.2 dogfood night). But cancelling is
        // still needed eventually — armed forever, the timer ambushed a
        // listen hours later. Can't tell the two apart synchronously, so:
        // freeze like a pause, let resumed playback reclaim the countdown
        // (the playing branch below), and end it if silence outlasts the
        // grace — nothing followed the finish.
        if (_pausedRemaining == null) {
          _pausedRemaining = remaining;
          _timer?.cancel();
          _timer = null;
          _fadeTicker?.cancel();
          _fadeTicker = null;
        }
        _graceTimer?.cancel();
        _graceTimer = Timer(_completionGrace, () {
          if (state != null) _cancelAll();
        });
        return;
      }
      final playing = phase.playing;
      if (!playing && _pausedRemaining == null) {
        _pausedRemaining = remaining; // freeze
        _timer?.cancel();
        _timer = null;
        // Nothing to fade while frozen — don't tick at 2 Hz for hours.
        _fadeTicker?.cancel();
        _fadeTicker = null;
      } else if (playing && _pausedRemaining != null) {
        final r = _pausedRemaining!;
        if (r > Duration.zero) {
          // Resume (clears _pausedRemaining); the fade base survives so a
          // mid-fade pause picks the ramp back up at the level it left.
          _arm(r, freshFadeBase: false);
        } else {
          // The countdown hit zero in the same instant playback paused (a
          // Doze-delayed timer callback). Treat this resume as the expiry —
          // the frozen timer used to just evaporate here, leaving the moon
          // button claiming a timer that would never fire.
          _pausedRemaining = null;
          _cancelAll(restoreVolume: false);
          unawaited(_service.pause().whenComplete(_restoreVolume));
        }
      }
    }, onError: (Object e, StackTrace st) {
      AppLog.log('sleep-timer', 'playback watch error: $e');
    });
    // The user stopped the session (swipe-away → stopAndClear): broadcast as
    // a null mediaItem, which — unlike the processing state — can never be
    // confused with a load in flight (loadBook publishes the new book's
    // mediaItem before its transient idle).
    _mediaSub?.cancel();
    _mediaSub = _service.mediaItem.listen((item) {
      if (state == null) return;
      if (item == null) _cancelAll();
    });
  }

  void _cancelAll({bool restoreVolume = true}) {
    _timer?.cancel();
    _timer = null;
    _fadeTicker?.cancel();
    _fadeTicker = null;
    _graceTimer?.cancel();
    _graceTimer = null;
    _playbackSub?.cancel();
    _playbackSub = null;
    _mediaSub?.cancel();
    _mediaSub = null;
    for (final sub in _retargetSubs) {
      sub.cancel();
    }
    _retargetSubs = const [];
    _chapterMode = null;
    _presetMinutes = null;
    _pausedRemaining = null;
    state = null;
    if (restoreVolume) _restoreVolume();
  }

  @override
  void dispose() {
    _cancelAll();
    super.dispose();
  }
}

final sleepTimerProvider =
    StateNotifierProvider<SleepTimerNotifier, DateTime?>((ref) {
  return SleepTimerNotifier(ref.watch(playerServiceProvider));
});

// ── Playback speed ────────────────────────────────────────────────────────────

/// The speed the player is *actually* running at, read from the audio
/// service's own broadcast state — deliberately not a second copy of it.
///
/// Every path that changes speed (book load from Home / Browse / book detail,
/// the player's speed sheet, the Settings default, the auto-reload after a
/// stream error, and session restore after process death) goes through
/// [AudioPlayerService.setSpeed], which republishes `playbackState`. Deriving
/// the UI from that is what stops the two from drifting: the hand-maintained
/// mirror this replaced had six call sites that each had to remember to
/// update it, and session restore didn't — so a book restored from the media
/// notification played at its saved speed while the player screen showed the
/// default.
final playbackSpeedProvider = StreamProvider<double>((ref) {
  final service = ref.watch(playerServiceProvider);
  return service.playbackState.map((s) => s.speed).distinct();
});
