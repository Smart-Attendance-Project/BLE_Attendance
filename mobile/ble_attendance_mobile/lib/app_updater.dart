import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app_notice.dart';
import 'app_theme.dart';

final RegExp _kSafeApkFilenamePattern = RegExp(r'^[A-Za-z0-9._-]+\.apk$');
const Set<String> _kTrustedDownloadHosts = {
  'github.com',
  'api.github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
};

/// Validates and returns a bare APK filename safe for joining inside the cache dir.
String sanitizeApkFilename(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('/') ||
      trimmed.contains(r'\') ||
      trimmed.contains('..') ||
      !_kSafeApkFilenamePattern.hasMatch(trimmed)) {
    throw ArgumentError.value(name, 'name', 'Unsafe APK filename.');
  }
  return trimmed;
}

/// Returns true when [uri] points to a trusted GitHub HTTPS release host
/// (or loopback HTTP/HTTPS when [allowLoopback] is true for local tests).
bool isTrustedDownloadUri(Uri uri, {bool allowLoopback = true}) {
  final host = uri.host.toLowerCase();
  if (host.isEmpty || uri.userInfo.isNotEmpty) return false;
  if (allowLoopback &&
      (host == 'localhost' || host == '127.0.0.1' || host == '::1')) {
    return uri.scheme == 'http' || uri.scheme == 'https';
  }
  if (uri.scheme != 'https') return false;
  return _kTrustedDownloadHosts.contains(host);
}

const String kOverrideGitHubRepo = String.fromEnvironment(
  'GITHUB_RELEASES_REPO',
  defaultValue: '',
);

const List<String> kDefaultGitHubReleaseRepos = [
  'Smart-Attendance-Project/BLE_Attendance',
  'Smart-Attendance-Project/BLE-Attendance',
];

const String kTargetReleaseBranch = 'main';
const String _kCacheSubdir = 'apk_updates';
const String _kPartialSuffix = '.part';
const int _kMaxDownloadRetries = 5;

const MethodChannel _kAppUpdaterChannel = MethodChannel(
  'ble_attendance_mobile/app_updater',
);

class ParsedReleaseVersion {
  const ParsedReleaseVersion({
    required this.versionName,
    this.versionCode,
  });

  final String versionName;
  final int? versionCode;
}

class ReleaseApkAsset {
  const ReleaseApkAsset({
    required this.name,
    required this.downloadUrl,
    required this.sizeBytes,
    this.sha256,
    this.state,
  });

  final String name;
  final String downloadUrl;
  final int sizeBytes;
  final String? sha256;
  final String? state;
}

class AppUpdateInfo {
  const AppUpdateInfo({
    required this.tagName,
    required this.releaseName,
    required this.versionName,
    required this.versionCode,
    required this.releaseNotes,
    required this.asset,
    required this.htmlUrl,
  });

  final String tagName;
  final String releaseName;
  final String versionName;
  final int? versionCode;
  final String releaseNotes;
  final ReleaseApkAsset asset;
  final String htmlUrl;

  String get displayVersion =>
      versionCode != null ? 'v$versionName+$versionCode' : 'v$versionName';
}

class LocalAppInfo {
  const LocalAppInfo({
    required this.versionName,
    required this.versionCode,
    required this.supportedAbis,
  });

  final String versionName;
  final int? versionCode;
  final List<String> supportedAbis;
}

enum InstallApkStatus { launched, needsPermission }

sealed class UpdateDownloadState {
  const UpdateDownloadState();
}

class UpdateDownloadIdle extends UpdateDownloadState {
  const UpdateDownloadIdle();
}

class UpdateDownloadInProgress extends UpdateDownloadState {
  const UpdateDownloadInProgress(this.fraction);
  final double? fraction;
}

class UpdateDownloadReady extends UpdateDownloadState {
  const UpdateDownloadReady(this.filePath);
  final String filePath;
}

class UpdateDownloadNeedsPermission extends UpdateDownloadState {
  const UpdateDownloadNeedsPermission(this.filePath);
  final String filePath;
}

class UpdateDownloadFailed extends UpdateDownloadState {
  const UpdateDownloadFailed(this.message);
  final String message;
}

/// Parses CI release tags such as `v4.1.0-14-718b998`, `v4.1.0+14`, or `v4.1.0`.
///
/// Returns `null` for auxiliary releases like `face-check-v1.0.0-...`.
ParsedReleaseVersion? parseReleaseTagVersion(String tag) {
  final trimmed = tag.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.toLowerCase().startsWith('face-check')) return null;

  final match = RegExp(
    r'^v?(\d+\.\d+\.\d+)(?:[-+](\d+)(?:-[0-9a-fA-F]+)?)?$',
  ).firstMatch(trimmed);
  if (match == null) return null;

  final versionName = match.group(1)!;
  final codeStr = match.group(2);
  final versionCode = codeStr != null ? int.tryParse(codeStr) : null;
  return ParsedReleaseVersion(
    versionName: versionName,
    versionCode: versionCode,
  );
}

