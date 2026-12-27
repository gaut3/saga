import 'package:material_ui/material_ui.dart';
import '../../core/theme/saga_theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/audio/m4b_chapter_reader.dart';
import '../../core/book_progress.dart';
import '../../core/book_refresh.dart';
import '../../core/plex/models/plex_book.dart';
import '../../core/plex/models/plex_track.dart';
import '../../core/plex/plex_client.dart';
import '../../core/providers.dart';
import '../../shared/widgets/book_cover_image.dart';
import '../../shared/widgets/confirm_dialog.dart';
import '../../shared/widgets/header_tile.dart';
import '../../shared/widgets/meta_chip.dart';
import '../../shared/widgets/saga_sheet.dart';
import '../../shared/widgets/saga_toast.dart';
import 'effective_chapter_count.dart';
import 'file_details_sheet.dart';
import '../../core/storage/bookmark_store.dart';
import '../../core/storage/completed_books_store.dart';
import '../../core/storage/playback_log_store.dart';
import '../../core/storage/custom_collection_store.dart';
import '../../core/storage/want_to_read_store.dart';
import '../collections/collection_picker_sheet.dart';
import '../player/book_launch.dart';
import '../player/open_player.dart';
import '../../core/download_state.dart';
import '../player/player_provider.dart';
import '../player/sessions_sheet.dart';
import '../player/track_position_math.dart';
import '../../core/utils/format.dart';
import '../../core/utils/text_measure.dart';
import '../../shared/widgets/saga_mark.dart' show AnimatedSagaMark, SagaMarkState;
import '../../core/book_status.dart';

class BookDetailScreen extends ConsumerStatefulWidget {
  final PlexBook book;
  const BookDetailScreen({super.key, required this.book});

  @override
  ConsumerState<BookDetailScreen> createState() => _BookDetailScreenState();
}

class _BookDetailScreenState extends ConsumerState<BookDetailScreen> {
  // Deliberately no completed-state field: the player also writes completions
  // (a book playing to its end) while this screen can sit alive in the tab stack,
  // and a mirror captured at open time went stale — tapping the still-stale
  // "mark completed" appended a second completion for one listen. The build
  // reads the store, watching completionRevisionProvider for changes.
  late bool _isWanted;

  @override
  void initState() {
    super.initState();
    _isWanted = WantToReadStore.isWanted(widget.book.ratingKey);
  }

  Future<void> _toggleWantToRead() async {
    await WantToReadStore.toggle(widget.book.ratingKey);
    // Tap-then-back: the awaited write outlives the screen, and setState/ref
    // on the disposed State is a release-mode throw (swallowed by the zone,
    // so it just looked like nothing happened).
    if (!mounted) return;
    setState(() => _isWanted = WantToReadStore.isWanted(widget.book.ratingKey));
    ref.read(wantToReadRevisionProvider.notifier).state++;
  }

  Future<void> _toggleCompleted() async {
    // Read the store at tap time, not a field cached at screen open — see the
    // note on the state class.
    if (isBookFinished(widget.book.ratingKey)) {
      await CompletedBooksStore.markIncomplete(widget.book.ratingKey);
    } else {
      await recordBookFinished(
        ratingKey: widget.book.ratingKey,
        title: widget.book.title,
        thumbPath: widget.book.thumbPath,
      );
    }
    if (!mounted) return; // tap-then-back, as above
    ref.read(completionRevisionProvider.notifier).state++;
  }

  void _showAddToCollectionSheet(BuildContext context) {
    showCollectionPickerSheet(
      context,
      title: 'Add to collection',
      isSelected: (col) =>
          col.bookRatingKeys.contains(widget.book.ratingKey),
      onPick: (col) async {
        if (col.bookRatingKeys.contains(widget.book.ratingKey)) {
          await CustomCollectionStore.removeBook(
              col.id, widget.book.ratingKey);
        } else {
          await CustomCollectionStore.addBook(col.id, widget.book.ratingKey,
              coverThumbPath: widget.book.thumbPath);
        }
        if (!mounted) return; // sheet outlives a popped screen, as above
        ref.read(customCollectionRevisionProvider.notifier).state++;
      },
    );
  }

