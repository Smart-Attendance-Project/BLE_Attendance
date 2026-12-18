import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app_notice.dart';
import 'app_theme.dart';

const String kDefaultGitHubReleasesRepo = String.fromEnvironment(
  'GITHUB_RELEASES_REPO',
  defaultValue: '25CE101-MOKSH-CE-CSPIT/BLE_Attendance',
);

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
  });

  final String name;
  final String downloadUrl;
  final int sizeBytes;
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

enum InstallApkStatus { launched, needsPermission }

/// Parses release tags such as `v4.1.0-14-718b998`, `v4.1.0+14`, or `v4.1.0`.
///
/// Returns `null` for non-app release tags like `face-check-v1.0.0-...`.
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

ReleaseApkAsset? selectBestApkAsset(
  List<ReleaseApkAsset> assets,
  List<String> supportedAbis,
) {
  final apkAssets = assets.where((a) {
    final lower = a.name.toLowerCase();
    return lower.endsWith('.apk') && a.downloadUrl.isNotEmpty;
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

AppUpdateInfo? findLatestUpdateFromReleases(
  List<dynamic> releasesJson, {
  required String localVersionName,
  required int? localVersionCode,
  required List<String> supportedAbis,
}) {
  AppUpdateInfo? best;

  for (final item in releasesJson) {
    if (item is! Map) continue;
    if (item['draft'] == true || item['prerelease'] == true) continue;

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
      if (name.isNotEmpty && url.isNotEmpty) {
        assets.add(
          ReleaseApkAsset(name: name, downloadUrl: url, sizeBytes: size),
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

class AppUpdaterService {
  AppUpdaterService({
    Dio? dio,
    this.repo = kDefaultGitHubReleasesRepo,
  }) : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 8),
                receiveTimeout: const Duration(seconds: 15),
                headers: const {
                  'Accept': 'application/vnd.github+json',
                },
              ),
            );

  final Dio _dio;
  final String repo;

  static bool _autoCheckedThisSession = false;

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

  Future<AppUpdateInfo?> checkForUpdate() async {
    if (kIsWeb || !Platform.isAndroid || repo.trim().isEmpty) {
      return null;
    }
    final local = await getLocalAppInfo();
    final resp = await _dio.get<List<dynamic>>(
      'https://api.github.com/repos/$repo/releases',
      queryParameters: const {'per_page': 15},
    );
    final releases = resp.data;
    if (releases == null) return null;

    return findLatestUpdateFromReleases(
      releases,
      localVersionName: local.versionName,
      localVersionCode: local.versionCode,
      supportedAbis: local.supportedAbis,
    );
  }

  Future<String> downloadApk(
    AppUpdateInfo update, {
    required void Function(double? progress) onProgress,
    CancelToken? cancelToken,
  }) async {
    final tempDir = await getTemporaryDirectory();
    final updateDir = Directory('${tempDir.path}/apk_updates');
    if (await updateDir.exists()) {
      await for (final entity in updateDir.list()) {
        if (entity is File && entity.path.toLowerCase().endsWith('.apk')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } else {
      await updateDir.create(recursive: true);
    }

    final filePath = '${updateDir.path}/${update.asset.name}';
    await _dio.download(
      update.asset.downloadUrl,
      filePath,
      cancelToken: cancelToken,
      options: Options(
        receiveTimeout: const Duration(minutes: 5),
        headers: const {'Accept': 'application/octet-stream'},
      ),
      onReceiveProgress: (received, total) {
        final effectiveTotal = total > 0 ? total : update.asset.sizeBytes;
        if (effectiveTotal > 0) {
          onProgress((received / effectiveTotal).clamp(0.0, 1.0));
        } else {
          onProgress(null);
        }
      },
    );
    return filePath;
  }

  Future<InstallApkStatus> installApk(String filePath) async {
    final raw = await _kAppUpdaterChannel.invokeMapMethod<String, dynamic>(
      'installApk',
      {'filePath': filePath},
    );
    final status = raw?['status']?.toString();
    if (status == 'needs_permission') {
      return InstallApkStatus.needsPermission;
    }
    return InstallApkStatus.launched;
  }
}

final AppUpdaterService appUpdaterService = AppUpdaterService();

Future<void> checkForAppUpdateOnStartup(BuildContext context) async {
  if (kIsWeb || !Platform.isAndroid) return;
  if (AppUpdaterService._autoCheckedThisSession) return;
  AppUpdaterService._autoCheckedThisSession = true;

  try {
    final update = await appUpdaterService.checkForUpdate();
    if (update == null || !context.mounted) return;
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

  AppUpdateInfo? resolvedUpdate = preloadedUpdate;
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
    } catch (e) {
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
    showAppNotice(
      context,
      title: 'Up to Date',
      message: 'You already have the $verLabel installed.',
      kind: AppNoticeKind.success,
    );
    return;
  }

  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _AppUpdateInstallDialog(update: resolvedUpdate!),
  );
}

class _AppUpdateInstallDialog extends StatefulWidget {
  const _AppUpdateInstallDialog({required this.update});

  final AppUpdateInfo update;

  @override
  State<_AppUpdateInstallDialog> createState() =>
      _AppUpdateInstallDialogState();
}

class _AppUpdateInstallDialogState extends State<_AppUpdateInstallDialog> {
  final CancelToken _cancelToken = CancelToken();
  bool _downloading = false;
  bool _needsInstallPermission = false;
  double? _progress;
  String? _downloadedPath;
  String? _error;

  @override
  void dispose() {
    if (_downloading && !_cancelToken.isCancelled) {
      _cancelToken.cancel('Dialog closed');
    }
    super.dispose();
  }

  String _formatSizeMb(int bytes) {
    if (bytes <= 0) return '';
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<void> _startDownloadAndInstall() async {
    setState(() {
      _downloading = true;
      _needsInstallPermission = false;
      _progress = 0;
      _error = null;
    });
    try {
      final path = await appUpdaterService.downloadApk(
        widget.update,
        cancelToken: _cancelToken,
        onProgress: (value) {
          if (mounted) setState(() => _progress = value);
        },
      );
      if (!mounted) return;
      _downloadedPath = path;
      await _triggerInstall(path);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel || !mounted) return;
      setState(() {
        _downloading = false;
        _error = 'Download failed. Check your connection and retry.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = 'Could not prepare the update APK.';
      });
    }
  }

  Future<void> _triggerInstall(String path) async {
    try {
      final status = await appUpdaterService.installApk(path);
      if (!mounted) return;
      if (status == InstallApkStatus.needsPermission) {
        setState(() {
          _downloading = false;
          _needsInstallPermission = true;
        });
      } else {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = 'Failed to open Android package installer.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final sizeLabel = _formatSizeMb(widget.update.asset.sizeBytes);
    final pct = _progress != null ? '${(_progress! * 100).round()}%' : '';

    return AlertDialog(
      title: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: p.infoSoft,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.infoBorder),
            ),
            child: Icon(
              Icons.system_update_rounded,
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
                  'Update Available',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: p.heading,
                  ),
                ),
                Text(
                  [
                    widget.update.displayVersion,
                    if (sizeLabel.isNotEmpty) sizeLabel,
                  ].join(' · '),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.muted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _needsInstallPermission
                ? 'Allow "Install unknown apps" for BLE Attendance in the opened Settings screen, then tap Install Now.'
                : 'A newer version of BLE Attendance is ready. It will update directly over your installed app without clearing your login.',
            style: TextStyle(fontSize: 13.5, color: p.body, height: 1.38),
          ),
          if (_downloading) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(
              value: _progress,
              backgroundColor: p.border,
              color: p.accent,
              minHeight: 6,
              borderRadius: BorderRadius.circular(999),
            ),
            const SizedBox(height: 6),
            Text(
              pct.isNotEmpty ? 'Downloading APK… $pct' : 'Downloading APK…',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: p.muted,
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: p.crimsonSoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.crimsonBorder),
              ),
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.crimsonText,
                ),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(_downloading ? 'Cancel' : 'Later'),
        ),
        if (_needsInstallPermission && _downloadedPath != null)
          FilledButton.icon(
            onPressed: () => _triggerInstall(_downloadedPath!),
            icon: const Icon(Icons.install_mobile_rounded, size: 18),
            label: const Text('Install Now'),
          )
        else
          FilledButton.icon(
            onPressed: _downloading ? null : _startDownloadAndInstall,
            icon: const Icon(Icons.download_rounded, size: 18),
            label: Text(_error != null ? 'Retry' : 'Update Now'),
          ),
      ],
    );
  }
}
