import 'dart:io' show HttpDate;

import '../audio/audio_file_details.dart';
import '../diagnostics/app_log.dart';
import 'models/plex_author.dart';
import 'models/plex_book.dart';
import 'models/plex_file_details.dart';
import 'models/plex_tag.dart';
import 'models/plex_library.dart';
import 'models/plex_track.dart';
import 'plex_client.dart';
import 'rating_key.dart';

class PlexApi {
  final PlexClient _client;

  PlexApi(this._client);

  /// An id on its way into a request path. Checked here, where the
  /// interpolation happens, so no caller can skip it: ids reach these methods
  /// from the server's own lists, from stored records, and from other apps
  /// (the media session's play-from-id and the widget's actions). One with a
  /// `../` or a `?` in it would turn "this book's files" into a request for
  /// any path on the server, sent with the token. Throws [FormatException].
  static String _id(String id) => requireRatingKey(id);

  Future<List<T>> _fetchList<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    String containerKey = 'Metadata',
    required T Function(Map<String, dynamic>) fromJson,
  }) async {
    final response = await _client.get<Map<String, dynamic>>(path,
        queryParameters: queryParameters);
    final container = response.data?['MediaContainer'];
    final items = container is Map ? container[containerKey] : null;
    if (items is! List) return [];
    // Per-item tolerance: Plex servers vary wildly by version, and one
    // malformed entry used to cost the whole list — "one weird library
    // section = no libraries" is the wrong ratio. Dropped entries are logged,
    // never silently truncated.
    final out = <T>[];
    var skipped = 0;
    for (final i in items) {
      try {
        out.add(fromJson(
            i is Map<String, dynamic> ? i : Map<String, dynamic>.from(i as Map)));
      } catch (_) {
        skipped++;
      }
    }
    if (skipped > 0) {
      AppLog.log('plex', 'skipped $skipped unparseable entries from $path');
    }
    return out;
  }

  Future<List<PlexLibrary>> fetchLibraries() async {
    final items = await _fetchList(
      '/library/sections',
      containerKey: 'Directory',
      fromJson: PlexLibrary.fromJson,
    );
    return items.where((l) => l.isMusic).toList();
  }

  Future<List<PlexBook>> fetchBooks(String sectionKey) async {
    const pageSize = 300;
    var start = 0;
    final results = <PlexBook>[];
    while (true) {
      final response = await _client.get<Map<String, dynamic>>(
        '/library/sections/${_id(sectionKey)}/all',
        queryParameters: {
          'type': 9,
          'X-Plex-Container-Start': start,
          'X-Plex-Container-Size': pageSize,
        },
      );
      final container =
          response.data?['MediaContainer'] as Map<String, dynamic>?;
      // Same per-item tolerance as _fetchList — this is the whole library.
      final page = <PlexBook>[];
      var skipped = 0;
      for (final i in (container?['Metadata'] as List<dynamic>? ?? [])) {
        try {
          page.add(PlexBook.fromJson(i is Map<String, dynamic>
              ? i
              : Map<String, dynamic>.from(i as Map)));
        } catch (_) {
          skipped++;
        }
      }
      if (skipped > 0) {
        AppLog.log(
            'plex', 'skipped $skipped unparseable books in section $sectionKey');
      }
      results.addAll(page);
      final total = (container?['totalSize'] as num?)?.toInt() ??
          (container?['size'] as num?)?.toInt() ??
          page.length;
      if (results.length >= total || page.isEmpty) break;
      start += pageSize;
    }
    return results;
  }

  Future<List<PlexBook>> fetchRecentlyAdded(String sectionKey,
          {int limit = 20}) =>
      _fetchList('/library/sections/${_id(sectionKey)}/recentlyAdded',
          queryParameters: {'type': 9, 'X-Plex-Container-Size': limit},
          fromJson: PlexBook.fromJson);

  Future<List<PlexAuthor>> fetchAuthors(String sectionKey) =>
      _fetchList('/library/sections/${_id(sectionKey)}/all',
          queryParameters: {'type': 8}, fromJson: PlexAuthor.fromJson);

  Future<List<PlexBook>> fetchBooksByAuthor(String authorRatingKey) =>
      _fetchList('/library/metadata/${_id(authorRatingKey)}/children',
          fromJson: PlexBook.fromJson);

  Future<List<PlexBook>> fetchBooksInCollection(
      String sectionKey, String collectionRatingKey) async {
    // Approach 1: direct children endpoint (used by plexapi and most Plex clients)
    final direct = await _fetchList(
        '/library/metadata/${_id(collectionRatingKey)}/children',
        fromJson: PlexBook.fromJson);
    if (direct.isNotEmpty) return direct;

    // Approach 2: section filter using collection.id (Plex filter API)
    final byId = await _fetchList('/library/sections/${_id(sectionKey)}/all',
        queryParameters: {'type': 9, 'collection.id': collectionRatingKey},
        fromJson: PlexBook.fromJson);
    if (byId.isNotEmpty) return byId;

    // Approach 3: filter using collection tag ID
    return _fetchList('/library/sections/${_id(sectionKey)}/all',
        queryParameters: {'type': 9, 'collection.tag.id': collectionRatingKey},
        fromJson: PlexBook.fromJson);
  }

  /// The full record for one book, as the raw Plex map.
  ///
  /// The list endpoints return an abbreviated item — `Style` (where audiobook
  /// libraries keep the narrator), `Genre` and friends only appear here. Raw
  /// rather than a [PlexBook] so the caller can cache exactly what the server
  /// said and re-parse it later against a newer model.
  ///
  /// Returns null when the server has no such item.
  Future<Map<String, dynamic>?> fetchBookMetadataRaw(String ratingKey) async {
    final response = await _client.get<Map<String, dynamic>>(
      '/library/metadata/${_id(ratingKey)}',
    );
    final items =
        response.data?['MediaContainer']?['Metadata'] as List<dynamic>?;
    if (items == null || items.isEmpty) return null;
    final first = items.first;
    return first is Map<String, dynamic>
        ? first
        : Map<String, dynamic>.from(first as Map);
  }

  /// One track's file facts (codec, sample rate, size…) for the file details
  /// sheet. A track's full record, like [fetchBookMetadataRaw]'s for a book:
  /// the audio stream's sample rate and profile are only there.
  Future<AudioFileDetails?> fetchFileDetails(String trackRatingKey) async {
    final raw = await fetchBookMetadataRaw(trackRatingKey);
    return raw == null ? null : audioFileDetailsFromPlex(raw);
  }

  Future<List<PlexBook>> fetchCollections(String sectionKey) =>
      _fetchList('/library/sections/${_id(sectionKey)}/collections',
          fromJson: PlexBook.fromJson);

  /// Every narrator in the section, in one request.
  ///
  /// Plex has no narrator concept — audiobook libraries put it in Style, and
  /// Plex indexes Style, which is what makes narrator searchable and sortable
  /// without fetching each book's record separately.
  Future<List<PlexTag>> fetchNarrators(String sectionKey) async {
    final items = await _fetchList(
      '/library/sections/${_id(sectionKey)}/style',
      containerKey: 'Directory',
      fromJson: PlexTag.fromJson,
    );
    return items.where((s) => s.title.isNotEmpty).toList();
  }

  /// The books credited to one narrator (Style), server-side filtered.
  Future<List<PlexBook>> fetchBooksByNarrator(
          String sectionKey, String styleId) =>
      _fetchList('/library/sections/${_id(sectionKey)}/all',
          queryParameters: {'type': 9, 'style': styleId},
          fromJson: PlexBook.fromJson);

  Future<List<PlexBook>> searchBooks(String sectionKey, String query) =>
      _fetchList('/library/sections/${_id(sectionKey)}/search',
          queryParameters: {'type': 9, 'query': query},
          fromJson: PlexBook.fromJson);

  Future<List<PlexTrack>> fetchTracks(String bookRatingKey) async =>
      (await fetchBookProgress(bookRatingKey)).tracks;

  /// A book's files, in order, with the server's clock from the response's
  /// `Date` header (null when absent or unreadable). Each file carries Plex's
  /// progress for it, read fresh: sync's rules read this, never a cache.
  Future<({List<PlexTrack> tracks, DateTime? serverDate})> fetchBookProgress(
      String bookRatingKey) async {
    final response = await _client.get<Map<String, dynamic>>(
        '/library/metadata/${_id(bookRatingKey)}/children');
    final container = response.data?['MediaContainer'];
    final items = container is Map ? container['Metadata'] : null;
    final tracks = <PlexTrack>[];
    var skipped = 0;
    if (items is List) {
      for (final i in items) {
        try {
          tracks.add(PlexTrack.fromJson(i is Map<String, dynamic>
              ? i
              : Map<String, dynamic>.from(i as Map)));
        } catch (_) {
          skipped++;
        }
      }
    }
    if (skipped > 0) {
      AppLog.log('plex',
          'skipped $skipped unparseable tracks of book $bookRatingKey');
    }
    tracks.sort((a, b) => a.index.compareTo(b.index));
    DateTime? serverDate;
    try {
      final date = response.headers.value('date');
      if (date != null) serverDate = HttpDate.parse(date);
    } catch (_) {}
    return (tracks: tracks, serverDate: serverDate);
  }

  Future<void> reportTimeline({
    required String ratingKey,
    required String key,
    required int positionMs,
    required int durationMs,
    required String state,
  }) async {
    await _client.post<void>(
      '/:/timeline',
      queryParameters: {
        'ratingKey': ratingKey,
        'key': key,
        'state': state,
        'time': positionMs,
        'duration': durationMs,
        'hasMDE': 1,
      },
    );
  }
}
