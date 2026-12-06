import 'dart:async';
import 'dart:convert';

import 'package:animestream/core/app/env.dart';
import 'package:animestream/core/app/logging.dart';
import 'package:animestream/core/commons/enums.dart';
import 'package:animestream/core/data/secureStorage.dart';
import 'package:animestream/core/database/anilist/types.dart';
import 'package:animestream/core/database/database.dart';
import 'package:animestream/core/database/simkl/mutations.dart';
import 'package:animestream/core/database/simkl/types.dart';
// import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:animestream/core/network/network.dart';

class SimklLogin extends DatabaseLogin {
  static const callbackScheme = "auth.animestream://";

  @override
  Future<bool> initiateLogin() async {
    final clientId = AnimeStreamEnvironment.simklClientId;
    final clientSecret = AnimeStreamEnvironment.simklClientSecret;
    if (clientSecret.isEmpty || clientId.isEmpty) {
      throw Exception("Error: SIMKL CLIENT ID OR SECRET NOT PROVIDED!");
    }
    final authUrl = Uri.https("simkl.com", "/oauth/authorize", {
      'client_id': clientId,
      'response_type': "code",
      'redirect_uri': callbackScheme,
    });
    final res = await FlutterWebAuth2.authenticate(
        url: authUrl.toString(),
        callbackUrlScheme: callbackScheme.split(":")[0]);
    final code = Uri.parse(res).queryParameters['code'];
    if (code == null) {
      throw Exception("ERR_RECIEVED_AUTH_CODE_NULL");
    }
    final reqBody = jsonEncode({
      'code': code,
      'client_id': clientId,
      'client_secret': clientSecret,
      'redirect_uri': callbackScheme,
      'grant_type': "authorization_code"
    });
    final atres = await post(Uri.parse("https://api.simkl.com/oauth/token"),
        body: reqBody, headers: {'Content-Type': "application/json"});
    final json = jsonDecode(atres.body);
    final at = json['access_token'];

    if (at.isEmpty) throw Exception("ACCESS TOKEN IS NULL!");

    storeSecureVal(SecureStorageKey.simklToken, at);

    print("[SIMKL-LOGIN]: Login success, Access token saved!");
    return true;
  }

  @override
  Future<void> removeToken() async {
    cachedSubscriptionTier = null;
    cachedSubscriptionAt = null;
    await storeSecureVal(SecureStorageKey.simklToken, null);
    await storeSecureVal(SecureStorageKey.simklRefreshToken, null);
    await storeSecureVal(SecureStorageKey.simklTokenExpiry, null);
  }

  static Future<PCKECodeResult> getPkceCode() async {
    final url =
        "https://api.simkl.com/oauth/pin?client_id=${AnimeStreamEnvironment.simklClientId}";
    final res = await get(Uri.parse(url));
    if (res.statusCode != 200)
      throw new Exception("Couldnt Get Code for Login");
    final jsoned = jsonDecode(res.body);
    final expSeconds = Duration(seconds: int.parse(jsoned['expires_in']));
    final currentUtcTime = DateTime.now().toUtc();
    final codeData = PCKECodeResult(
      userCode: jsoned['user_code'],
      verificationUrl: jsoned['verification_url'],
      deviceCode: jsoned['device_code'],
      expiry: currentUtcTime.add(expSeconds),
      interval: jsoned['interval'],
    );
    return codeData;
  }

  //function to call for polling
  static Future<bool> verifyPkceCode(PCKECodeResult codeRes) async {
    final url =
        "https://api.simkl.com/oauth/pin/${codeRes.userCode}?client_id=${AnimeStreamEnvironment.simklClientId}";
    final Completer<bool> completer = Completer<bool>();
    int failCount = 0;
    Timer.periodic(Duration(seconds: codeRes.interval), (timer) async {
      //kill after 5 failed request attempts
      if (failCount > 5) {
        timer.cancel();
        completer.complete(false);
      } else if (DateTime.now().isAfter(codeRes.expiry)) {
        timer.cancel();
        completer.completeError(Exception("CODE_EXPIRED"));
      } else {
        try {
          final res = await get(Uri.parse(url));
          final jsoned = jsonDecode(res.body);

          //stop the timer and save the token
          if (jsoned['result'] == "OK") {
            storeSecureVal(SecureStorageKey.simklToken, jsoned['access_token']);
            print("[SIMKL-LOGIN]: Login success, Access token saved!");
            timer.cancel();
            completer.complete(true);
          }
        } catch (err) {
          print(err);
          failCount++;
        }
      }
    });
    return await completer.future;
  }