  /// The rare actions (the 2.0 spec's ⋯).
  void _showMoreSheet() {
    // The tab navigator's inset: system bar, nav bar and mini player.
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    showSagaSheet<void>(
      context,
      (ctx) => Padding(
        padding: EdgeInsets.only(bottom: bottomPad),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.refresh, color: SagaColors.fgMuted),
              title: const Text('Refresh from server'),
              subtitle: Text('Fetch this book\'s details and chapters again',
                  style: TextStyle(color: SagaColors.fgMuted)),
              onTap: () {
                Navigator.of(ctx).pop();
                _refreshFromServer();
              },
            ),
            ListTile(
              leading: Icon(Icons.info_outline, color: SagaColors.fgMuted),
              title: const Text('File details'),
              subtitle: Text('Format, size, and whether the phone can open it',
                  style: TextStyle(color: SagaColors.fgMuted)),
              onTap: () {
                Navigator.of(ctx).pop();
                showFileDetailsSheet(context,
                    bookRatingKey: widget.book.ratingKey);
              },
            ),
          ],
        ),
      ),
    );
  }

  bool _refreshing = false;

  Future<void> _refreshFromServer() async {
    if (_refreshing) return;
    _refreshing = true;
    // The container, not `ref`: reading a book's chapters from a stream takes
    // seconds, and the providers must drop their old values even if the
    // screen has been left by then.
    final container = ProviderScope.containerOf(context, listen: false);
    final api = ref.read(plexApiProvider);
    final key = widget.book.ratingKey;
    showSagaToast(context, 'Refreshing from your server…');
    final BookRefreshResult result;
    try {
      result = await refreshBook(
        bookRatingKey: key,
        fetchMetadata: api.fetchBookMetadataRaw,
        fetchTracks: api.fetchTracks,
        readChapters: (track) async {
          final url = PlexClient.instance.resolveTrackUrl(track);
          return url == null ? const [] : readEmbeddedChapters(url);
        },
      );
    } finally {
      _refreshing = false;
    }
    if (result != BookRefreshResult.unreachable) {
      container.invalidate(bookMetadataProvider(key));
      container.invalidate(tracksProvider(key));
      // The whole family: a track's entry is filed under its URL, which
      // differs between the stream and a download.
      container.invalidate(m4bChaptersProvider);
    }
    if (!mounted) return;
    switch (result) {
      case BookRefreshResult.unreachable:
        showSagaToast(context, "Couldn't reach your server. Nothing changed.",
            isError: true);
      case BookRefreshResult.refreshed:
        showSagaToast(context, 'Book refreshed');
      case BookRefreshResult.refreshedDownloaded:
        showSagaToast(
            context,
            'Book refreshed. Chapters come from the download: remove it and '
            'download again if the file changed.',
            duration: const Duration(seconds: 6));
    }
  }

  @override
  Widget build(BuildContext context) {
    // This screen lives pushed on a tab stack, which survives in the
    // IndexedStack while other tabs are visited — nothing rebuilds it from
    // above, so it watches theme changes itself (the project's standing rule
    // for exactly this situation).
    ref.watch(sagaThemeVariantProvider);
    // And the position: without this, the progress bar, "resume at" figure and
    // current-chapter highlight below froze at open-time values while the same
    // book's card on Home ticked along off the mini player.
    ref.watch(bookmarkRevisionProvider);
    // Completed-state is read fresh each build (the player writes completions
    // too); watching the revision is what makes that read re-run.
    ref.watch(completionRevisionProvider);
    final isCompleted = isBookFinished(widget.book.ratingKey);
    // The library listing is abbreviated — narrator and genre only exist on the
    // per-book record, fetched lazily the first time a book is opened. Until it
    // lands (or if it fails) this is the listing record unchanged.
    final book = enrichedBook(ref, widget.book);
    final tracksAsync = ref.watch(tracksProvider(book.ratingKey));
    final savedPosition = BookmarkStore.load(book.ratingKey);
    final sessionCount = PlaybackLogStore.getLog(book.ratingKey)
        .where((e) => e.type == 'play')
        .length;
    // Falls back to the length recorded in the saved position when Plex hasn't
    // reported one. This screen used to read Plex's field alone, so a book Home
    // was drawing a progress bar for showed neither a length nor a bar here.
    final bookLengthMs = bookTotalDurationMs(book, savedPosition);

    // Prefers M4B embedded chapters over Plex leafCount (which is always 1 for
    // a single M4B file regardless of how many chapters it holds).
    final chapterCount = effectiveChapterCount(ref, book);

    return Scaffold(
      backgroundColor: SagaColors.bg,
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            expandedHeight: 280,
            pinned: true,
            backgroundColor: SagaColors.surface,
            foregroundColor: SagaColors.fg,
            // No Material tint once content scrolls under: it turned the
            // collapsed bar a purple-grey that is no colour of the theme, and
            // the tiles, which are `surface`, stood out against it as blocks.
            surfaceTintColor: Colors.transparent,
            scrolledUnderElevation: 0,
            // Tiles, as on the player: expanded, both sit on the cover, where
            // a bare glyph in the theme's ink can vanish. Collapsed, the bar
            // is the same surface and they read as plain glyphs.
            leading: Center(
              child: HeaderTile(
                icon: Icons.arrow_back,
                label: 'Back',
                onTap: () => Navigator.of(context).maybePop(),
              ),
            ),
            actions: [
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Center(
                  child: HeaderTile(
                    icon: Icons.more_horiz,
                    label: 'More',
                    onTap: _showMoreSheet,
                  ),
                ),
              ),
            ],
            flexibleSpace: FlexibleSpaceBar(
              titlePadding: const EdgeInsetsDirectional.only(
                  start: 56, end: 62, bottom: 14),
              title: Text(
                book.title,
                style: const TextStyle(fontSize: 14),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              background: book.thumbPath != null
                  ? Stack(
                      fit: StackFit.expand,
                      children: [
                        BookCoverImage(
                            thumbPath: book.thumbPath,
                            cacheWidth: kCoverCacheWidthDetail,
                            letterboxed: true),
                        // Gradient scrim — stronger at the bottom where title sits
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Colors.black.withValues(alpha: 0.15),
                                Colors.black.withValues(alpha: 0.75),
                              ],
                              stops: const [0.4, 1.0],
                            ),
                          ),
                        ),
                      ],
                    )
                  : const CoverPlaceholder(),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (book.authorName != null)
                    Text(
                      book.authorName!,
                      style: TextStyle(
                          color: SagaColors.accentText,
                          fontSize: 15,
                          fontWeight: FontWeight.w500),
                    ),
                  // Who reads it matters as much as who wrote it, so it sits
                  // with the author rather than in the chip row.
                  if (book.narratorLabel != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      'Narrated by ${book.narratorLabel}',
                      style:
                          TextStyle(color: SagaColors.fgMuted, fontSize: 13),
                    ),
                  ],
                  const SizedBox(height: 8),

                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      ...bookMetaChips(book,
                          lengthMs: bookLengthMs, chapterCount: chapterCount),
                      if (CompletedBooksStore.completionCount(
                              book.ratingKey) >
                          0)
                        MetaChip(
                            Icons.replay_rounded,
                            'Listened ${CompletedBooksStore.completionCount(book.ratingKey)}×'),
                      GestureDetector(
                        onTap: _toggleWantToRead,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: _isWanted
                                ? SagaColors.amber.withValues(alpha: 0.15)
                                : SagaColors.surface,
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _isWanted
                                    ? Icons.star_rounded
                                    : Icons.star_border_rounded,
                                size: 12,
                                color: _isWanted
                                    ? SagaColors.amber
                                    : SagaColors.fgSubtle,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'Want to read',
                                style: TextStyle(
                                  color: _isWanted
                                      ? SagaColors.amber
                                      : SagaColors.fgMuted,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),

                  if (savedPosition != null && bookLengthMs != null) ...[
                    const SizedBox(height: 14),
                    // The book-absolute position, not the position within the
                    // current file: on a twenty-file book the per-track figure
                    // read as 2% while every other surface showed the truth.
                    _ProgressInfo(
                        positionMs: savedPosition.absolutePositionMs,
                        totalMs: bookLengthMs),
                  ],

                  if (book.summary != null &&
                      book.summary!.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    _ExpandableSummary(summary: book.summary!),
                  ],

                  const SizedBox(height: 16),

                  // Row 1: play buttons + compact completed toggle
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: tracksAsync.when(
                          loading: () => const SizedBox.shrink(),
                          error: (_, _) => const SizedBox.shrink(),
                          data: (tracks) => Row(
                            children: [
                              if (savedPosition != null) ...[
                                Expanded(
                                  child: ElevatedButton.icon(
                                    onPressed: () => _openPlayer(
                                      context,
                                      tracks,
                                      resume: true,
                                    ),
                                    icon: const Icon(Icons.play_arrow),
                                    label: const Text('Resume'),
                                    style: ElevatedButton.styleFrom(
                                      // Half-width filled button — accentDim.
                                      backgroundColor: SagaColors.accentDim,
                                      foregroundColor: SagaColors.accentFg,
                                      padding: const EdgeInsets.symmetric(
                                          vertical: 12),
                                      shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(10)),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              Expanded(
                                child: ElevatedButton.icon(
                                  onPressed: () =>
                                      _openPlayer(context, tracks),
                                  icon: Icon(isCompleted
                                      ? Icons.replay
                                      : savedPosition != null
                                          ? Icons.restart_alt
                                          : Icons.play_arrow),
                                  label: Text(isCompleted
                                      ? 'Listen again'
                                      : savedPosition != null
                                          ? 'From start'
                                          : 'Play'),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: savedPosition != null
                                        ? SagaColors.surfaceAlt
                                        : SagaColors.accentDim,
                                    foregroundColor: savedPosition != null
                                        ? SagaColors.fg
                                        : SagaColors.accentFg,
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 12),
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(10)),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        onPressed: _toggleCompleted,
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          padding:
                              const EdgeInsets.symmetric(horizontal: 14),
                          foregroundColor: isCompleted
                              ? SagaColors.fgMuted
                              : SagaColors.accent,
                          side: BorderSide(
                            color: isCompleted
                                ? SagaColors.fgSubtle
                                : SagaColors.accent,
                          ),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        child: Icon(
                          isCompleted
                              ? Icons.bookmark_remove_outlined
                              : Icons.bookmark_added_outlined,
                          size: 20,
                        ),
                      ),
                    ],
                  ),

                  const SizedBox(height: 8),

                  // Row 2: add to collection + want to read + download
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () =>
                              _showAddToCollectionSheet(context),
                          icon:
                              const Icon(Icons.folder_outlined, size: 18),
                          label: const Text('Collection'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: SagaColors.fgMuted,
                            side:
                                BorderSide(color: SagaColors.fgSubtle),
                            padding:
                                const EdgeInsets.symmetric(vertical: 10),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: tracksAsync.when(
                          loading: () => const SizedBox.shrink(),
                          error: (_, _) => const SizedBox.shrink(),
                          data: (tracks) => _DownloadBookButton(
                            book: book,
                            tracks: tracks,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 8, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Chapters',
                      style: TextStyle(
                        color: SagaColors.fgMuted,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  // Same count as the player's Sessions pill. Here too so a
                  // session can be found and resumed without starting the
                  // book first (GitHub #16).
                  if (sessionCount > 0)
                    TextButton.icon(
                      onPressed: () =>
                          showSessionsSheet(context, book.ratingKey),
                      style: TextButton.styleFrom(
                          foregroundColor: SagaColors.accentText),
                      icon: const Icon(Icons.history_rounded, size: 18),
                      label: Text('Sessions ($sessionCount)'),
                    ),
                ],
              ),
            ),
          ),
          tracksAsync.when(
            loading: () => SliverToBoxAdapter(
              child: Center(
                child: Padding(
                  padding: EdgeInsets.all(32),
                  child: CircularProgressIndicator(
                      color: SagaColors.accent),
                ),
              ),
            ),
            error: (_, _) => SliverToBoxAdapter(
              child: Center(
                child: Text('Could not load chapters',
                    style: const TextStyle(color: Colors.redAccent)),
              ),
            ),
            data: (tracks) => _ChapterListSliver(
              book: book,
              tracks: tracks,
              savedPosition: savedPosition,
            ),
          ),
          SliverPadding(padding: EdgeInsets.only(bottom: MediaQuery.of(context).padding.bottom + 16)),
        ],
      ),
    );
  }

  Future<void> _openPlayer(
    BuildContext context,
    List<PlexTrack> tracks, {
    bool resume = false,
  }) async {
    if (!context.mounted) return;
    // Shared helper: pushes the player, and takes it back down on failure —
    // the inline version left the *previous* book's player on screen behind
    // a 4-second toast when the launch failed.
    await openPlayerAndStart(
      context: context,
      service: ref.read(playerServiceProvider),
      bookRatingKey: widget.book.ratingKey,
      loadTracks: () async => tracks,
      from: resume
          ? const BookStartPoint.resume()
          : const BookStartPoint.beginning(),
    );
  }
}

