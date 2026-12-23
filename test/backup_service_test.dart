import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  group('BackupService state and dirty tracking', () {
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
  });
}
