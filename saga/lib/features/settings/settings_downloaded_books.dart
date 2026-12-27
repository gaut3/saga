part of 'settings_screen.dart';

/// Settings › Downloads › Downloaded books (handoff 07): what the phone
/// holds and what's on its way. A storage card; "In progress" rows with one
/// caption and a bar, waiting shown as waiting (never as failed); "On this
/// phone" rows; Remove finished books. Every action goes through the
/// download notifier, so this list, Browse and Book detail can't disagree.
class _DownloadedBooksPage extends ConsumerStatefulWidget {
  const _DownloadedBooksPage();

  @override
  ConsumerState<_DownloadedBooksPage> createState() =>
      _DownloadedBooksPageState();
}

class _DownloadedBooksPageState extends ConsumerState<_DownloadedBooksPage> {
  /// On-disk bytes per book on the phone, and the phone's space. Re-read
  /// when a file finishes or a book goes, not on every progress tick.
  Map<String, int> _disk = const {};
  ({int free, int total})? _space;

  @override
  void initState() {
    super.initState();
    _measure();
  }

  Future<void> _measure() async {
    // Drops records whose files are gone first, as the old list did.
    await ref.read(downloadNotifierProvider.notifier).reconcile();
    final disk = <String, int>{};
    for (final key in BookDownloadStore.booksWithDownloads()) {
      disk[key] = await downloadedBytesOnDisk(key);
    }
    final space = await storageSpace();
    if (!mounted) return;
    setState(() {
      _disk = disk;
      _space = space;
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(sagaThemeVariantProvider);
    ref.listen(downloadNotifierProvider, (prev, next) {
      if (prev == null) return;
      if (prev.completed.length != next.completed.length ||
          prev.downloadedBooks.length != next.downloadedBooks.length) {
        _measure();
      }
    });
    final rows = downloadRows(ref.watch(downloadNotifierProvider));
    final inProgress = rows.where((r) => r.inProgress).toList();
    final onPhone = rows.where((r) => !r.inProgress).toList();
    final finished = onPhone.where((r) => r.finishedAt != null).toList();

    return _SettingsPage(
      title: 'Downloaded books',
      children: [
        _StorageCard(
          sagaBytes: _disk.values.fold(0, (a, b) => a + b),
          space: _space,
        ),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Text(
              'Nothing downloaded yet. Download a book from its page, or '
              'several at once from Browse.',
              style: TextStyle(color: SagaColors.fgSubtle, fontSize: 13),
            ),
          ),
        if (inProgress.isNotEmpty) ...[
          const _SectionHeader('In progress'),
          ..._divided(inProgress.map((r) => _DownloadRowTile(row: r))),
        ],
        if (onPhone.isNotEmpty) ...[
          const SizedBox(height: 12),
          const _SectionHeader('On this phone'),
          ..._divided(onPhone.map(
              (r) => _DownloadRowTile(row: r, diskBytes: _disk[r.bookKey]))),
        ],
        if (finished.isNotEmpty) ...[
          const SizedBox(height: 24),
          // A row like Settings' own (Sign out), not a free-standing button.
          _SettingsTile(
            icon: Icons.auto_delete_outlined,
            title: 'Remove finished books',
            subtitle: [
              '${finished.length} ${finished.length == 1 ? 'book' : 'books'}',
              if (_finishedBytes(finished) case final b? when b > 0)
                fmtBytes(b),
            ].join(' · '),
            onTap: () => _removeFinished(finished),
          ),
        ],
      ],
    );
  }

  int? _finishedBytes(List<DownloadRow> finished) =>
      finished.fold<int>(0, (a, r) => a + (_disk[r.bookKey] ?? 0));

  /// Rows with the line between them on the rows' own surface: inset, it
  /// showed the page's darker ground at both ends.
  static List<Widget> _divided(Iterable<Widget> rows) => [
        for (final (i, row) in rows.indexed) ...[
          if (i > 0)
            ColoredBox(
                color: SagaColors.surface, child: const SagaSheetDivider()),
          row,
        ],
      ];

  Future<void> _removeFinished(List<DownloadRow> finished) async {
    final bytes = _finishedBytes(finished) ?? 0;
    final confirmed = await confirmDialog(
      context,
      title: 'Remove finished books?',
      message: 'Remove the downloads of ${finished.length} '
          '${finished.length == 1 ? 'book' : 'books'} you\'ve finished'
          '${bytes > 0 ? ', ${fmtBytes(bytes)}' : ''}. They stay in your '
          'library, and you can download them again any time.',
      confirmLabel: 'Remove',
      confirmColor: Colors.redAccent,
    );
    if (!confirmed || !mounted) return;
    final notifier = ref.read(downloadNotifierProvider.notifier);
    for (final r in finished) {
      await notifier.deleteBookByKeys(
          r.bookKey, BookDownloadStore.record(r.bookKey)?.files.keys ?? const []);
    }
    if (mounted) _measure();
  }
}

/// "4.8 GB used by Saga · 41 GB free", over a bar: Saga's share, everything
/// else on the phone, and what's free.
class _StorageCard extends StatelessWidget {
  final int sagaBytes;
  final ({int free, int total})? space;
  const _StorageCard({required this.sagaBytes, required this.space});

