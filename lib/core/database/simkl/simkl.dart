import 'package:animestream/core/database/simkl/login.dart';
import 'dart:io';
import 'dart:convert';

import 'package:animestream/core/app/env.dart';
import 'package:animestream/core/app/logging.dart';
import 'package:animestream/core/commons/enums.dart';
import 'package:animestream/core/data/secureStorage.dart';
import 'package:animestream/core/database/database.dart';
import 'package:animestream/core/database/simkl/types.dart';
import 'package:animestream/core/network/network.dart';

class Simkl extends Database {
  static String imageLink(String url, {bool fanart = false}) =>
      "https://wsrv.nl/?url=https://simkl.in/${fanart ? "fanart" : "posters"}/${url}${fanart ? "_w" : "_ca"}.webp";

  /// Resolves the Simkl ID using Simkl's modern Cloudflare-cached /redirect endpoint.
  /// Follows 0 redirects and extracts the canonical Simkl ID directly from the Location header.
  Future<int?> getIdFromRedirect({int? anilistId, int? malId}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final queryParam = anilistId != null ? 'anilist=$anilistId' : (malId != null ? 'mal=$malId' : null);
      if (queryParam == null) return null;

      final uri = Uri.parse("https://api.simkl.com/redirect?$queryParam");
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 4));
      request.followRedirects = false;
      final response = await request.close().timeout(const Duration(seconds: 4));
      final location = response.headers.value(HttpHeaders.locationHeader);

      if (location != null) {
        final match = RegExp(r'/anime/(\d+)').firstMatch(location);
        if (match != null) {
          return int.tryParse(match.group(1)!);
        }
      }
    } catch (e) {
      Logs.app.log("[SIMKL] Redirect lookup failed: ${e.runtimeType}");
    } finally {
      client.close(force: true);
    }
    return null;
  }

  Future<List<SimklSearchResult>> search(String query) async {
    final url =
        "https://api.simkl.com/search/anime?q=$query&client_id=${AnimeStreamEnvironment.simklClientId}";

    Logs.app.log("[SIMKL LOOKUP]: query=$query");

    final response = await get(
      Uri.parse(url),
      headers: await _authenticatedHeaders(),
    );

    Logs.app.log(
      "[SIMKL LOOKUP]: HTTP ${response.statusCode}: ${response.body}",
    );

    if (response.statusCode < 200 || response.statusCode > 299) {
      throw Exception(
        "ERR_COULDNT_FETCH_SIMKL_SEARCH_${response.statusCode}: ${response.body}",
      );
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! List) {
      Logs.app.log(
        "[SIMKL LOOKUP]: unexpected response type ${decoded.runtimeType}",
      );
      throw Exception("ERR_INVALID_SIMKL_SEARCH_RESPONSE");
    }

    final List<dynamic> res = decoded;
    Logs.app.log("[SIMKL LOOKUP]: results=${res.length}");

    List<SimklSearchResult> sr = [];
    res.forEach((it) {
      final simklId = it['ids']?['simkl_id'];
      Logs.app.log("[SIMKL LOOKUP]: resolved simklId=$simklId");

      sr.add(SimklSearchResult(
        cover: imageLink(it['poster']),
        id: simklId,
        title: {
          'english': it['title_en'] ?? it['title'],
          'romaji': it['title_romaji'] ?? it['title']
        },
      ));
    });

    return sr;
  }

  Future<SimklInfo> getAnimeInfo(int id) async {
    final url =
        "https://api.simkl.com/anime/$id?extended=full&client_id=${AnimeStreamEnvironment.simklClientId}";
    final res = await fetch(url);
    final datafied = SimklInfo.fromJson(res);
    return datafied;
  }

  /// Read-only Rewatch discovery. Call only after account eligibility is verified.
  /// This never starts a rewatch or modifies watch history.
  Future<List<SimklRewatchSession>> getRewatchSessions() async {
    final token = await SimklLogin.validAccessToken();
    if (token == null || token.isEmpty) return const [];

    final uri = Uri.https('api.simkl.com', '/sync/all-items/anime/all', {
      'allow_rewatch': 'yes',
      'extended': 'full',
      'episode_watched_at': 'yes',
    });
    final response = await get(uri, headers: await _authenticatedHeaders());
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Logs.app.log('[SIMKL REWATCH] Fetch failed: HTTP ${response.statusCode}');
      throw SimklException('Could not fetch Rewatch sessions', response.statusCode);
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map) throw const FormatException('Invalid SIMKL list response');
    // Log response shape only. Never log titles, IDs, dates, tokens, or values.
    String shapeOf(dynamic value) {
      if (value is Map) {
        final keys = value.keys.whereType<String>().toList()..sort();
        return '{${keys.join(',')}}';
      }
      if (value is List) return 'list(length=${value.length})';
      return value == null ? 'null' : value.runtimeType.toString();
    }

    Logs.app.log('[SIMKL REWATCH SHAPE] root=${shapeOf(payload)}');
    for (final category in ['anime', 'shows']) {
      final entries = payload[category];
      Logs.app.log('[SIMKL REWATCH SHAPE] $category=${shapeOf(entries)}');
      if (entries is! List) continue;
      // Inspect one rewatch entry only, to avoid excessive logs.
      Map? sample;
      for (final item in entries) {
        if (item is Map && item['is_rewatch'] == true) {
          sample = item;
          break;
        }
      }
      if (sample == null) continue;
      Logs.app.log('[SIMKL REWATCH SHAPE] $category rewatchEntry=${shapeOf(sample)}');
      final seasons = sample['seasons'];
      Logs.app.log('[SIMKL REWATCH SHAPE] $category.seasons=${shapeOf(seasons)}');
      final firstSeason = seasons is List && seasons.isNotEmpty
          ? seasons.first
          : seasons is Map && seasons.isNotEmpty ? seasons.values.first : null;
      if (firstSeason != null) {
        Logs.app.log('[SIMKL REWATCH SHAPE] $category.seasons.first=${shapeOf(firstSeason)}');
        if (firstSeason is Map) {
          for (final key in ['episodes', 'rewatch_episodes', 'watched_episodes']) {
            final episodes = firstSeason[key];
            if (episodes == null) continue;
            Logs.app.log('[SIMKL REWATCH SHAPE] $category.seasons.first.$key=${shapeOf(episodes)}');
            if (episodes is List && episodes.isNotEmpty) {
              Logs.app.log('[SIMKL REWATCH SHAPE] $category.seasons.first.$key.first=${shapeOf(episodes.first)}');
            }
          }
        }
      }
      for (final field in [
        'rewatch_episodes', 'episodes', 'rewatch', 'rewatches',
        'episode_watched_at', 'watched_episodes', 'show',
      ]) {
        final nested = sample[field];
        if (nested == null) continue;
        Logs.app.log('[SIMKL REWATCH SHAPE] $category.$field=${shapeOf(nested)}');
        if (nested is List && nested.isNotEmpty) {
          Logs.app.log('[SIMKL REWATCH SHAPE] $category.$field.first=${shapeOf(nested.first)}');
        }
        if (nested is Map) {
          for (final child in ['episodes', 'rewatch_episodes', 'watched_episodes']) {
            if (!nested.containsKey(child)) continue;
            final childValue = nested[child];
            Logs.app.log('[SIMKL REWATCH SHAPE] $category.$field.$child=${shapeOf(childValue)}');
            if (childValue is List && childValue.isNotEmpty) {
              Logs.app.log('[SIMKL REWATCH SHAPE] $category.$field.$child.first=${shapeOf(childValue.first)}');
            }
          }
        }
      }
    }
    final sessions = <SimklRewatchSession>[];
    for (final category in ['anime', 'shows']) {
      final entries = payload[category];
      if (entries is! List) continue;
      for (final entry in entries) {
        if (entry is! Map || entry['is_rewatch'] != true) continue;
        final ids = entry['show'] is Map ? entry['show']['ids'] : entry['ids'];
        final id = ids is Map ? (ids['simkl'] ?? ids['simkl_id']) : null;
        final sessionId = entry['rewatch_id'];
        if (id is! num || sessionId == null) continue;
        // Never infer session progress from global watched flags.
        final watchedEpisodes = <int>{};
        final seasons = entry['seasons'];
        if (seasons is List) {
          for (final season in seasons) {
            if (season is! Map) continue;
            final seasonNumber = int.tryParse('${season['number']}');
            if (seasonNumber != 1) continue;
            final episodes = season['episodes'];
            if (episodes is! List) continue;
            for (final episode in episodes) {
              if (episode is! Map) continue;
              final number = int.tryParse('${episode['number']}');
              final watchedAt = episode['watched_at'];
              if (number != null && number > 0 &&
                  watchedAt is String && watchedAt.trim().isNotEmpty) {
                watchedEpisodes.add(number);
              }
            }
          }
        }
        Logs.app.log('[SIMKL REWATCH] Session season 1 watched episodes: ${watchedEpisodes.length}');
        sessions.add(SimklRewatchSession(
          animeId: id.toInt(),
          rewatchId: sessionId.toString(),
          status: entry['rewatch_status']?.toString() ?? 'unknown',
          watchedEpisodes: watchedEpisodes,
        ));
      }
    }
    Logs.app.log('[SIMKL REWATCH] Read-only discovery: ${sessions.length} sessions');
    return sessions;
  }

  /// Record exactly one completed episode in an EXISTING active rewatch.
  /// Never creates a new session and never infers skipped episodes.
  Future<bool> recordCompletedRewatchEpisode({
    required int animeId,
    required int episodeNumber,
    required SimklRewatchSession session,
  }) async {
    if (animeId <= 0 || episodeNumber <= 0 ||
        !session.isActive || session.animeId != animeId ||
        int.tryParse(session.rewatchId) == null) {
      return false;
    }
    if (session.watchedEpisodes.contains(episodeNumber)) return true;
    final token = await SimklLogin.validAccessToken();
    if (token == null || token.isEmpty) return false;
    final headers = await _authenticatedHeaders();
    headers['Content-Type'] = 'application/json';
    final uri = Uri.https('api.simkl.com', '/sync/history', {
      'allow_rewatch': 'yes',
    });
    final response = await HTTP().post(
      uri,
      headers: headers,
      body: {
        'anime': [
          {
            'ids': {'simkl': animeId},
            'is_rewatch': true,
            'rewatch_id': int.parse(session.rewatchId),
            'seasons': [
              {
                'number': 1,
                'episodes': [
                  {
                    'number': episodeNumber,
                    'watched_at': DateTime.now().toUtc().toIso8601String(),
                  }
                ],
              }
            ],
          }
        ],
      },
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Logs.app.log('[SIMKL REWATCH] Episode write failed: HTTP ${response.statusCode}');
      return false;
    }
    if (response.body.trim().isEmpty) return false;
    final result = jsonDecode(response.body);
    if (result is! Map) return false;
    final added = result['added'];
    final episodesAdded = added is Map ? added['episodes'] : null;
    final accepted = episodesAdded is num && episodesAdded > 0;
    Logs.app.log('[SIMKL REWATCH] Episode write accepted: $accepted');
    return accepted;
  }

  Future<dynamic> fetch(String url) async {
    final res = await get(
      Uri.parse(url),
      headers: await _authenticatedHeaders(),
    );

    //since 2** means success
    if (res.statusCode < 200 || res.statusCode > 299) {
      throw Exception(
        "ERR_COULDNT_FETCH_SIMKL_${res.statusCode}: ${res.body}",
      );
    }
    return jsonDecode(res.body);
  }

  Future<Map<String, String>> _authenticatedHeaders() async {
    final token = await SimklLogin.validAccessToken();

    final headers = <String, String>{
      'Accept': 'application/json',
      'simkl-api-key': AnimeStreamEnvironment.simklClientId,
    };

    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }

    return headers;
  }
}