  static Future<SimklDeviceCodeResult> requestDeviceCode() async {
    final clientId = AnimeStreamEnvironment.simklClientId;
    if (clientId.isEmpty) {
      throw Exception("SIMKL_CLIENT_ID is missing from this build");
    }

    final res = await post(
      Uri.parse("https://api.simkl.com/oauth2/device"),
      headers: {
        'Accept': 'application/json',
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body: {
        'client_id': clientId,
        'scope': 'media:read media:write',
      },
    );

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception("SIMKL_DEVICE_CODE_FAILED_${res.statusCode}: ${res.body}");
    }

    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final deviceCode = data['device_code']?.toString() ?? '';
    final userCode = data['user_code']?.toString() ?? '';

    if (deviceCode.isEmpty || userCode.isEmpty) {
      throw Exception("SIMKL_DEVICE_CODE_RESPONSE_INVALID");
    }

    return SimklDeviceCodeResult(
      deviceCode: deviceCode,
      userCode: userCode,
      verificationUri:
          data['verification_uri']?.toString() ?? 'https://simkl.com/pin',
      verificationUriComplete: data['verification_uri_complete']?.toString(),
      expiresAt: DateTime.now().toUtc().add(
            Duration(
              seconds: int.tryParse(data['expires_in'].toString()) ?? 900,
            ),
          ),
      intervalSeconds: int.tryParse(data['interval'].toString()) ?? 5,
    );
  }

  static Future<bool> pollDeviceCode(
    SimklDeviceCodeResult code, {
    bool Function()? shouldCancel,
  }) async {
    final clientId = AnimeStreamEnvironment.simklClientId;
    if (clientId.isEmpty) {
      throw SimklDeviceAuthException(
        'missing_client_id',
        'SIMKL Client ID is missing from this build.',
      );
    }

    var interval = code.intervalSeconds;

    while (DateTime.now().toUtc().isBefore(code.expiresAt)) {
      if (shouldCancel?.call() ?? false) {
        throw SimklDeviceAuthException('cancelled', 'Login cancelled.');
      }

      await Future.delayed(Duration(seconds: interval));

      if (shouldCancel?.call() ?? false) {
        throw SimklDeviceAuthException('cancelled', 'Login cancelled.');
      }

      final res = await post(
        Uri.parse("https://api.simkl.com/oauth2/token"),
        headers: {
        'Accept': 'application/json',
        'Content-Type': 'application/x-www-form-urlencoded',
      },
        body: {
          'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
          'device_code': code.deviceCode,
          'client_id': clientId,
        },
      );

      Map<String, dynamic> data = {};
      if (res.body.isNotEmpty) {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) {
          data = decoded;
        }
      }

      final token = data['access_token']?.toString();
      final grantedScope = data['scope']?.toString() ?? '';
      if (res.statusCode >= 200 &&
          res.statusCode < 300 &&
          token != null &&
          token.isNotEmpty) {
        final grantedScopes = grantedScope
            .split(RegExp(r'\s+'))
            .where((scope) => scope.isNotEmpty)
            .toSet();

        if (grantedScope.isNotEmpty &&
            !grantedScopes.contains('media:write')) {
          throw SimklDeviceAuthException(
            'missing_write_scope',
            'SIMKL login succeeded, but media:write permission was not granted.',
          );
        }

        await _validateAccessToken(token);
        await _saveV2Tokens(data);
        print(
          "[SIMKL-LOGIN]: Device login success with media:write, access token validated and saved!",
        );
        return true;
      }

      final error = data['error']?.toString() ?? '';

      if (error == 'authorization_pending') {
        continue;
      }

      if (error == 'slow_down') {
        interval += 5;
        continue;
      }

      if (error == 'expired_token') {
        throw SimklDeviceAuthException(
          'expired_token',
          'The SIMKL code expired. Requesting a new code…',
        );
      }

      if (error == 'access_denied') {
        throw SimklDeviceAuthException(
          'access_denied',
          'SIMKL authorization was denied.',
        );
      }

      throw SimklDeviceAuthException(
        error.isEmpty ? 'token_error' : error,
        'SIMKL login failed (${res.statusCode}).',
      );
    }