// ── Download entire book button ───────────────────────────────────────────────

class _DownloadBookButton extends ConsumerWidget {
  final PlexBook book;
  final List<PlexTrack> tracks;

  const _DownloadBookButton({required this.book, required this.tracks});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (tracks.isEmpty) return const SizedBox.shrink();

    final downloadState = ref.watch(downloadNotifierProvider);
    final notifier = ref.read(downloadNotifierProvider.notifier);
    // The one answer every screen gives (download_state.dart), with one
    // guard: "downloading" also needs a file running now. A record left
    // "downloading" by a killed process is picked up at start, and until
    // then it reads as paused, not as a spinner nothing moves.
    final s = bookDownloadState(book.ratingKey);
    final running =
        tracks.any((t) => downloadState.progress.containsKey(t.ratingKey));
    final kind = s.kind == BookDownloadKind.downloading && !running
        ? BookDownloadKind.paused
        : s.kind;
    final fraction = downloadFraction([book.ratingKey], downloadState) ?? 0.0;
    final left = (s.totalFiles ?? tracks.length) - s.doneFiles;

    void download() => notifier.downloadBook(book.ratingKey, tracks);

    Future<void> remove() async {
      final confirmed = await confirmDialog(
        context,
        title: s.isDone ? 'Delete offline copy?' : 'Remove this download?',
        message: s.isDone
            ? 'Remove the downloaded audio from your device. '
                'You can download it again any time.'
            : 'Stop downloading, and remove the files already on your '
                'device. You can download it again any time.',
        confirmLabel: s.isDone ? 'Delete' : 'Remove',
        confirmColor: Colors.redAccent,
      );
      if (confirmed && context.mounted) {
        await notifier.deleteBook(book.ratingKey, tracks);
      }
    }

