part of 'settings_screen.dart';

/// Settings › Downloads (handoff 13e without its sync row, which waits for
/// position sync to leave the flag; the page becomes "Downloads and sync"
/// then).
class _DownloadsPage extends ConsumerStatefulWidget {
  const _DownloadsPage();

  @override
  ConsumerState<_DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends ConsumerState<_DownloadsPage> {
  late bool _wifiOnly = SettingsStore.downloadWifiOnly;
  late bool _removeFinished = SettingsStore.removeFinishedDownloads;

  @override
  Widget build(BuildContext context) {
    ref.watch(sagaThemeVariantProvider);
    return _SettingsPage(
      title: 'Downloads',
      children: [
          _SwitchTile(
            icon: Icons.wifi_rounded,
            title: 'Download on Wi-Fi only',
            subtitle: 'Don\'t use mobile data for downloads',
            value: _wifiOnly,
            onChanged: (v) async {
              await SettingsStore.setDownloadWifiOnly(v);
              if (!mounted) return;
              setState(() => _wifiOnly = v);
            },
          ),
          _SwitchTile(
            icon: Icons.auto_delete_outlined,
            title: 'Remove finished downloads',
            subtitle: 'When you listen to the end of a book and move on to '
                'another, its download is deleted',
            value: _removeFinished,
            onChanged: (v) async {
              await SettingsStore.setRemoveFinishedDownloads(v);
              if (!mounted) return;
              setState(() => _removeFinished = v);
            },
          ),
          const _StorageTile(),
      ],
    );
  }
}

// ── Downloaded books ─────────────────────────────────────────────────────────

/// Opens the Downloads screen (handoff 13e › 07). Its line counts from the
/// records, at once: sizes are measured on the page itself.
class _StorageTile extends ConsumerWidget {
  const _StorageTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Const-constructed by the parent, so its theme-driven rebuild never
    // reaches us — watch the theme directly.
    ref.watch(sagaThemeVariantProvider);
    final rows = downloadRows(ref.watch(downloadNotifierProvider));
    final onPhone = rows.where((r) => !r.inProgress).length;
    final going = rows.length - onPhone;
    final subtitle = rows.isEmpty
        ? 'No books downloaded'
        : [
            if (onPhone > 0)
              '$onPhone ${onPhone == 1 ? 'book' : 'books'} on this phone',
            if (going > 0) '$going downloading',
          ].join(' · ');
    return _SettingsTile(
      icon: Icons.storage_outlined,
      title: 'Downloaded books',
      subtitle: subtitle,
      onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const _DownloadedBooksPage())),
    );
  }
}