int compareSemver(String a, String b) {
  List<int> parseParts(String raw) {
    final cleaned = raw.split('+').first.split('-').first.trim();
    final pieces = cleaned.split('.');
    return [
      for (var i = 0; i < 3; i++)
        i < pieces.length ? (int.tryParse(pieces[i]) ?? 0) : 0,
    ];
  }

  final pa = parseParts(a);
  final pb = parseParts(b);
  for (var i = 0; i < 3; i++) {
    if (pa[i] != pb[i]) return pa[i].compareTo(pb[i]);
  }
  return 0;
}

bool isRemoteUpdateNewer({
  required String localVersionName,
  required int? localVersionCode,
  required String remoteVersionName,
  required int? remoteVersionCode,
}) {
  final semverCmp = compareSemver(remoteVersionName, localVersionName);
  if (semverCmp != 0) return semverCmp > 0;
  if (localVersionCode != null && remoteVersionCode != null) {
    return remoteVersionCode > localVersionCode;
  }
  return false;
}

/// Picks the device-appropriate uploaded APK asset (following BitChord's asset
/// filtering rules: uploaded only, main app APKs only, ABI split first).
ReleaseApkAsset? selectBestApkAsset(
  List<ReleaseApkAsset> assets,
  List<String> supportedAbis,
) {
  final apkAssets = assets.where((a) {
    final lower = a.name.toLowerCase();
    final uploadedOk = a.state == null || a.state == 'uploaded';
    return lower.endsWith('.apk') && a.downloadUrl.isNotEmpty && uploadedOk;
  }).toList();
  if (apkAssets.isEmpty) return null;

  final primaryAssets = apkAssets.where((a) {
    final lower = a.name.toLowerCase();
    return !lower.contains('face-check') && !lower.contains('face_check');
  }).toList();
  final candidates = primaryAssets.isNotEmpty ? primaryAssets : apkAssets;

  final normalizedAbis = supportedAbis.map((e) => e.toLowerCase()).toList();
  final wantsArm64 = normalizedAbis.any((a) => a.contains('arm64'));
  final wantsArm32 = normalizedAbis.any(
    (a) => a == 'armeabi-v7a' || a == 'armeabi',
  );

  if (wantsArm64) {
    for (final asset in candidates) {
      if (asset.name.toLowerCase().contains('arm64')) return asset;
    }
  }
  if (wantsArm32) {
    for (final asset in candidates) {
      final lower = asset.name.toLowerCase();
      if (lower.contains('arm32') || lower.contains('armeabi')) return asset;
    }
  }
  return candidates.first;
}

/// Selects the highest-version non-draft release targeting [targetBranch].
AppUpdateInfo? findLatestUpdateFromReleases(
  List<dynamic> releasesJson, {
  required String localVersionName,
  required int? localVersionCode,
  required List<String> supportedAbis,
  String? targetBranch = kTargetReleaseBranch,
}) {
  AppUpdateInfo? best;

  for (final item in releasesJson) {
    if (item is! Map) continue;
    if (item['draft'] == true || item['prerelease'] == true) continue;

    final commitish = item['target_commitish']?.toString().trim();
    if (targetBranch != null &&
        commitish != null &&
        commitish.isNotEmpty &&
        commitish != targetBranch) {
      continue;
    }

    final tagName = item['tag_name']?.toString() ?? '';
    final parsed = parseReleaseTagVersion(tagName);
    if (parsed == null) continue;

    final rawAssets = item['assets'] as List<dynamic>? ?? const [];
    final assets = <ReleaseApkAsset>[];
    for (final raw in rawAssets) {
      if (raw is! Map) continue;
      final name = raw['name']?.toString() ?? '';
      final url = raw['browser_download_url']?.toString() ?? '';
      final size = (raw['size'] as num?)?.toInt() ?? 0;
      final state = raw['state']?.toString();
      final rawDigest = raw['digest']?.toString() ?? '';
      final digest = rawDigest.startsWith('sha256:')
          ? rawDigest.substring('sha256:'.length)
          : (rawDigest.length == 64 ? rawDigest : null);
      if (name.isNotEmpty && url.isNotEmpty) {
        assets.add(
          ReleaseApkAsset(
            name: name,
            downloadUrl: url,
            sizeBytes: size,
            sha256: (digest != null && digest.length == 64) ? digest : null,
            state: state,
          ),
        );
      }
    }

    final bestAsset = selectBestApkAsset(assets, supportedAbis);
    if (bestAsset == null) continue;

    if (!isRemoteUpdateNewer(
      localVersionName: localVersionName,
      localVersionCode: localVersionCode,
      remoteVersionName: parsed.versionName,
      remoteVersionCode: parsed.versionCode,
    )) {
      continue;
    }

    final candidate = AppUpdateInfo(
      tagName: tagName,
      releaseName: (item['name']?.toString().trim().isNotEmpty ?? false)
          ? item['name'].toString().trim()
          : tagName,
      versionName: parsed.versionName,
      versionCode: parsed.versionCode,
      releaseNotes: item['body']?.toString() ?? '',
      asset: bestAsset,
      htmlUrl: item['html_url']?.toString() ?? '',
    );

    if (best == null ||
        isRemoteUpdateNewer(
          localVersionName: best.versionName,
          localVersionCode: best.versionCode,
          remoteVersionName: candidate.versionName,
          remoteVersionCode: candidate.versionCode,
        )) {
      best = candidate;
    }
  }

  return best;
}