  @override
  Widget build(BuildContext context) {
    final sp = space;
    final total = sp?.total.toDouble() ?? 1;
    final saga = sp == null ? 0.0 : (sagaBytes / total).clamp(0.0, 1.0);
    final free = sp == null ? 0.0 : (sp.free / total).clamp(0.0, 1.0);
    final other = (1 - saga - free).clamp(0.0, 1.0);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: SagaColors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Expanded(
                child: Text('${fmtBytes(sagaBytes)} used by Saga',
                    style: TextStyle(
                        color: SagaColors.fg,
                        fontSize: 16,
                        fontWeight: FontWeight.w600)),
              ),
              if (sp != null)
                Text('${fmtBytes(sp.free)} free',
                    style:
                        TextStyle(color: SagaColors.fgSubtle, fontSize: 13)),
            ],
          ),
          if (sp != null) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: SizedBox(
                height: 6,
                child: Row(children: [
                  if (saga > 0)
                    Expanded(
                        flex: (saga * 1000).round().clamp(1, 1000),
                        child: ColoredBox(color: SagaColors.accent)),
                  if (other > 0)
                    Expanded(
                        flex: (other * 1000).round().clamp(1, 1000),
                        child: ColoredBox(
                            color: SagaColors.fgSubtle.withValues(alpha: 0.5))),
                  if (free > 0)
                    Expanded(
                        flex: (free * 1000).round().clamp(1, 1000),
                        child: ColoredBox(color: SagaColors.border)),
                ]),
              ),
            ),
            const SizedBox(height: 6),
            Text('Saga keeps at least 500 MB free',
                style: TextStyle(color: SagaColors.fgSubtle, fontSize: 12)),
          ],
        ],
      ),
    );
  }
}

class _DownloadRowTile extends ConsumerWidget {
  final DownloadRow row;
  final int? diskBytes;
  const _DownloadRowTile({required this.row, this.diskBytes});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = row.state;
    final waiting = s.kind == BookDownloadKind.waiting;
    final failed = s.kind == BookDownloadKind.failed;
    return Material(
      color: SagaColors.surface,
      child: InkWell(
        onTap: row.book == null
            ? null
            : () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => BookDetailScreen(book: row.book!))),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 4, 10),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox.square(
                  dimension: 48,
                  child: BookCoverImage(
                      thumbPath: row.book?.thumbPath, cacheWidth: 144),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(row.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: SagaColors.fg, fontSize: 14)),
                    const SizedBox(height: 2),
                    Text(downloadCaption(row, diskBytes: diskBytes),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: waiting
                                ? SagaColors.accentText
                                : failed
                                    ? Colors.orangeAccent
                                    : SagaColors.fgSubtle,
                            fontSize: 12)),
                    if (row.inProgress) ...[
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: row.fraction,
                          minHeight: 4,
                          backgroundColor: SagaColors.border,
                          color: SagaColors.accent,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                icon: Icon(Icons.more_vert, color: SagaColors.fgSubtle),
                tooltip: 'More',
                onPressed: () => _actions(context, ref),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _actions(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(downloadNotifierProvider.notifier);
    final s = row.state;
    final tracks = TrackCacheStore.load(row.bookKey);
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    Future<void> remove() async {
      final confirmed = await confirmDialog(
        context,
        title: row.inProgress ? 'Cancel and remove?' : 'Remove download?',
        message: 'Remove "${row.title}" from this device? It stays in your '
            'library, and you can download it again any time.',
        confirmLabel: 'Remove',
        confirmColor: Colors.redAccent,
      );
      if (!confirmed) return;
      await notifier.deleteBookByKeys(row.bookKey,
          BookDownloadStore.record(row.bookKey)?.files.keys ?? const []);
    }

    final rows = <({IconData icon, String title, VoidCallback onTap})>[
      if (s.kind == BookDownloadKind.downloading)
        (
          icon: Icons.pause,
          title: 'Pause',
          onTap: () => notifier.pauseBooks({row.bookKey}),
        ),
      if (tracks != null &&
          (s.kind == BookDownloadKind.paused ||
              s.kind == BookDownloadKind.waiting ||
              s.kind == BookDownloadKind.failed ||
              s.kind == BookDownloadKind.partial))
        (
          icon: Icons.download_outlined,
          title: switch (s.kind) {
            BookDownloadKind.waiting => 'Try again now',
            BookDownloadKind.failed => 'Retry',
            BookDownloadKind.partial => 'Download the rest',
            _ => 'Carry on downloading',
          },
          onTap: () => notifier.downloadBook(row.bookKey, tracks),
        ),
      (
        icon: Icons.delete_outline,
        title: row.inProgress ? 'Cancel and remove' : 'Remove download',
        onTap: () => remove(),
      ),
    ];
    showSagaSheet<void>(
      context,
      (ctx) => Padding(
        padding: EdgeInsets.only(bottom: bottomPad),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SagaSheetTitle(row.title,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8)),
            for (final r in rows)
              ListTile(
                leading: Icon(r.icon, color: SagaColors.fgMuted),
                title: Text(r.title),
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
}
