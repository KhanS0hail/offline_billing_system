import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:billing_system/database/database_helper.dart';
import 'package:billing_system/services/backup_service.dart';
import 'package:billing_system/services/google_drive_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DriveBackupEntry', () {
    test('formats byte sizes cleanly', () {
      expect(
        const DriveBackupEntry(id: '1', name: 'a.db', sizeBytes: 0)
            .formattedSize,
        '-',
      );
      expect(
        const DriveBackupEntry(id: '1', name: 'a.db', sizeBytes: 512)
            .formattedSize,
        '512 B',
      );
      expect(
        const DriveBackupEntry(id: '1', name: 'a.db', sizeBytes: 2048)
            .formattedSize,
        '2.0 KB',
      );
      expect(
        const DriveBackupEntry(id: '1', name: 'a.db', sizeBytes: 2 * 1024 * 1024)
            .formattedSize,
        '2.00 MB',
      );
    });
  });

  group('LocalDataSummary', () {
    test('detects empty vs populated database summary cleanly', () {
      const empty = LocalDataSummary(
        hasCompany: false,
        customerCount: 0,
        productCount: 0,
        invoiceCount: 0,
        paymentCount: 0,
      );
      expect(empty.hasAnyData, false);
      expect(empty.shortDescription, 'no local records');

      const populated = LocalDataSummary(
        hasCompany: true,
        customerCount: 1,
        productCount: 3,
        invoiceCount: 2,
        paymentCount: 0,
      );
      expect(populated.hasAnyData, true);
      expect(
        populated.shortDescription,
        '2 invoices, 1 customer, 3 products, company profile',
      );
    });
  });

  group('BackupService state, dirty tracking, and sync checks', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('starts disconnected with auto-backup disabled by default', () async {
      final service = BackupService();
      await service.setAutoBackupFrequency(AutoBackupFrequency.daily);

      expect(service.cloudStatus, CloudBackupStatus.disconnected);
      expect(service.autoBackupEnabled, false);
      expect(service.autoBackupFrequency, AutoBackupFrequency.daily);
      expect(service.hasUnsyncedChanges, false);
      expect(service.hasCloudConflict, false);
      expect(service.hasConfiguredDriveAccount, false);
      expect(service.isDriveConnected, false);
      service.dispose();
    });

    test('marks unsynced changes when database mutates', () async {
      final service = BackupService();
      service.onDatabaseMutated();

      // Wait briefly for async SharedPreferences write
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(service.hasUnsyncedChanges, true);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('gdrive_auto_backup_dirty'), true);
      service.dispose();
    });

    test('startup sync skips cleanly when Drive is not connected', () async {
      final service = BackupService();
      final result = await service.syncOnAppLaunchOrResume(isResume: false);

      expect(result.outcome, StartupSyncOutcome.skippedNotConnected);
      expect(result.didRestoreDatabase, false);
      service.dispose();
    });

    test('initializes saved email without desktop token as authRequired',
        () async {
      SharedPreferences.setMockInitialValues({
        'gdrive_connected_email': 'user@example.com',
        'gdrive_auto_backup_dirty': true,
      });

      final service = BackupService();
      await service.ensureInitialized();

      expect(service.connectedEmail, 'user@example.com');
      expect(service.hasConfiguredDriveAccount, true);
      expect(service.isDriveConnected, false);
      expect(service.cloudStatus, CloudBackupStatus.authRequired);
      expect(service.hasUnsyncedChanges, true);
      service.dispose();
    });
  });
}
