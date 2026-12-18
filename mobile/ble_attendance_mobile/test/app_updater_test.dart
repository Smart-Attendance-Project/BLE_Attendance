import 'package:ble_attendance_mobile/app_updater.dart';
import 'package:flutter_test/flutter_test.dart';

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

    test('selectBestApkAsset chooses ABI-matched main APK', () {
      const assets = [
        ReleaseApkAsset(
          name: 'face-check-arm64.apk',
          downloadUrl: 'https://example.com/fc.apk',
          sizeBytes: 1000,
        ),
        ReleaseApkAsset(
          name: 'ble_attendance-arm32-v4.1.0-14-abc1234.apk',
          downloadUrl: 'https://example.com/arm32.apk',
          sizeBytes: 2000,
        ),
        ReleaseApkAsset(
          name: 'ble_attendance-arm64-v4.1.0-14-abc1234.apk',
          downloadUrl: 'https://example.com/arm64.apk',
          sizeBytes: 3000,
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

    test('findLatestUpdateFromReleases skips drafts and face-check releases', () {
      final releases = [
        {
          'tag_name': 'face-check-v1.0.0-9-abc',
          'draft': false,
          'prerelease': false,
          'assets': [
            {
              'name': 'face-check-arm64.apk',
              'browser_download_url': 'https://example.com/fc.apk',
              'size': 5000,
            },
          ],
        },
        {
          'tag_name': 'v4.1.0-15-def5678',
          'name': 'BLE Attendance 4.1.0+15',
          'draft': false,
          'prerelease': false,
          'body': 'Unified login + dark mode',
          'html_url': 'https://github.com/example/releases/tag/v4.1.0-15-def5678',
          'assets': [
            {
              'name': 'ble_attendance-arm64-v4.1.0-15-def5678.apk',
              'browser_download_url': 'https://example.com/app15.apk',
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
    });
  });
}
