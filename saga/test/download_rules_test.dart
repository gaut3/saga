import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saga/core/download_rules.dart';
import 'package:saga/core/download_state.dart';
import 'package:saga/core/storage/book_download_store.dart';

void main() {
  test('the free-space floor is 500 MB left after the download', () {
    const mb = 1000 * 1000;
    expect(hasRoomFor(freeBytes: 1500 * mb, needBytes: 1000 * mb), isTrue);
    expect(hasRoomFor(freeBytes: 1499 * mb, needBytes: 1000 * mb), isFalse);
    // An unknown free space never holds a download back.
    expect(hasRoomFor(freeBytes: null, needBytes: 1 << 40), isTrue);
  });

  test('Wi-Fi only means Wi-Fi or Ethernet', () {
    expect(isWifiOrEthernet([ConnectivityResult.wifi]), isTrue);
    expect(isWifiOrEthernet([ConnectivityResult.ethernet]), isTrue);
    expect(
        isWifiOrEthernet([ConnectivityResult.mobile, ConnectivityResult.vpn]),
        isFalse);
    expect(isWifiOrEthernet([ConnectivityResult.none]), isFalse);
  });

  test('a part resumes only when the whole size is known and it is shorter',
      () {
    expect(resumeFrom(partBytes: 400, expectedBytes: 1000), 400);
    expect(resumeFrom(partBytes: 0, expectedBytes: 1000), 0);
    expect(resumeFrom(partBytes: 400, expectedBytes: null), 0);
    expect(resumeFrom(partBytes: 1000, expectedBytes: 1000), 0);
    expect(resumeFrom(partBytes: 1200, expectedBytes: 1000), 0);
  });

  test('Content-Range', () {
    expect(parseContentRange('bytes 100-199/1000'),
        (start: 100, end: 199, total: 1000));
    expect(parseContentRange('bytes 100-199/*'),
        (start: 100, end: 199, total: null));
    expect(parseContentRange('bytes 200-100/1000'), isNull);
    expect(parseContentRange('items 1-2/3'), isNull);
    expect(parseContentRange(null), isNull);
  });

  group('bodyOffset', () {
    test('a 200 is the whole file, whatever was asked', () {
      expect(bodyOffset(requestedFrom: 400, statusCode: 200), 0);
      expect(bodyOffset(requestedFrom: 0, statusCode: 200), 0);
    });

    test('a 206 appends only where the part ends, for the same file', () {
      expect(
          bodyOffset(
              requestedFrom: 400,
              statusCode: 206,
              contentRange: 'bytes 400-999/1000',
              expectedBytes: 1000),
          400);
      expect(
          bodyOffset(
              requestedFrom: 400,
              statusCode: 206,
              contentRange: 'bytes 0-999/1000',
              expectedBytes: 1000),
          isNull,
          reason: 'starts elsewhere');
      expect(
          bodyOffset(
              requestedFrom: 400,
              statusCode: 206,
              contentRange: 'bytes 400-1999/2000',
              expectedBytes: 1000),
          isNull,
          reason: 'a different file now');
      expect(bodyOffset(requestedFrom: 400, statusCode: 206), isNull,
          reason: 'no Content-Range');
      expect(
          bodyOffset(
              requestedFrom: 0,
              statusCode: 206,
              contentRange: 'bytes 0-9/10'),
          isNull,
          reason: 'nothing was asked for');
    });
  });

  test('the size a response promises', () {
    expect(
        responseTotalBytes(
            statusCode: 206,
            offset: 400,
            contentRange: 'bytes 400-999/1000',
            contentLength: 600),
        1000);
    expect(
        responseTotalBytes(statusCode: 200, offset: 0, contentLength: 1000),
        1000);
    expect(responseTotalBytes(statusCode: 200, offset: 0), isNull);
    expect(
        responseTotalBytes(statusCode: 206, offset: 400, contentLength: 600),
        1000);
  });

  group('classifying a failed try', () {
    DioException dio(DioExceptionType type, {int? code, Object? error}) =>
        DioException(
          requestOptions: RequestOptions(),
          type: type,
          error: error,
          response: code == null
              ? null
              : Response(requestOptions: RequestOptions(), statusCode: code),
        );

    test('the server refusing or missing the file fails it', () {
      for (final code in [401, 403, 404, 410, 400]) {
        final f = classifyHttpStatus(code);
        expect(f.status, FileDownloadStatus.failed, reason: '$code');
        expect(f.transient, isFalse);
      }
    });

    test('a busy server or a lost connection tries again', () {
      for (final code in [408, 429, 500, 503]) {
        expect(classifyHttpStatus(code).transient, isTrue, reason: '$code');
      }
      for (final e in [
        dio(DioExceptionType.connectionTimeout),
        dio(DioExceptionType.receiveTimeout),
        dio(DioExceptionType.connectionError),
        dio(DioExceptionType.unknown,
            error: const SocketException('reset')),
        TimeoutException('stalled'),
        const SocketException('reset'),
        const HttpException('closed'),
      ]) {
        expect(classifyDownloadError(e).transient, isTrue, reason: '$e');
      }
      expect(classifyDownloadError(dio(DioExceptionType.badResponse, code: 503))
          .transient, isTrue);
    });

    test('a full phone waits for storage', () {
      final f = classifyDownloadError(const FileSystemException(
          'write failed', '/x', OSError('No space left on device', 28)));
      expect(f.status, FileDownloadStatus.waitingStorage);
      expect(f.transient, isFalse);
    });

    test('a label never carries the exception\'s text', () {
      final f = classifyDownloadError(dio(DioExceptionType.connectionError,
          error: 'Failed host lookup: 192-168-1-2.abc.plex.direct'));
      expect(f.label, isNot(contains('plex.direct')));
    });
  });

  test('waiting labels', () {
    expect(waitingLabel(FileDownloadStatus.waitingWifi), 'Waiting for Wi-Fi');
    expect(waitingLabel(FileDownloadStatus.waitingStorage),
        'Waiting for storage');
    expect(waitingLabel(FileDownloadStatus.waitingNetwork),
        'Waiting for a network');
  });
}