    throw SimklDeviceAuthException(
      'expired_token',
      'The SIMKL code expired. Requesting a new code…',
    );
  }

  static Future<void> _validateAccessToken(String token) async {
    final clientId = AnimeStreamEnvironment.simklClientId;
    final res = await get(
      Uri.parse("https://api.simkl.com/users/settings"),
      headers: {
        'Accept': 'application/json',
        'Authorization': 'Bearer $token',
        'simkl-api-key': clientId,
      },
    );

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw SimklDeviceAuthException(
        'invalid_token',
        'SIMKL returned ${res.statusCode} while validating the login.',
      );
    }
  }

  /// Determine the tier only from explicit subscription indicators.
  /// Unrecognised responses stay Unknown rather than being assumed Free.
  static String subscriptionTier(Map<String, dynamic> settings) {
    final account = settings['account'];
    final user = settings['user'];
    final candidates = <dynamic>[
      settings['vip'], settings['pro'], settings['is_vip'], settings['is_pro'],
      settings['plan'], settings['subscription'], settings['tier'],
      settings['account_type'], settings['user_type'],
      if (account is Map) ...[
        account['vip'], account['pro'], account['is_vip'], account['is_pro'],
        account['type'], account['plan'], account['subscription'],
        account['tier'], account['account_type'],
      ],
      if (user is Map) ...[
        user['vip'], user['pro'], user['is_vip'], user['is_pro'],
        user['type'], user['plan'], user['subscription'], user['tier'],
      ],
    ];
    for (final value in candidates) {
      if (value is Map) {
        final tier = subscriptionTier(Map<String, dynamic>.from(value));
        if (tier != 'Unknown') return tier;
      }
      if (value is! String) continue;
      final tier = value.trim().toLowerCase();
      if (tier == 'vip' || tier == 'premium') return 'VIP';
      if (tier == 'pro') return 'PRO';
      if (tier == 'free' || tier == 'basic') return 'Free';
    }
    // Explicit true flags only; a false flag alone does not prove Free.
    for (final value in [settings, if (account is Map) account, if (user is Map) user]) {
      if (value['vip'] == true || value['is_vip'] == true) return 'VIP';
      if (value['pro'] == true || value['is_pro'] == true) return 'PRO';
    }
    return 'Unknown';
  }

  /// Diagnostic logs field presence and types only, never profile values.
  /// No usernames, IDs, tokens, URLs or raw JSON are logged.
  static void logSubscriptionDiagnostics(Map<String, dynamic> settings, String tier) {
    const fields = <String>{
      'vip', 'pro', 'is_vip', 'is_pro', 'plan', 'subscription',
      'tier', 'account_type', 'user_type', 'type', 'status',
      'expires_at', 'vip_expiration', 'pro_expiration',
    };
    String describe(dynamic object) {
      if (object is! Map) return 'absent';
      final names = fields.where((key) => object.containsKey(key)).toList()..sort();
      if (names.isEmpty) return 'no_known_fields';
      return names.map((key) {
        final value = object[key];
        final type = value == null ? 'null' :
            value is bool ? 'bool' :
            value is String ? 'string' :
            value is num ? 'number' :
            value is Map ? 'object' :
            value is List ? 'array' : 'other';
        return '$key:$type';
      }).join(',');
    }
    Logs.app.log('[SIMKL ACCOUNT] tier=$tier; '
        'root=[${describe(settings)}]; '
        'account=[${describe(settings['account'])}]; '
        'user=[${describe(settings['user'])}]');
  }

  static String? cachedSubscriptionTier;
  static DateTime? cachedSubscriptionAt;
  String? lastSubscriptionTier;

  static Future<String> getCachedSubscriptionTier() async {
    if (cachedSubscriptionTier != null && cachedSubscriptionAt != null &&
        DateTime.now().difference(cachedSubscriptionAt!) < const Duration(hours: 24)) {
      return cachedSubscriptionTier!;
    }
    final login = SimklLogin();
    await login.getUserProfile();
    return login.lastSubscriptionTier ?? 'Unknown';
  }

  Future<UserModal> getUserProfile() async {
    final url = "https://api.simkl.com/users/settings";
    final headers = await SimklMutation.getHeader();
    final res = await get(Uri.parse(url), headers: headers);

    if (res.statusCode == 401) {
      throw SimklException("Unauthorized - Invalid Token", 401);
    }

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw SimklException(
          "Failed to fetch simkl user profile", res.statusCode);
    }

    final jsoned = jsonDecode(res.body) as Map<String, dynamic>;
    lastSubscriptionTier = subscriptionTier(jsoned);
    cachedSubscriptionTier = lastSubscriptionTier;
    cachedSubscriptionAt = DateTime.now();
    logSubscriptionDiagnostics(jsoned, lastSubscriptionTier!);
    final user = (jsoned['user'] is Map<String, dynamic>)
        ? jsoned['user'] as Map<String, dynamic>
        : <String, dynamic>{};
    final account = (jsoned['account'] is Map<String, dynamic>)
        ? jsoned['account'] as Map<String, dynamic>
        : <String, dynamic>{};
    final ids = (user['ids'] is Map<String, dynamic>)
        ? user['ids'] as Map<String, dynamic>
        : <String, dynamic>{};

    final rawId = account['id'] ?? ids['simkl'] ?? jsoned['id'];
    final parsedId = rawId is int ? rawId : int.tryParse(rawId?.toString() ?? '');
    if (parsedId == null) {
      throw SimklException("SIMKL profile did not include a usable user id", 500);
    }

    return UserModal(
      avatar: user['avatar']?.toString(),
      banner: null,
      id: parsedId,
      name: user['name']?.toString() ?? 'SIMKL',
    );
  }

  static Future<bool> isLoggedIn() async {
    final token = await getSecureVal(SecureStorageKey.simklToken);
    if (token == null || token.isEmpty) {
      return false;
    }
    return true;
  }

  static Future<void>? _refreshInFlight;

  static Future<void> _saveV2Tokens(Map<String, dynamic> data) async {
    final token = data['access_token']?.toString();
    final refresh = data['refresh_token']?.toString();
    final seconds = int.tryParse(data['expires_in'].toString()) ?? 604800;
    if (token == null || token.isEmpty) {
      throw StateError('SIMKL token response missing access token');
    }
    if (refresh != null && refresh.isNotEmpty) {
      await storeSecureVal(SecureStorageKey.simklRefreshToken, refresh);
    }
    await storeSecureVal(SecureStorageKey.simklToken, token);
    await storeSecureVal(SecureStorageKey.simklTokenExpiry,
        DateTime.now().toUtc().add(Duration(seconds: seconds)).toIso8601String());
  }

  static Future<String?> validAccessToken() async {
    final expiry = DateTime.tryParse(
        await getSecureVal(SecureStorageKey.simklTokenExpiry) ?? '');
    if (expiry != null &&
        expiry.isBefore(DateTime.now().toUtc().add(const Duration(hours: 24)))) {
      await SimklLogin().refreshToken();
    }
    return getSecureVal(SecureStorageKey.simklToken);
  }

  @override
  Future<void> refreshToken() async {
    final pending = _refreshInFlight;
    if (pending != null) return pending;
    final task = _refreshV2();
    _refreshInFlight = task;
    try {
      await task;
    } finally {
      _refreshInFlight = null;
    }
  }

  static Future<void> _refreshV2() async {
    final refresh = await getSecureVal(SecureStorageKey.simklRefreshToken);
    if (refresh == null || refresh.isEmpty) return;
    final res = await post(Uri.parse('https://api.simkl.com/oauth2/token'),
      headers: {'Accept': 'application/json',
        'Content-Type': 'application/x-www-form-urlencoded'},
      body: {'grant_type': 'refresh_token', 'refresh_token': refresh,
        'client_id': AnimeStreamEnvironment.simklClientId});
    if (res.statusCode < 200 || res.statusCode >= 300) {
      Logs.app.log('[SIMKL AUTH] Refresh failed: HTTP ${res.statusCode}');
      throw SimklException('SIMKL token refresh failed', res.statusCode);
    }
    await _saveV2Tokens(jsonDecode(res.body) as Map<String, dynamic>);
    Logs.app.log('[SIMKL AUTH] Access token refreshed');
  }
}

class SimklDeviceAuthException implements Exception {
  final String code;
  final String message;

  const SimklDeviceAuthException(this.code, this.message);

  @override
  String toString() => message;
}

class SimklDeviceCodeResult {
  final String deviceCode;
  final String userCode;
  final String verificationUri;
  final String? verificationUriComplete;
  final DateTime expiresAt;
  final int intervalSeconds;

  const SimklDeviceCodeResult({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.verificationUriComplete,
    required this.expiresAt,
    required this.intervalSeconds,
  });
}

class PCKECodeResult {
  final String userCode;
  final String verificationUrl;
  final String deviceCode;
  final DateTime expiry;
  final int interval;

  PCKECodeResult({
    required this.userCode,
    required this.verificationUrl,
    required this.deviceCode,
    required this.expiry,
    required this.interval,
  });
}