class ParsedAtomReleaseEntry {
  const ParsedAtomReleaseEntry({
    required this.tagName,
    required this.title,
    required this.htmlUrl,
  });

  final String tagName;
  final String title;
  final String htmlUrl;
}

/// Parses GitHub `releases.atom` XML entries cleanly without REST API rate limits.
List<ParsedAtomReleaseEntry> parseReleaseTagsFromAtomXml(String xml) {
  final entries = <ParsedAtomReleaseEntry>[];
  final entryMatches = RegExp(
    r'<entry\b[^>]*>([\s\S]*?)</entry>',
    caseSensitive: false,
  ).allMatches(xml);

  for (final m in entryMatches) {
    final block = m.group(1) ?? '';
    final linkMatch = RegExp(
      r'''<link\b[^>]*href=["']([^"']+/releases/tag/([^"'/?#]+))["']''',
      caseSensitive: false,
    ).firstMatch(block);
    final rawTag = linkMatch != null ? Uri.decodeComponent(linkMatch.group(2)!) : '';
    final href = linkMatch?.group(1) ?? '';
    if (rawTag.isEmpty) continue;

    final titleMatch = RegExp(
      r'<title\b[^>]*>([\s\S]*?)</title>',
      caseSensitive: false,
    ).firstMatch(block);
    final rawTitle = (titleMatch?.group(1) ?? rawTag)
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .trim();

    entries.add(
      ParsedAtomReleaseEntry(
        tagName: rawTag,
        title: rawTitle.isEmpty ? rawTag : rawTitle,
        htmlUrl: href,
      ),
    );
  }
  return entries;
}

/// Parses `SHA256SUMS.txt` lines (`<sha256>  <filename>`) into verified APK assets.
List<ReleaseApkAsset> parseSha256SumsAssets(
  String sumsText, {
  required String repo,
  required String tagName,
}) {
  final assets = <ReleaseApkAsset>[];
  final encodedTag = Uri.encodeComponent(tagName);
  for (final rawLine in sumsText.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final match = RegExp(r'^([0-9a-fA-F]{64})\s+\*?([^\s]+)$').firstMatch(line);
    if (match == null) continue;
    final sha256 = match.group(1)!.toLowerCase();
    final filename = match.group(2)!;
    if (!filename.toLowerCase().endsWith('.apk')) continue;
    assets.add(
      ReleaseApkAsset(
        name: filename,
        downloadUrl:
            'https://github.com/$repo/releases/download/$encodedTag/$filename',
        sizeBytes: 0,
        sha256: sha256,
        state: 'uploaded',
      ),
    );
  }
  return assets;
}

bool _isTransientHttpStatus(int code) =>
    code == 408 || code == 425 || code == 429 || code >= 500;