    // A download under way or part-done offers its two ways on (the
    // handoff's "icon row items toggle in place": no separate remove button).
    void choose(List<({IconData icon, String title, String? subtitle, VoidCallback onTap})> rows) {
      final bottomPad = MediaQuery.paddingOf(context).bottom;
      showSagaSheet<void>(
        context,
        (ctx) => Padding(
          padding: EdgeInsets.only(bottom: bottomPad),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final r in rows)
                ListTile(
                  leading: Icon(r.icon, color: SagaColors.fgMuted),
                  title: Text(r.title),
                  subtitle: r.subtitle == null
                      ? null
                      : Text(r.subtitle!,
                          style: TextStyle(color: SagaColors.fgMuted)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    r.onTap();
                  },
                ),
            ],
          ),
        ),
      );
    }

    final removeRow = (
      icon: Icons.delete_outline,
      title: s.isDone || s.hasFiles ? 'Remove download' : 'Cancel download',
      subtitle: s.hasFiles
          ? '${s.doneFiles} of ${s.totalFiles ?? tracks.length} files on this phone'
          : null,
      onTap: () => remove(),
    );

    final (String label, Widget icon, VoidCallback onPressed, bool accent, bool warn) =
        switch (kind) {
      BookDownloadKind.done => (
          'Downloaded',
          const Icon(Icons.download_done, size: 18),
          () => remove(),
          true,
          false,
        ),
      BookDownloadKind.downloading => (
          'Downloading ${(fraction * 100).round()}%…',
          AnimatedSagaMark(
              size: 18, state: SagaMarkState.downloading, progress: fraction),
          () => choose([
                (
                  icon: Icons.pause,
                  title: 'Pause',
                  subtitle: 'Keep what\'s downloaded and carry on later',
                  onTap: () => notifier.pauseBooks({book.ratingKey}),
                ),
                removeRow,
              ]),
          false,
          false,
        ),
      BookDownloadKind.waiting => (
          waitingLabel(s.waitingFor!),
          const Icon(Icons.hourglass_empty, size: 18),
          () => choose([
                (
                  icon: Icons.refresh,
                  title: 'Try again now',
                  subtitle: null,
                  onTap: download,
                ),
                removeRow,
              ]),
          false,
          false,
        ),
      BookDownloadKind.failed => (
          'Retry ${s.failedFiles} failed',
          const Icon(Icons.refresh, size: 18),
          download,
          false,
          true,
        ),
      BookDownloadKind.paused => (
          'Paused · $left ${left == 1 ? 'file' : 'files'} left',
          const Icon(Icons.pause, size: 18),
          () => choose([
                (
                  icon: Icons.download_outlined,
                  title: 'Carry on downloading',
                  subtitle: null,
                  onTap: download,
                ),
                removeRow,
              ]),
          false,
          false,
        ),
      BookDownloadKind.partial => (
          'Download the rest ($left)',
          const Icon(Icons.download_outlined, size: 18),
          () => choose([
                (
                  icon: Icons.download_outlined,
                  title: 'Download the rest',
                  subtitle: '$left ${left == 1 ? 'file' : 'files'} not on this phone',
                  onTap: download,
                ),
                removeRow,
              ]),
          false,
          false,
        ),
      BookDownloadKind.none => (
          'Download book',
          const Icon(Icons.download_outlined, size: 18),
          download,
          false,
          false,
        ),
    };

    final color = accent
        ? SagaColors.accent
        : warn
            ? Colors.orangeAccent
            : SagaColors.fgMuted;
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        onPressed: onPressed,
        icon: icon,
        label: Text(label),
        style: OutlinedButton.styleFrom(
          foregroundColor: color,
          side: BorderSide(
              color: accent
                  ? SagaColors.accent.withValues(alpha: 0.5)
                  : warn
                      ? Colors.orangeAccent
                      : SagaColors.border),
          padding: const EdgeInsets.symmetric(vertical: 10),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      ),
    );
  }
}

