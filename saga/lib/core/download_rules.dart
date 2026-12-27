import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';

import 'storage/book_download_store.dart';

/// The rules a download follows, apart from the I/O that carries them out
/// (`DownloadNotifier`), so each can be tested on its own. Design:
/// `planning/Download record design.md`.

/// Free space a download must leave on the phone: what Android's Settings ›
/// Storage calls free, not Saga's share. Decimal, as Settings counts.
const kFreeSpaceFloorBytes = 500 * 1000 * 1000;

/// Whether [needBytes] more fit while leaving [kFreeSpaceFloorBytes] free.
/// An unknown free space ([freeBytes] null: the probe failed) doesn't hold a
/// download back; a full disk then fails the write, which waits for storage.
bool hasRoomFor({required int? freeBytes, required int needBytes}) =>
    freeBytes == null || freeBytes - needBytes >= kFreeSpaceFloorBytes;

/// "Wi-Fi only" means Wi-Fi or Ethernet (decided 2026-12-27), not Android's
/// "unmetered": a VPN reporting metered would otherwise hold every download.
bool isWifiOrEthernet(List<ConnectivityResult> results) =>
    results.contains(ConnectivityResult.wifi) ||
    results.contains(ConnectivityResult.ethernet);

/// Where a part-done file picks up: at its end, when the whole file's size
/// is known and the part is shorter. Otherwise from 0 — a part with no size
/// to check against could be spliced onto a different file.
int resumeFrom({required int partBytes, required int? expectedBytes}) =>
    expectedBytes != null && partBytes > 0 && partBytes < expectedBytes
        ? partBytes
        : 0;

typedef ContentRange = ({int start, int end, int? total});

/// `bytes 100-199/1000` (total `*` reads as null); null for anything else.
ContentRange? parseContentRange(String? header) {
  final m = RegExp(r'^\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*$')
      .firstMatch(header ?? '');
  if (m == null) return null;
  final start = int.parse(m[1]!), end = int.parse(m[2]!);
  if (end < start) return null;
  return (start: start, end: end, total: int.tryParse(m[3]!));
}

/// Where a response's body goes in the file: 0 to write it from the start,
/// [requestedFrom] to append it, null when it can't be used.
///
/// A 200 is the whole file (the server ignored the range, or none was
/// asked). A 206 is used only if it starts where the part ends and, when
/// both are known, describes a file of the size expected; anything else
/// would splice two different files together.
int? bodyOffset({
  required int requestedFrom,
  required int statusCode,
  String? contentRange,
  int? expectedBytes,
}) {
  if (statusCode == 200) return 0;
  if (statusCode != 206 || requestedFrom == 0) return null;
  final cr = parseContentRange(contentRange);
  if (cr == null || cr.start != requestedFrom) return null;
  if (expectedBytes != null && cr.total != null && cr.total != expectedBytes) {
    return null;
  }
  return requestedFrom;
}

/// The file's whole size as this response describes it, for the size check
/// after the transfer; null when it doesn't say.
int? responseTotalBytes({
  required int statusCode,
  required int offset,
  String? contentRange,
  int? contentLength,
}) {
  if (statusCode == 206) {
    final total = parseContentRange(contentRange)?.total;
    if (total != null) return total;
  }
  if (contentLength == null || contentLength < 0) return null;
  return offset + contentLength;
}

/// What a failed try means for the file: try again soon ([transient]), wait
/// for storage, or fail. [label] is for the record and the row's caption:
/// a kind of failure, never the exception's text, which can name the server.
typedef DownloadFailure = ({
  FileDownloadStatus status,
  bool transient,
  String label,
});

DownloadFailure classifyHttpStatus(int code) => switch (code) {
      401 || 403 => (
          status: FileDownloadStatus.failed,
          transient: false,
          label: 'Refused by the server (HTTP $code)',
        ),
      404 || 410 => (
          status: FileDownloadStatus.failed,
          transient: false,
          label: 'Not on the server any more (HTTP $code)',
        ),
      408 || 429 || >= 500 => (
          status: FileDownloadStatus.waitingNetwork,
          transient: true,
          label: 'Server busy or failing (HTTP $code)',
        ),
      _ => (
          status: FileDownloadStatus.failed,
          transient: false,
          label: 'Server answered HTTP $code',
        ),
    };

/// ENOSPC: no space left on the device.
const _noSpace = 28;

DownloadFailure classifyDownloadError(Object e) {
  if (e is FileSystemException && e.osError?.errorCode == _noSpace) {
    return (
      status: FileDownloadStatus.waitingStorage,
      transient: false,
      label: 'Phone storage full',
    );
  }
  if (e is DioException) {
    final code = e.response?.statusCode;
    if (e.type == DioExceptionType.badResponse && code != null) {
      return classifyHttpStatus(code);
    }
    return switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout =>
        _transient('Timed out'),
      DioExceptionType.connectionError => _transient('No connection'),
      DioExceptionType.badCertificate => _transient('Certificate refused'),
      _ => e.error is SocketException || e.error is HttpException
          ? _transient('Connection lost')
          : _failed('Download error'),
    };
  }
  if (e is TimeoutException) return _transient('Stalled');
  if (e is SocketException || e is HttpException || e is TlsException) {
    return _transient('Connection lost');
  }
  return _failed('Download error');
}

DownloadFailure _transient(String label) => (
      status: FileDownloadStatus.waitingNetwork,
      transient: true,
      label: label,
    );

DownloadFailure _failed(String label) =>
    (status: FileDownloadStatus.failed, transient: false, label: label);