class RetryableDownloadException implements Exception {
  RetryableDownloadException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Streams [url] into [partial], resuming via HTTP `Range` if [partial]
/// already holds bytes. Matches BitChord's `AppUpdateChecker.transfer` design:
/// plain identity bytes, 416 handling, 206 vs 200 fallback, and partial
/// preservation across user cancellation or transient drops.
Future<bool> transferApkWithResume(
  Uri url,
  File partial, {
  required bool Function() isCancelled,
  void Function(double? fraction)? onProgress,
  HttpClient Function()? clientFactory,
  int? fallbackTotalBytes,
  bool allowLoopback = true,
}) async {
  final have = await partial.exists() ? await partial.length() : 0;
  final client = (clientFactory ?? HttpClient.new)();
  client.connectionTimeout = const Duration(seconds: 15);
  try {
    if (isCancelled()) return false;
    var currentUri = url;
    HttpClientResponse? response;
    const maxRedirects = 8;

    for (var hop = 0; hop <= maxRedirects; hop++) {
      if (!isTrustedDownloadUri(currentUri, allowLoopback: allowLoopback)) {
        throw Exception('Untrusted update download URL');
      }
      final request = await client.getUrl(currentUri);
      request.followRedirects = false;
      // Plain bytes only so byte-range resumes align with file offsets on disk.
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set(HttpHeaders.acceptHeader, 'application/octet-stream');
      if (have > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
      }

      final candidate = await request.close();
      if (candidate.isRedirect) {
        await candidate.drain<void>();
        final location = candidate.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.trim().isEmpty) {
          throw Exception('Redirect missing Location header');
        }
        currentUri = currentUri.resolve(location.trim());
        continue;
      }
      response = candidate;
      break;
    }

    if (response == null) {
      throw Exception('Too many redirects while downloading update');
    }

    if (response.statusCode == 416) {
      await response.drain<void>();
      final contentRange = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      final totalSize = int.tryParse(contentRange?.split('/').last ?? '');
      if (totalSize != null && totalSize == have) {
        return true;
      }
      if (await partial.exists()) await partial.delete();
      throw RetryableDownloadException('Download restarted');
    }

    if (_isTransientHttpStatus(response.statusCode)) {
      await response.drain<void>();
      throw RetryableDownloadException(
        'Download failed: HTTP ${response.statusCode}',
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      throw Exception('Download failed: HTTP ${response.statusCode}');
    }

    var resumed = response.statusCode == 206 && have > 0;
    if (resumed) {
      final rangeHeader = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      final startStr = rangeHeader
          ?.replaceFirst('bytes ', '')
          .split('-')
          .first
          .trim();
      final start = int.tryParse(startStr ?? '');
      if (start != have) {
        await response.drain<void>();
        if (await partial.exists()) await partial.delete();
        throw RetryableDownloadException('Server resumed from the wrong offset');
      }
    }

    final offset = resumed ? have : 0;
    final remaining = response.contentLength > 0 ? response.contentLength : null;
    final total = remaining != null
        ? remaining + offset
        : (fallbackTotalBytes != null && fallbackTotalBytes > 0
            ? fallbackTotalBytes
            : null);

    var written = offset;
    final sink = partial.openWrite(
      mode: resumed ? FileMode.append : FileMode.write,
    );
    try {
      await for (final chunk in response) {
        if (isCancelled()) {
          await sink.flush();
          await sink.close();
          return false;
        }
        sink.add(chunk);
        written += chunk.length;
        if (onProgress != null) {
          onProgress(
            total != null && total > 0 ? (written / total).clamp(0.0, 1.0) : null,
          );
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (remaining != null && written != offset + remaining) {
      throw RetryableDownloadException('Connection closed early');
    }
    return true;
  } on SocketException catch (e) {
    throw RetryableDownloadException(e.message);
  } on HttpException catch (e) {
    throw RetryableDownloadException(e.message);
  } on TimeoutException {
    throw RetryableDownloadException('Connection timed out');
  } finally {
    client.close(force: true);
  }
}

class AppUpdaterService {
  AppUpdaterService({
    Dio? dio,
    List<String>? repos,
  })  : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 8),
                receiveTimeout: const Duration(seconds: 15),
                headers: const {
                  'Accept': 'application/vnd.github+json',
                  'User-Agent': 'BLE-Attendance-Android',
                },
              ),
            ),
        repos = repos ??
            [
              if (kOverrideGitHubRepo.trim().isNotEmpty)
                kOverrideGitHubRepo.trim(),
              ...kDefaultGitHubReleaseRepos,
            ];

  final Dio _dio;
  final List<String> repos;

  final ValueNotifier<AppUpdateInfo?> availableUpdate = ValueNotifier(null);
  final ValueNotifier<UpdateDownloadState> downloadState = ValueNotifier(
    const UpdateDownloadIdle(),
  );

  bool _downloadCancelled = false;
  bool _downloadActive = false;
  Future<void>? _downloadFuture;

  bool _autoCheckSucceeded = false;
  bool _autoPromptShown = false;
  Future<AppUpdateInfo?>? _inFlightAutoCheck;
  String? lastCheckedSource;

  @visibleForTesting
  void resetAutoCheckStateForTesting() {
    _autoCheckSucceeded = false;
    _autoPromptShown = false;
    _inFlightAutoCheck = null;
    availableUpdate.value = null;
  }

  Future<LocalAppInfo> getLocalAppInfo() async {
    if (kIsWeb || !Platform.isAndroid) {
      return const LocalAppInfo(
        versionName: '0.0.0',
        versionCode: null,
        supportedAbis: [],
      );
    }
    try {
      final raw = await _kAppUpdaterChannel.invokeMapMethod<String, dynamic>(
        'getAppInfo',
      );
      final name = raw?['versionName']?.toString() ?? '0.0.0';
      final code = (raw?['versionCode'] as num?)?.toInt();
      final abis = (raw?['supportedAbis'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
      return LocalAppInfo(
        versionName: name,
        versionCode: code,
        supportedAbis: abis,
      );
    } on PlatformException {
      rethrow;
    } catch (_) {
      return const LocalAppInfo(
        versionName: '0.0.0',
        versionCode: null,
        supportedAbis: ['arm64-v8a'],
      );
    }
  }

  Future<void> clearStaleCache() async {
    if (kIsWeb || !Platform.isAndroid) return;
    if (_downloadActive || downloadState.value is UpdateDownloadReady) return;
    try {
      final tempDir = await getTemporaryDirectory();
      final updateDir = Directory('${tempDir.path}/$_kCacheSubdir');
      if (!await updateDir.exists()) return;
      await for (final entity in updateDir.list()) {
        if (entity is File && !entity.path.endsWith(_kPartialSuffix)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<({AppUpdateInfo? update, bool succeeded, Object? error})>
      _checkRepoViaAtom(String repo, LocalAppInfo local) async {
    try {
      final atomResp = await _dio.get<String>(
        'https://github.com/$repo/releases.atom',
        options: Options(
          responseType: ResponseType.plain,
          headers: const {'Accept': 'application/atom+xml,application/xml,*/*'},
        ),
      );
      final atomXml = atomResp.data;
      if (atomXml == null || atomXml.isEmpty) {
        return (update: null, succeeded: true, error: null);
      }

      final entries = parseReleaseTagsFromAtomXml(atomXml);
      AppUpdateInfo? best;
      for (final entry in entries) {
        final parsed = parseReleaseTagVersion(entry.tagName);
        if (parsed == null) continue;
        if (!isRemoteUpdateNewer(
          localVersionName: local.versionName,
          localVersionCode: local.versionCode,
          remoteVersionName: parsed.versionName,
          remoteVersionCode: parsed.versionCode,
        )) {
          continue;
        }
        if (best != null &&
            !isRemoteUpdateNewer(
              localVersionName: best.versionName,
              localVersionCode: best.versionCode,
              remoteVersionName: parsed.versionName,
              remoteVersionCode: parsed.versionCode,
            )) {
          continue;
        }

        try {
          final encodedTag = Uri.encodeComponent(entry.tagName);
          final sumsResp = await _dio.get<String>(
            'https://github.com/$repo/releases/download/$encodedTag/SHA256SUMS.txt',
            options: Options(responseType: ResponseType.plain),
          );
          final sumsText = sumsResp.data;
          if (sumsText == null || sumsText.isEmpty) continue;
          final assets = parseSha256SumsAssets(
            sumsText,
            repo: repo,
            tagName: entry.tagName,
          );
          final bestAsset = selectBestApkAsset(assets, local.supportedAbis);
          if (bestAsset == null) continue;

          best = AppUpdateInfo(
            tagName: entry.tagName,
            releaseName: entry.title,
            versionName: parsed.versionName,
            versionCode: parsed.versionCode,
            releaseNotes: '',
            asset: bestAsset,
            htmlUrl: entry.htmlUrl,
          );
        } catch (_) {
          continue;
        }
      }
      return (update: best, succeeded: true, error: null);
    } catch (e) {
      return (update: null, succeeded: false, error: e);
    }
  }

  Future<({AppUpdateInfo? update, bool succeeded, Object? error})> _checkRepo(
    String repo,
    LocalAppInfo local,
  ) async {
    try {
      final resp = await _dio.get<List<dynamic>>(
        'https://api.github.com/repos/$repo/releases',
        queryParameters: const {'per_page': 20},
      );
      final releases = resp.data;
      if (releases == null) {
        return (update: null, succeeded: true, error: null);
      }
      final found = findLatestUpdateFromReleases(
        releases,
        localVersionName: local.versionName,
        localVersionCode: local.versionCode,
        supportedAbis: local.supportedAbis,
        targetBranch: kTargetReleaseBranch,
      );
      return (update: found, succeeded: true, error: null);
    } on DioException catch (e) {
      // Fall back to Atom + SHA256SUMS.txt when REST API hits rate limits
      // or transient gateway/timeout errors, without masking 404 private repos.
      final status = e.response?.statusCode;
      if (status != 404) {
        final atomResult = await _checkRepoViaAtom(repo, local);
        if (atomResult.succeeded) return atomResult;
      }
      return (update: null, succeeded: false, error: e);
    } catch (e) {
      return (update: null, succeeded: false, error: e);
    }
  }

  /// Queries all configured repos (falling back to Atom when REST is throttled)
  /// and returns the highest-version release. Throws if no repo is reachable.
  Future<AppUpdateInfo?> checkForUpdate() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    final local = await getLocalAppInfo();
    return checkForUpdateWithLocalInfo(local);
  }

  @visibleForTesting
  Future<AppUpdateInfo?> checkForUpdateWithLocalInfo(LocalAppInfo local) async {
    final visited = <String>{};
    AppUpdateInfo? best;
    var anySucceeded = false;
    Object? lastError;

    for (final repo in repos) {
      final trimmed = repo.trim();
      if (trimmed.isEmpty || !visited.add(trimmed)) continue;
      final res = await _checkRepo(trimmed, local);
      if (res.succeeded) {
        anySucceeded = true;
      } else if (res.error != null) {
        lastError = res.error;
      }
      final candidate = res.update;
      if (candidate == null) continue;
      if (best == null ||
          isRemoteUpdateNewer(
            localVersionName: best.versionName,
            localVersionCode: best.versionCode,
            remoteVersionName: candidate.versionName,
            remoteVersionCode: candidate.versionCode,
          )) {
        best = candidate;
      }
    }

    if (!anySucceeded && lastError != null) {
      lastCheckedSource = null;
      throw lastError;
    }

    lastCheckedSource = best != null
        ? 'Found ${best.displayVersion}'
        : 'Checked ${visited.join(", ")}';
    availableUpdate.value = best;
    return best;
  }

  Future<void> startDownload(AppUpdateInfo update) async {
    if (_downloadActive) return;
    if (_downloadFuture != null) {
      await _downloadFuture;
    }
    _downloadCancelled = false;
    _downloadActive = true;
    final future = _runDownloadWithRetries(update);
    _downloadFuture = future;
    try {
      await future;
    } finally {
      _downloadActive = false;
    }
  }

  Future<void> _runDownloadWithRetries(AppUpdateInfo update) async {
    downloadState.value = const UpdateDownloadInProgress(0);

    try {
      final safeFilename = sanitizeApkFilename(update.asset.name);
      final downloadUri = Uri.tryParse(update.asset.downloadUrl);
      if (downloadUri == null ||
          !isTrustedDownloadUri(downloadUri, allowLoopback: false)) {
        downloadState.value = const UpdateDownloadFailed(
          'Untrusted update download source.',
        );
        return;
      }
      final expectedSha256 = update.asset.sha256?.trim() ?? '';
      if (expectedSha256.isEmpty) {
        downloadState.value = const UpdateDownloadFailed(
          'Update integrity checksum is missing.',
        );
        return;
      }

      final tempDir = await getTemporaryDirectory();
      final updateDir = Directory('${tempDir.path}/$_kCacheSubdir');
      await updateDir.create(recursive: true);

      final target = File('${updateDir.path}/$safeFilename');
      final partial = File('${target.path}$_kPartialSuffix');

      await for (final entity in updateDir.list()) {
        if (entity is File && entity.path != partial.path) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }

      var attempt = 0;
      while (true) {
        try {
          final completed = await transferApkWithResume(
            downloadUri,
            partial,
            isCancelled: () => _downloadCancelled,
            fallbackTotalBytes: update.asset.sizeBytes,
            allowLoopback: false,
            onProgress: (fraction) {
              if (!_downloadCancelled) {
                downloadState.value = UpdateDownloadInProgress(fraction);
              }
            },
          );
          if (!completed || _downloadCancelled) {
            downloadState.value = const UpdateDownloadIdle();
            return;
          }

          final verified = await _kAppUpdaterChannel
              .invokeMapMethod<String, dynamic>('verifyApk', {
            'filePath': partial.path,
            'expectedSize': update.asset.sizeBytes,
            'expectedSha256': expectedSha256,
          });
          if (verified?['valid'] != true) {
            if (await partial.exists()) await partial.delete();
            final reason = verified?['reason']?.toString() ??
                'Downloaded APK failed verification';
            downloadState.value = UpdateDownloadFailed(reason);
            return;
          }

          if (await target.exists()) await target.delete();
          await partial.rename(target.path);
          downloadState.value = UpdateDownloadReady(target.path);
          return;
        } on RetryableDownloadException catch (e) {
          if (_downloadCancelled) {
            downloadState.value = const UpdateDownloadIdle();
            return;
          }
          attempt++;
          if (attempt > _kMaxDownloadRetries) {
            downloadState.value = UpdateDownloadFailed(e.message);
            return;
          }
          final waitMs = 1000 << (attempt - 1);
          await Future<void>.delayed(Duration(milliseconds: waitMs));
        } catch (e) {
          if (_downloadCancelled) {
            downloadState.value = const UpdateDownloadIdle();
          } else {
            downloadState.value = UpdateDownloadFailed(
              'Download failed. Check your network and try again.',
            );
          }
          return;
        }
      }
    } catch (_) {
      downloadState.value = const UpdateDownloadFailed(
        'Could not prepare temporary storage for the update.',
      );
    }
  }

  void cancelDownload() {
    _downloadCancelled = true;
    downloadState.value = const UpdateDownloadIdle();
  }

  Future<void> installReadyApk(String filePath, AppUpdateInfo update) async {
    try {
      final raw = await _kAppUpdaterChannel.invokeMapMethod<String, dynamic>(
        'installApk',
        {
          'filePath': filePath,
          'expectedSize': update.asset.sizeBytes,
          'expectedSha256': update.asset.sha256,
        },
      );
      if (raw?['status']?.toString() == 'needs_permission') {
        downloadState.value = UpdateDownloadNeedsPermission(filePath);
      } else {
        downloadState.value = UpdateDownloadReady(filePath);
      }
    } on PlatformException catch (e) {
      downloadState.value = UpdateDownloadFailed(
        e.message ?? 'Could not open Android package installer.',
      );
    } catch (_) {
      downloadState.value = const UpdateDownloadFailed(
        'Could not open Android package installer.',
      );
    }
  }
}

final AppUpdaterService appUpdaterService = AppUpdaterService();

Future<void> checkForAppUpdateOnStartup(BuildContext context) async {
  if (kIsWeb || !Platform.isAndroid) return;
  if (appUpdaterService._autoPromptShown) return;

  try {
    AppUpdateInfo? update = appUpdaterService.availableUpdate.value;
    if (update == null && !appUpdaterService._autoCheckSucceeded) {
      await appUpdaterService.clearStaleCache();
      final future = appUpdaterService._inFlightAutoCheck ??=
          appUpdaterService.checkForUpdate();
      try {
        update = await future;
        appUpdaterService._autoCheckSucceeded = true;
      } finally {
        if (identical(appUpdaterService._inFlightAutoCheck, future)) {
          appUpdaterService._inFlightAutoCheck = null;
        }
      }
    }
    if (update == null ||
        !context.mounted ||
        appUpdaterService._autoPromptShown) {
      return;
    }
    appUpdaterService._autoPromptShown = true;
    await showAppUpdateDialog(
      context,
      preloadedUpdate: update,
      checkIfNone: false,
    );
  } catch (_) {
    // Silent on startup — network/rate-limit errors never block normal usage.
  }
}

Future<void> showAppUpdateDialog(
  BuildContext context, {
  AppUpdateInfo? preloadedUpdate,
  bool checkIfNone = true,
}) async {
  if (kIsWeb || !Platform.isAndroid) {
    showAppNotice(
      context,
      title: 'In-App Updates',
      message: 'Direct APK updates are available on Android devices.',
      kind: AppNoticeKind.info,
    );
    return;
  }

  var resolvedUpdate = preloadedUpdate ?? appUpdaterService.availableUpdate.value;
  LocalAppInfo? localInfo;
  if (resolvedUpdate == null && checkIfNone) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(width: 16),
              Expanded(child: Text('Checking for updates…')),
            ],
          ),
        ),
      ),
    );
    try {
      localInfo = await appUpdaterService.getLocalAppInfo();
      resolvedUpdate = await appUpdaterService.checkForUpdate();
    } catch (_) {
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      if (context.mounted) {
        showAppNotice(
          context,
          title: 'Update Check Failed',
          message: 'Could not reach GitHub Releases. Please try again later.',
          kind: AppNoticeKind.warning,
        );
      }
      return;
    }
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
  }

