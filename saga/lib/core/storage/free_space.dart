import 'package:flutter/services.dart';

import '../diagnostics/app_log.dart';

const _channel = MethodChannel('com.gaut3.saga/storage');

/// Bytes free where downloads go (Android's `StatFs` on the app's storage),
/// or null when the phone can't say (another platform, a failed probe).
/// Never throws: a missing answer must not stop a download (see
/// `hasRoomFor`).
Future<int?> freeStorageBytes() async {
  try {
    final v = await _channel.invokeMethod<int>('freeBytes');
    return v != null && v >= 0 ? v : null;
  } on MissingPluginException {
    return null;
  } catch (e) {
    AppLog.log('download', 'free space unknown: $e');
    return null;
  }
}

/// Free and total bytes where downloads go, for the Downloads screen's
/// storage bar; null when the phone can't say. Never throws.
Future<({int free, int total})?> storageSpace() async {
  try {
    final m = await _channel.invokeMapMethod<String, int>('space');
    final free = m?['free'], total = m?['total'];
    if (free == null || total == null || free < 0 || total <= 0) return null;
    return (free: free, total: total);
  } on MissingPluginException {
    return null;
  } catch (e) {
    AppLog.log('download', 'storage size unknown: $e');
    return null;
  }
}