class _ProgressInfo extends StatelessWidget {
  final int positionMs;
  final int totalMs;
  const _ProgressInfo(
      {required this.positionMs, required this.totalMs});

  @override
  Widget build(BuildContext context) {
    final pct = (positionMs / totalMs).clamp(0.0, 1.0);
    final pctLabel = '${(pct * 100).round()}%';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(fmtDurationMs(positionMs),
                style: TextStyle(
                    color: SagaColors.fgMuted, fontSize: 12)),
            Text('$pctLabel · ${fmtDurationMs(totalMs - positionMs)} left',
                style: TextStyle(
                    color: SagaColors.fgSubtle, fontSize: 12)),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: pct,
            backgroundColor: SagaColors.surfaceAlt,
            valueColor: AlwaysStoppedAnimation<Color>(
                SagaColors.accent),
            minHeight: 4,
          ),
        ),
      ],
    );
  }
}

class _ExpandableSummary extends StatefulWidget {
  final String summary;
  const _ExpandableSummary({required this.summary});

  @override
  State<_ExpandableSummary> createState() => _ExpandableSummaryState();
}

class _ExpandableSummaryState extends State<_ExpandableSummary> {
  static const _collapsedLines = 3;

  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final style =
        TextStyle(color: SagaColors.fgMuted, fontSize: 14, height: 1.5);
    // Measured against the real maxWidth, not an assumed one — the whole reason
    // the toggle used to appear on summaries with nothing to expand.
    return LayoutBuilder(
      builder: (context, constraints) {
        final overflows = textOverflows(
          text: widget.summary,
          style: style,
          maxWidth: constraints.maxWidth,
          maxLines: _collapsedLines,
          textScaler: MediaQuery.textScalerOf(context),
        );
        return GestureDetector(
          onTap: overflows
              ? () => setState(() => _expanded = !_expanded)
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.summary,
                style: style,
                maxLines: _expanded ? null : _collapsedLines,
                overflow:
                    _expanded ? TextOverflow.visible : TextOverflow.ellipsis,
              ),
              if (overflows) ...[
                const SizedBox(height: 4),
                Text(
                  _expanded ? 'Show less' : 'Show more',
                  style: TextStyle(color: SagaColors.accentText, fontSize: 12),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

// ── Chapter list sliver ────────────────────────────────────────────────────────

class _ChapterListSliver extends ConsumerWidget {
  final PlexBook book;
  final List<PlexTrack> tracks;
  final BookPosition? savedPosition;

  const _ChapterListSliver({
    required this.book,
    required this.tracks,
    required this.savedPosition,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (tracks.length == 1) {
      final track = tracks[0];
      final m4bParam = PlexClient.instance.resolveM4bParam(track);

      if (m4bParam == null) return _plexList(context, ref);

      final chaptersAsync = ref.watch(m4bChaptersProvider(m4bParam));
      return chaptersAsync.when(
        loading: () => _plexList(context, ref),
        error: (_, _) => _plexList(context, ref),
        data: (chapters) => chapters.isNotEmpty
            ? _m4bList(context, ref, chapters)
            : _plexList(context, ref),
      );
    }
    return _plexList(context, ref);
  }

  Widget _m4bList(
      BuildContext context, WidgetRef ref, List<M4bChapter> chapters) {
    // Resolved once for the whole list rather than per row.
    final activeIdx = _activeChapterIndex(chapters);
    return SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, i) {
          final chapter = chapters[i];
          final active = i == activeIdx;
          return ListTile(
            leading: CircleAvatar(
              backgroundColor: active
                  ? SagaColors.accent
                  : SagaColors.surfaceAlt,
              child: Text('${i + 1}',
                  style: TextStyle(
                      color: active ? SagaColors.accentFg : SagaColors.fgMuted,
                      fontSize: 12)),
            ),
            title: Text(chapter.title,
                style: TextStyle(
                    color: active
                        ? SagaColors.accentText
                        : SagaColors.fg,
                    fontSize: 14)),
            subtitle: Text(fmtDuration(chapter.start),
                style: TextStyle(color: SagaColors.fgMuted)),
            onTap: () =>
                _openAt(context, ref, chapter.start.inMilliseconds),
          );
        },
        childCount: chapters.length,
      ),
    );
  }

  Widget _plexList(BuildContext context, WidgetRef ref) {
    final downloadState = ref.watch(downloadNotifierProvider);
    return SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, i) {
          final track = tracks[i];
          final isCurrent =
              savedPosition?.trackRatingKey == track.ratingKey;
          final isDownloaded =
              downloadState.completed.contains(track.ratingKey);
          final dlProgress =
              downloadState.progress[track.ratingKey];
          return ListTile(
            leading: CircleAvatar(
              backgroundColor: isCurrent
                  ? SagaColors.accent
                  : SagaColors.surfaceAlt,
              // Its place in the list, as the player's chapter sheet: Plex's
              // own index is 0 on every file of a book merged from parts.
              child: Text('${i + 1}',
                  style: TextStyle(
                      color: isCurrent ? SagaColors.accentFg : SagaColors.fgMuted,
                      fontSize: 12)),
            ),
            title: Text(track.title,
                style: TextStyle(
                    color: isCurrent
                        ? SagaColors.accentText
                        : SagaColors.fg,
                    fontSize: 14)),
            // "7:25:30", as the player's chapter sheet ("445m 30s" before).
            subtitle: Text(
                fmtDuration(Duration(milliseconds: track.durationMs)),
                style: TextStyle(color: SagaColors.fgMuted)),
            trailing: dlProgress != null
                ? Semantics(
                    label: 'Downloading, ${(dlProgress * 100).round()}%',
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(
                          value: dlProgress,
                          strokeWidth: 2,
                          color: SagaColors.accent),
                    ),
                  )
                : IconButton(
                    icon: Icon(
                        isDownloaded
                            ? Icons.download_done
                            : Icons.download_outlined,
                        color: isDownloaded
                            ? SagaColors.accent
                            : SagaColors.fgSubtle),
                    tooltip: isDownloaded ? 'Downloaded' : 'Download',
                    onPressed: isDownloaded
                        ? null
                        : () => ref
                            .read(downloadNotifierProvider.notifier)
                            .downloadTrack(track, book.ratingKey, tracks),
                  ),
            onTap: () => _openAt(context, ref, 0, trackIndex: i),
          );
        },
        childCount: tracks.length,
      ),
    );
  }

  /// Chapter the saved position sits in, or -1 when there's nothing to mark
  /// (no saved position, or it belongs to a different track). Resolved through
  /// the shared [chapterIndexAt] so this list agrees with the player's chapter
  /// list, the mini player and the notification — its own start/end window
  /// used to highlight nothing when the position preceded the first chapter
  /// mark, where the player highlighted chapter 1.
  int _activeChapterIndex(List<M4bChapter> chapters) {
    if (savedPosition == null || tracks.isEmpty) return -1;
    if (savedPosition!.trackRatingKey != tracks[0].ratingKey) return -1;
    return chapterIndexAt(
        [for (final c in chapters) c.start.inMilliseconds],
        savedPosition!.positionMs);
  }

  Future<void> _openAt(BuildContext context, WidgetRef ref,
      int positionMs,
      {int trackIndex = 0}) async {
    if (!context.mounted) return;
    await openPlayerAndStart(
      context: context,
      service: ref.read(playerServiceProvider),
      bookRatingKey: book.ratingKey,
      loadTracks: () async => tracks,
      from: BookStartPoint.atTrackIndex(trackIndex, positionMs: positionMs),
    );
  }

}