  if (resolvedUpdate == null) {
    if (!context.mounted) return;
    final verLabel = localInfo != null && localInfo.versionCode != null
        ? 'v${localInfo.versionName}+${localInfo.versionCode}'
        : 'latest version';
    final sourceNote = appUpdaterService.lastCheckedSource;
    showAppNotice(
      context,
      title: 'Up to Date',
      message: sourceNote != null
          ? 'You already have $verLabel installed ($sourceNote).'
          : 'You already have $verLabel installed.',
      kind: AppNoticeKind.success,
    );
    return;
  }

  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => AppUpdateInstallDialog(update: resolvedUpdate!),
  );
}

class AppUpdateInstallDialog extends StatelessWidget {
  const AppUpdateInstallDialog({super.key, required this.update});

  final AppUpdateInfo update;

  String _formatSizeMb(int bytes) {
    if (bytes <= 0) return '';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _cleanNotes(String raw) {
    return raw
        .replaceAll(RegExp(r'^#{1,6}\s*', multiLine: true), '')
        .replaceAll('**', '')
        .replaceAll('`', '')
        .trim();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sizeLabel = _formatSizeMb(update.asset.sizeBytes);
    final notes = _cleanNotes(update.releaseNotes);

    return ValueListenableBuilder<UpdateDownloadState>(
      valueListenable: appUpdaterService.downloadState,
      builder: (context, state, _) {
        final isDownloading = state is UpdateDownloadInProgress;
        final isReady = state is UpdateDownloadReady;
        final needsPermission = state is UpdateDownloadNeedsPermission;
        final failed = state is UpdateDownloadFailed ? state : null;
        final fraction = state is UpdateDownloadInProgress ? state.fraction : null;

        final String statusMessage;
        if (isDownloading) {
          final pct = fraction != null ? ' (${(fraction * 100).round()}%)' : '';
          statusMessage = 'Downloading ${update.displayVersion}$pct…';
        } else if (isReady) {
          statusMessage =
              'Verified & ready to install ${update.displayVersion}.';
        } else if (needsPermission) {
          statusMessage =
              'Allow "Install unknown apps" in Settings, then tap Install Now.';
        } else if (failed != null) {
          statusMessage = 'Download failed for ${update.displayVersion}.';
        } else {
          statusMessage =
              'A new update from main branch is ready. Installs cleanly over your app.';
        }

        return Dialog(
          backgroundColor: p.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: isDark ? p.borderStrong : p.border),
          ),
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: p.infoSoft,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: p.infoBorder),
                            ),
                            child: Icon(
                              isReady
                                  ? Icons.install_mobile_rounded
                                  : Icons.system_update_rounded,
                              size: 20,
                              color: p.infoText,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Software Update',
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w800,
                                    color: p.heading,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: p.surfaceSubtle,
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(color: p.border),
                                  ),
                                  child: Text(
                                    [
                                      update.displayVersion,
                                      if (sizeLabel.isNotEmpty) sizeLabel,
                                    ].join(' · '),
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: p.muted,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Text(
                        statusMessage,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: p.body,
                          height: 1.4,
                        ),
                      ),
                      if (isDownloading) ...[
                        const SizedBox(height: 14),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: LinearProgressIndicator(
                            value: fraction,
                            minHeight: 5,
                            backgroundColor: p.border,
                            color: p.accent,
                          ),
                        ),
                      ],
                      if (failed != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: p.crimsonSoft,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: p.crimsonBorder),
                          ),
                          child: Text(
                            failed.message,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: p.crimsonText,
                            ),
                          ),
                        ),
                      ],
                      if (notes.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Text(
                          "WHAT'S NEW",
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.6,
                            color: p.muted,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Container(
                          constraints: const BoxConstraints(maxHeight: 160),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: p.canvasBg,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: p.border),
                          ),
                          child: SingleChildScrollView(
                            child: Text(
                              notes,
                              style: TextStyle(
                                fontSize: 12,
                                color: p.body,
                                height: 1.38,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Divider(height: 1, thickness: 1, color: p.border),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                  child: _buildActions(context, p, state),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildActions(
    BuildContext context,
    AppPalette p,
    UpdateDownloadState state,
  ) {
    if (state is UpdateDownloadInProgress) {
      return Row(
        children: [
          Expanded(
            child: OutlinedButton(
              onPressed: () {
                appUpdaterService.cancelDownload();
                Navigator.of(context).pop();
              },
              style: OutlinedButton.styleFrom(
                foregroundColor: p.crimsonText,
                side: BorderSide(color: p.crimsonBorder),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: const Text(
                'Cancel',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              style: FilledButton.styleFrom(
                backgroundColor: p.primaryBtnBg,
                foregroundColor: p.primaryBtnFg,
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              child: const Text(
                'Hide',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      );
    }

    if (state is UpdateDownloadReady ||
        state is UpdateDownloadNeedsPermission) {
      final path = state is UpdateDownloadReady
          ? state.filePath
          : (state as UpdateDownloadNeedsPermission).filePath;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            onPressed: () async {
              await appUpdaterService.installReadyApk(path, update);
              if (appUpdaterService.downloadState.value
                      is UpdateDownloadReady &&
                  context.mounted) {
                Navigator.of(context).pop();
              }
            },
            style: FilledButton.styleFrom(
              backgroundColor: p.primaryBtnBg,
              foregroundColor: p.primaryBtnFg,
            ),
            icon: const Icon(Icons.install_mobile_rounded, size: 18),
            label: const Text('Install Now'),
          ),
          const SizedBox(height: 6),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(foregroundColor: p.muted),
            child: const Text('Later'),
          ),
        ],
      );
    }

    final isRetry = state is UpdateDownloadFailed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton.icon(
          onPressed: () => unawaited(appUpdaterService.startDownload(update)),
          style: FilledButton.styleFrom(
            backgroundColor: p.primaryBtnBg,
            foregroundColor: p.primaryBtnFg,
          ),
          icon: const Icon(Icons.download_rounded, size: 18),
          label: Text(isRetry ? 'Try Again' : 'Download Now'),
        ),
        const SizedBox(height: 6),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(foregroundColor: p.muted),
          child: const Text('Remind Me Later'),
        ),
      ],
    );
  }
}
