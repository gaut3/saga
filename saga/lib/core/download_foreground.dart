import 'package:flutter/services.dart';

import 'diagnostics/app_log.dart';

/// The download service's notification, as `DownloadNotifier` drives it.
/// Android: `DownloadService.kt`, which also holds the network while the
/// screen is locked. Its failures never reach a download.
abstract class DownloadForeground {
  /// Starts the service, or updates its notification. [fraction] null draws
  /// an indeterminate bar.
  Future<void> show({required String title, required String text, double? fraction});
  Future<void> hide();

  /// The notification's Stop, and Android ending the service at its daily
  /// limit. Set once by the notifier.
  set onStop(void Function() f);
  set onTimeout(void Function() f);
}

class PlatformDownloadForeground implements DownloadForeground {
  static const _channel = MethodChannel('com.gaut3.saga/downloads');

  void Function()? _onStop;
  void Function()? _onTimeout;
  bool _refusedLogged = false;

  PlatformDownloadForeground() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'stop':
          _onStop?.call();
        case 'timeout':
          _onTimeout?.call();
      }
    });
  }

  @override
  set onStop(void Function() f) => _onStop = f;
  @override
  set onTimeout(void Function() f) => _onTimeout = f;

  @override
  Future<void> show(
      {required String title, required String text, double? fraction}) async {
    try {
      final ok = await _channel.invokeMethod<bool>('show', {
        'title': title,
        'text': text,
        'permille': fraction == null ? null : (fraction * 1000).round(),
      });
      if (ok == false && !_refusedLogged) {
        // Android refuses a start from the background: downloads run on
        // without it, and wait if the network goes.
        _refusedLogged = true;
        AppLog.log('download', 'download service refused (app in background)');
      } else if (ok == true) {
        _refusedLogged = false;
      }
    } on MissingPluginException {
      // Not Android: nothing to show.
    } catch (e) {
      AppLog.log('download', 'download notification failed: $e');
    }
  }

  @override
  Future<void> hide() async {
    try {
      await _channel.invokeMethod<void>('hide');
    } on MissingPluginException {
      // Not Android.
    } catch (e) {
      AppLog.log('download', 'download notification failed: $e');
    }
  }
}
