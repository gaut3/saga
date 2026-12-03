import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';

import '../../shared/widgets/saga_toast.dart';
import '../library/file_details_sheet.dart';

/// Why a book wouldn't start, as far as the listener needs to know.
enum StartFailure {
  /// Anything we can't name: usually the server or the connection.
  unknown,

  /// Android's player ran out of memory indexing the file. Its sample table
  /// holds every audio frame in memory before anything plays, so a long book
  /// at a high sample rate (#34: 43 h at 96 kHz, 14.5 M frames) can't open on
  /// a 256 MB heap. Nothing on the phone or the server is wrong; the file has
  /// to be re-encoded or split.
  fileTooLarge,
}

/// Classifies the error `startBook` reported. The vendored just_audio sends
/// ExoPlayer's cause chain as `details['cause']`; `OutOfMemoryError` is a
/// java.lang class, so its name survives R8 where Media3's own don't.
StartFailure classifyStartFailure(Object? error) {
  if (error is PlayerException) {
    final cause = error.details['cause'];
    if (cause is String && cause.contains('OutOfMemoryError')) {
      return StartFailure.fileTooLarge;
    }
  }
  return StartFailure.unknown;
}

/// The toast for a book that wouldn't start. One place, so every launch site
/// says the same thing for the same cause. A file too large for the player
/// gets a headline only; a tap opens the book's file details, which explain
/// why and what fixes it.
void showStartFailureToast(
    BuildContext context, Object? error, String bookRatingKey) {
  switch (classifyStartFailure(error)) {
    case StartFailure.fileTooLarge:
      showSagaToast(
        context,
        'Too large for Android\'s player · Tap for details',
        isError: true,
        duration: const Duration(seconds: 5),
        onTap: () {
          if (!context.mounted) return;
          showFileDetailsSheet(context,
              bookRatingKey: bookRatingKey, failedTooLarge: true);
        },
      );
    case StartFailure.unknown:
      showSagaToast(
          context, 'Couldn\'t load this book — is the server reachable?',
          isError: true);
  }
}
