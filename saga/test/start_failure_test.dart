import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:saga/features/player/start_failure.dart';

/// #34: a 43 h, 96 kHz book failed with "Couldn't load this book — is the
/// server reachable?" while the server was fine. The cause arrives from the
/// vendored just_audio as `details['cause']`; this pins the shape it had on a
/// real phone (Pixel 9 Pro, release build, so Media3's class is `mc0`).
void main() {
  test('an out-of-memory load says the file is too large', () {
    final e = PlayerException(0, 'Source error', {
      'index': 0,
      'cause': 'ERROR_CODE_IO_UNSPECIFIED; mc0: Unexpected OutOfMemoryError: '
          'Failed to allocate a 116293528 byte allocation with 32587456 free '
          'bytes and 31MB until OOM, target footprint 268435456, growth limit '
          '268435456; OutOfMemoryError',
    });
    expect(classifyStartFailure(e), StartFailure.fileTooLarge);
  });

  test('any other source error stays unknown', () {
    final e = PlayerException(0, 'Source error', {
      'index': 0,
      'cause': 'ERROR_CODE_IO_NETWORK_CONNECTION_FAILED; '
          'HttpDataSourceException: Unable to connect',
    });
    expect(classifyStartFailure(e), StartFailure.unknown);
  });

  test('no cause, or not a player error, stays unknown', () {
    expect(classifyStartFailure(PlayerException(0, 'Source error')),
        StartFailure.unknown);
    expect(classifyStartFailure(StateError('no tracks')), StartFailure.unknown);
    expect(classifyStartFailure(null), StartFailure.unknown);
  });
}
