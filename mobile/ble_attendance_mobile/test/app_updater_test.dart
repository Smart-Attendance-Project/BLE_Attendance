import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_attendance_mobile/app_theme.dart';
import 'package:ble_attendance_mobile/app_updater.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _MockUpdaterAdapter implements HttpClientAdapter {
  _MockUpdaterAdapter(this._handler);

  final Future<ResponseBody> Function(RequestOptions options) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _handler(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  group('AppUpdater version parsing & selection', () {
    test('parseReleaseTagVersion parses CI release tags and ignores face-check', () {
      final v1 = parseReleaseTagVersion('v4.1.0-14-718b998');
      expect(v1, isNotNull);
      expect(v1!.versionName, '4.1.0');
      expect(v1.versionCode, 14);

      final v2 = parseReleaseTagVersion('v4.1.0+15');
      expect(v2, isNotNull);
      expect(v2!.versionName, '4.1.0');
      expect(v2.versionCode, 15);

      final v3 = parseReleaseTagVersion('4.2.0');
      expect(v3, isNotNull);
      expect(v3!.versionName, '4.2.0');
      expect(v3.versionCode, isNull);

      expect(parseReleaseTagVersion('face-check-v1.0.0-1-7ae63ef'), isNull);
    });

    test('isRemoteUpdateNewer compares semver then versionCode', () {
      expect(
        isRemoteUpdateNewer(
          localVersionName: '4.1.0',
          localVersionCode: 13,
          remoteVersionName: '4.1.0',
          remoteVersionCode: 14,
        ),
        isTrue,
      );
      expect(
        isRemoteUpdateNewer(
          localVersionName: '4.1.0',
          localVersionCode: 14,
          remoteVersionName: '4.1.0',
          remoteVersionCode: 14,
        ),
        isFalse,
      );
      expect(
        isRemoteUpdateNewer(
          localVersionName: '4.1.0',
          localVersionCode: 99,
          remoteVersionName: '4.2.0',
          remoteVersionCode: 15,
        ),
        isTrue,
      );
    });

    test('selectBestApkAsset chooses uploaded ABI-matched main APK', () {
      final assets = [
        ReleaseApkAsset(
          name: 'ble_attendance-arm64-v4.1.0-14-abc1234.apk',
          downloadUrl: 'https://example.com/uploading.apk',
          sizeBytes: 3000,
          state: 'starter',
        ),
        const ReleaseApkAsset(
          name: 'face-check-arm64.apk',
          downloadUrl: 'https://example.com/fc.apk',
          sizeBytes: 1000,
          state: 'uploaded',
        ),
        const ReleaseApkAsset(
          name: 'ble_attendance-arm32-v4.1.0-14-abc1234.apk',
          downloadUrl: 'https://example.com/arm32.apk',
          sizeBytes: 2000,
          state: 'uploaded',
        ),
        const ReleaseApkAsset(
          name: 'ble_attendance-arm64-v4.1.0-14-abc1234.apk',
          downloadUrl: 'https://example.com/arm64.apk',
          sizeBytes: 3000,
          state: 'uploaded',
        ),
      ];

      expect(
        selectBestApkAsset(assets, ['arm64-v8a', 'armeabi-v7a'])?.name,
        'ble_attendance-arm64-v4.1.0-14-abc1234.apk',
      );
      expect(
        selectBestApkAsset(assets, ['armeabi-v7a'])?.name,
        'ble_attendance-arm32-v4.1.0-14-abc1234.apk',
      );
    });

    test('findLatestUpdateFromReleases filters to main branch & extracts sha256', () {
      final digest = 'a' * 64;
      final releases = [
        {
          'tag_name': 'v4.9.0-99-moksh',
          'target_commitish': 'MOKSH',
          'draft': false,
          'prerelease': false,
          'assets': [
            {
              'name': 'ble_attendance-arm64-v4.9.0-99-moksh.apk',
              'browser_download_url': 'https://example.com/moksh.apk',
              'state': 'uploaded',
              'size': 5000,
            },
          ],
        },
        {
          'tag_name': 'v4.1.0-15-def5678',
          'name': 'BLE Attendance 4.1.0+15',
          'target_commitish': 'main',
          'draft': false,
          'prerelease': false,
          'body': '## Changes\n- Unified login & dark mode',
          'html_url': 'https://github.com/example/releases/tag/v4.1.0-15-def5678',
          'assets': [
            {
              'name': 'ble_attendance-arm64-v4.1.0-15-def5678.apk',
              'browser_download_url': 'https://example.com/app15.apk',
              'state': 'uploaded',
              'digest': 'sha256:$digest',
              'size': 25000000,
            },
          ],
        },
      ];

      final update = findLatestUpdateFromReleases(
        releases,
        localVersionName: '4.1.0',
        localVersionCode: 13,
        supportedAbis: ['arm64-v8a'],
      );
      expect(update, isNotNull);
      expect(update!.versionCode, 15);
      expect(update.asset.name, 'ble_attendance-arm64-v4.1.0-15-def5678.apk');
      expect(update.asset.sha256, digest);
    });
  });

  group('Resumable HTTP Range transfer (BitChord pattern)', () {
    late HttpServer server;
    late Directory tempDir;
    late Uint8List payload;
    bool supportsRange = true;
    final recordedRanges = <String?>[];

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('ble_updater_test_');
      payload = Uint8List.fromList(
        List<int>.generate(150000, (i) => i % 251),
      );
      supportsRange = true;
      recordedRanges.clear();

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        recordedRanges.add(range);
        final start = range != null
            ? int.tryParse(
                range.replaceFirst('bytes=', '').replaceAll('-', ''),
              )
            : null;
        if (!supportsRange || start == null) {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentLength = payload.length;
          request.response.add(payload);
          await request.response.close();
          return;
        }
        if (start >= payload.length) {
          request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */${payload.length}',
          );
          await request.response.close();
          return;
        }
        final tail = payload.sublist(start);
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.contentLength = tail.length;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${payload.length - 1}/${payload.length}',
        );
        request.response.add(tail);
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    Uri apkUri() => Uri.parse('http://127.0.0.1:${server.port}/app.apk');

    test('fresh download writes full payload', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final partial = File('${tempDir.path}/fresh.apk.part');
        final ok = await transferApkWithResume(
          apkUri(),
          partial,
          isCancelled: () => false,
        );
        expect(ok, isTrue);
        expect(await partial.readAsBytes(), payload);
        expect(recordedRanges.single, isNull);
      }, _DirectHttpOverrides());
    });

    test('partial download resumes with HTTP Range header', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final partial = File('${tempDir.path}/resumed.apk.part');
        await partial.writeAsBytes(payload.sublist(0, 50000));
        final ok = await transferApkWithResume(
          apkUri(),
          partial,
          isCancelled: () => false,
        );
        expect(ok, isTrue);
        expect(await partial.readAsBytes(), payload);
        expect(recordedRanges.single, 'bytes=50000-');
      }, _DirectHttpOverrides());
    });

    test('already-complete partial (416) succeeds cleanly', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final partial = File('${tempDir.path}/complete.apk.part');
        await partial.writeAsBytes(payload);
        final ok = await transferApkWithResume(
          apkUri(),
          partial,
          isCancelled: () => false,
        );
        expect(ok, isTrue);
        expect(await partial.readAsBytes(), payload);
      }, _DirectHttpOverrides());
    });

    test('server ignoring Range overwrites cleanly from offset 0', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        supportsRange = false;
        final partial = File('${tempDir.path}/no_range.apk.part');
        await partial.writeAsBytes(List<int>.filled(10000, 9));
        final ok = await transferApkWithResume(
          apkUri(),
          partial,
          isCancelled: () => false,
        );
        expect(ok, isTrue);
        expect(await partial.readAsBytes(), payload);
      }, _DirectHttpOverrides());
    });
  });

  group('Themed AppUpdateInstallDialog UI', () {
    const sampleUpdate = AppUpdateInfo(
      tagName: 'v4.1.0-15-abcdef1',
      releaseName: 'BLE Attendance 4.1.0+15',
      versionName: '4.1.0',
      versionCode: 15,
      releaseNotes: '## What\'s New\n- Unified login\n- Dark mode support',
      asset: ReleaseApkAsset(
        name: 'ble_attendance-arm64-v4.1.0-15-abcdef1.apk',
        downloadUrl: 'https://example.com/app.apk',
        sizeBytes: 24 * 1024 * 1024,
        state: 'uploaded',
      ),
      htmlUrl: 'https://github.com/Smart-Attendance-Project/BLE_Attendance/releases',
    );

    testWidgets('renders cleanly in light and dark themes across states', (
      tester,
    ) async {
      appUpdaterService.downloadState.value = const UpdateDownloadIdle();

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: AppUpdateInstallDialog(update: sampleUpdate),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Software Update'), findsOneWidget);
      expect(find.text('v4.1.0+15 · 24.0 MB'), findsOneWidget);
      expect(find.text('Download Now'), findsOneWidget);
      expect(find.text('Remind Me Later'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: const Scaffold(
            body: AppUpdateInstallDialog(update: sampleUpdate),
          ),
        ),
      );
      appUpdaterService.downloadState.value =
          const UpdateDownloadInProgress(0.45);
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('Hide'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      appUpdaterService.downloadState.value = const UpdateDownloadIdle();
      expect(tester.takeException(), isNull);
    });
  });

  group('Resilient update check & Atom fallback', () {
    test('falls back to releases.atom + SHA256SUMS.txt on HTTP 403 rate limit',
        () async {
      final arm64Hash = 'b' * 64;
      final arm32Hash = 'c' * 64;
      final dio = Dio();
      dio.httpClientAdapter = _MockUpdaterAdapter((options) async {
        final uri = options.uri.toString();
        if (uri.contains('/repos/example/app/releases')) {
          return ResponseBody.fromString(
            '{"message":"API rate limit exceeded"}',
            403,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        if (uri == 'https://github.com/example/app/releases.atom') {
          return ResponseBody.fromString(
            '''<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>BLE Attendance 4.2.0+148 (abcdef1)</title>
    <link rel="alternate" href="https://github.com/example/app/releases/tag/v4.2.0-148-abcdef1"/>
  </entry>
</feed>''',
            200,
            headers: {
              Headers.contentTypeHeader: ['application/atom+xml'],
            },
          );
        }
        if (uri ==
            'https://github.com/example/app/releases/download/v4.2.0-148-abcdef1/SHA256SUMS.txt') {
          return ResponseBody.fromString(
            '$arm64Hash  ble_attendance-arm64-v4.2.0-148-abcdef1.apk\n'
            '$arm32Hash  ble_attendance-arm32-v4.2.0-148-abcdef1.apk\n',
            200,
            headers: {
              Headers.contentTypeHeader: ['text/plain'],
            },
          );
        }
        return ResponseBody.fromString('Not Found', 404);
      });

      final updater = AppUpdaterService(dio: dio, repos: const ['example/app']);
      final update = await updater.checkForUpdateWithLocalInfo(
        const LocalAppInfo(
          versionName: '4.1.0',
          versionCode: 147,
          supportedAbis: ['arm64-v8a'],
        ),
      );

      expect(update, isNotNull);
      expect(update!.versionName, '4.2.0');
      expect(update.versionCode, 148);
      expect(update.asset.name, 'ble_attendance-arm64-v4.2.0-148-abcdef1.apk');
      expect(update.asset.sha256, arm64Hash);
      expect(
        update.asset.downloadUrl,
        'https://github.com/example/app/releases/download/v4.2.0-148-abcdef1/ble_attendance-arm64-v4.2.0-148-abcdef1.apk',
      );
      expect(updater.availableUpdate.value?.tagName, 'v4.2.0-148-abcdef1');
    });

    test('throws instead of claiming Up to Date when all repos fail', () async {
      final dio = Dio();
      dio.httpClientAdapter = _MockUpdaterAdapter((options) async {
        return ResponseBody.fromString(
          jsonEncode({'message': 'Not Found'}),
          404,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });

      final updater = AppUpdaterService(
        dio: dio,
        repos: const ['private/repo-a', 'private/repo-b'],
      );
      await expectLater(
        () => updater.checkForUpdateWithLocalInfo(
          const LocalAppInfo(
            versionName: '4.1.0',
            versionCode: 13,
            supportedAbis: ['arm64-v8a'],
          ),
        ),
        throwsA(isA<DioException>()),
      );
    });
  });
}
