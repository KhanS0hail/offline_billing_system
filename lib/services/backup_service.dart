import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../database/database_helper.dart';
import 'google_drive_service.dart';

enum AutoBackupFrequency {
  onChange,
  daily,
  weekly,
}

enum CloudBackupStatus {
  disconnected,
  idle,
  syncing,
  synced,
  offlinePending,
  authRequired,
  error,
}

class BackupService extends ChangeNotifier {
  static const String _keyLastBackupTime = 'local_backup_last_time';
  static const String _keyAutoBackupEnabled = 'gdrive_auto_backup_enabled';
  static const String _keyAutoBackupUserToggled =
      'gdrive_auto_backup_user_toggled';
  static const String _keyAutoBackupFrequency =
      'gdrive_auto_backup_frequency';
  static const String _keyDirtyFlag = 'gdrive_auto_backup_dirty';
  static const String _keyLastCloudBackupTime = 'gdrive_last_cloud_backup_time';
  static const String _keyLastCloudBackupEpoch =
      'gdrive_last_cloud_backup_epoch_ms';
  static const String _keyLastCloudError = 'gdrive_last_cloud_error';

  static const int defaultCloudKeepCount = 10;
  static const Duration _onChangeDebounce = Duration(seconds: 15);

  final GoogleDriveService _driveService = GoogleDriveService();

  late final Future<void> _initFuture;
  Timer? _debounceTimer;

  String? _lastBackupTimestamp;
  bool _isBusy = false;
  bool _isCloudSyncing = false;
  bool _isRestoring = false;

  bool _autoBackupEnabled = false;
  AutoBackupFrequency _autoBackupFrequency = AutoBackupFrequency.onChange;
  bool _hasUnsyncedChanges = false;
  String? _connectedEmail;
  String? _lastCloudBackupTimestamp;
  int? _lastCloudBackupEpochMs;
  CloudBackupStatus _cloudStatus = CloudBackupStatus.disconnected;
  String? _lastCloudError;

  GoogleDriveService get driveService => _driveService;
  String? get lastBackupTimestamp => _lastBackupTimestamp;
  bool get isBusy => _isBusy;
  bool get isCloudSyncing => _isCloudSyncing;

  bool get autoBackupEnabled => _autoBackupEnabled;
  AutoBackupFrequency get autoBackupFrequency => _autoBackupFrequency;
  bool get hasUnsyncedChanges => _hasUnsyncedChanges;
  String? get connectedEmail => _connectedEmail;
  String? get lastCloudBackupTimestamp => _lastCloudBackupTimestamp;
  CloudBackupStatus get cloudStatus => _cloudStatus;
  String? get lastCloudError => _lastCloudError;

  bool get isDriveConnected =>
      _connectedEmail != null &&
      _connectedEmail!.isNotEmpty &&
      _cloudStatus != CloudBackupStatus.disconnected;

  BackupService() {
    _initFuture = _init();
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    _lastBackupTimestamp = prefs.getString(_keyLastBackupTime);
    _autoBackupEnabled = prefs.getBool(_keyAutoBackupEnabled) ?? false;
    _hasUnsyncedChanges = prefs.getBool(_keyDirtyFlag) ?? false;
    _lastCloudBackupTimestamp = prefs.getString(_keyLastCloudBackupTime);
    _lastCloudBackupEpochMs = prefs.getInt(_keyLastCloudBackupEpoch);
    _lastCloudError = prefs.getString(_keyLastCloudError);

    final freqStr = prefs.getString(_keyAutoBackupFrequency);
    _autoBackupFrequency = _parseFrequency(freqStr);

    _connectedEmail = await _driveService.getConnectedEmail();
    final hasSession = await _driveService.hasSavedSession();

    if (_connectedEmail != null && _connectedEmail!.isNotEmpty && hasSession) {
      if (_hasUnsyncedChanges) {
        _cloudStatus = CloudBackupStatus.offlinePending;
      } else if (_lastCloudBackupTimestamp != null) {
        _cloudStatus = CloudBackupStatus.synced;
      } else {
        _cloudStatus = CloudBackupStatus.idle;
      }
    } else if (_connectedEmail != null && _connectedEmail!.isNotEmpty) {
      _cloudStatus = CloudBackupStatus.authRequired;
    } else {
      _cloudStatus = CloudBackupStatus.disconnected;
    }

    notifyListeners();
  }

  AutoBackupFrequency _parseFrequency(String? value) {
    switch (value) {
      case 'daily':
        return AutoBackupFrequency.daily;
      case 'weekly':
        return AutoBackupFrequency.weekly;
      case 'onChange':
      default:
        return AutoBackupFrequency.onChange;
    }
  }

  String _formatDateTime(DateTime dt) {
    return '${dt.day.toString().padLeft(2, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.year} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  String _fileTimestamp(DateTime dt) {
    return '${dt.year}${dt.month.toString().padLeft(2, '0')}${dt.day.toString().padLeft(2, '0')}_${dt.hour.toString().padLeft(2, '0')}${dt.minute.toString().padLeft(2, '0')}${dt.second.toString().padLeft(2, '0')}';
  }

  /// Called by DatabaseHelper whenever any DB write occurs.
  void onDatabaseMutated() {
    unawaited(_handleDatabaseMutated());
  }

  Future<void> _handleDatabaseMutated() async {
    await _initFuture;
    if (_isRestoring) return;

    _hasUnsyncedChanges = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyDirtyFlag, true);

    if (!_autoBackupEnabled || _cloudStatus == CloudBackupStatus.disconnected) {
      notifyListeners();
      return;
    }

    if (_autoBackupFrequency == AutoBackupFrequency.onChange) {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(_onChangeDebounce, () {
        unawaited(runAutoBackupIfNeeded());
      });
    } else {
      _cloudStatus = CloudBackupStatus.offlinePending;
    }
    notifyListeners();
  }

  Future<void> setAutoBackupEnabled(bool enabled) async {
    await _initFuture;
    final prefs = await SharedPreferences.getInstance();
    _autoBackupEnabled = enabled;
    await prefs.setBool(_keyAutoBackupEnabled, enabled);
    await prefs.setBool(_keyAutoBackupUserToggled, true);
    notifyListeners();

    if (enabled && _hasUnsyncedChanges) {
      await runAutoBackupIfNeeded();
    }
  }

  Future<void> setAutoBackupFrequency(AutoBackupFrequency freq) async {
    await _initFuture;
    final prefs = await SharedPreferences.getInstance();
    _autoBackupFrequency = freq;
    await prefs.setString(_keyAutoBackupFrequency, freq.name);
    notifyListeners();

    if (_autoBackupEnabled && _hasUnsyncedChanges) {
      await runAutoBackupIfNeeded();
    }
  }

  /// Connects the user's Google account and triggers an initial cloud backup.
  Future<void> connectGoogleDrive() async {
    await _initFuture;
    _isBusy = true;
    _lastCloudError = null;
    notifyListeners();

    try {
      final email = await _driveService.signInInteractive();
      final prefs = await SharedPreferences.getInstance();

      _connectedEmail = email;
      _cloudStatus = CloudBackupStatus.idle;
      await prefs.remove(_keyLastCloudError);

      final userAlreadyChose =
          prefs.getBool(_keyAutoBackupUserToggled) ?? false;
      if (!userAlreadyChose) {
        _autoBackupEnabled = true;
        await prefs.setBool(_keyAutoBackupEnabled, true);
      }

      _isBusy = false;
      notifyListeners();

      // Run an immediate initial cloud backup right after connecting.
      await runAutoBackupIfNeeded(force: true);
    } catch (e) {
      _isBusy = false;
      if (e is DriveConfigException) {
        _lastCloudError = e.message;
      } else {
        _lastCloudError = e.toString();
      }
      notifyListeners();
      rethrow;
    }
  }

  Future<void> disconnectGoogleDrive() async {
    await _initFuture;
    _debounceTimer?.cancel();
    _isBusy = true;
    notifyListeners();

    try {
      await _driveService.signOut();
      final prefs = await SharedPreferences.getInstance();
      _connectedEmail = null;
      _cloudStatus = CloudBackupStatus.disconnected;
      _lastCloudError = null;
      _autoBackupEnabled = false;
      await prefs.setBool(_keyAutoBackupEnabled, false);
      await prefs.remove(_keyLastCloudError);
    } finally {
      _isBusy = false;
      notifyListeners();
    }
  }

  bool _isDueForScheduledBackup() {
    if (_lastCloudBackupEpochMs == null) return true;
    if (!_hasUnsyncedChanges) return false;

    final elapsedMs =
        DateTime.now().millisecondsSinceEpoch - _lastCloudBackupEpochMs!;

    switch (_autoBackupFrequency) {
      case AutoBackupFrequency.onChange:
        return true;
      case AutoBackupFrequency.daily:
        return elapsedMs >= const Duration(hours: 24).inMilliseconds;
      case AutoBackupFrequency.weekly:
        return elapsedMs >= const Duration(days: 7).inMilliseconds;
    }
  }

  /// Checks whether a Google Drive backup should run and uploads an atomic DB snapshot.
  Future<bool> runAutoBackupIfNeeded({bool force = false}) async {
    await _initFuture;
    if (_isCloudSyncing || _isRestoring) return false;
    if (!force && !_autoBackupEnabled) return false;

    final hasSession = await _driveService.hasSavedSession();
    if (!hasSession) {
      if (_connectedEmail != null && _connectedEmail!.isNotEmpty) {
        _cloudStatus = CloudBackupStatus.authRequired;
        notifyListeners();
      }
      return false;
    }

    if (!force && !_isDueForScheduledBackup()) {
      return false;
    }

    _isCloudSyncing = true;
    _cloudStatus = CloudBackupStatus.syncing;
    _lastCloudError = null;
    notifyListeners();

    File? tempSnapshot;
    try {
      final now = DateTime.now();
      final stamp = _fileTimestamp(now);
      final platformTag = _driveService.currentPlatformLabel;
      final fileName = 'billing_backup_${platformTag}_$stamp.db';

      final tempDir = await getTemporaryDirectory();
      final tempPath = p.join(tempDir.path, fileName);

      tempSnapshot = await DatabaseHelper.instance.exportSafeSnapshot(tempPath);

      await _driveService.uploadBackupFile(
        tempSnapshot,
        fileName,
        keepCount: defaultCloudKeepCount,
      );

      final formatted = _formatDateTime(now);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastCloudBackupTime, formatted);
      await prefs.setInt(_keyLastCloudBackupEpoch, now.millisecondsSinceEpoch);
      await prefs.setBool(_keyDirtyFlag, false);
      await prefs.remove(_keyLastCloudError);

      _lastCloudBackupTimestamp = formatted;
      _lastCloudBackupEpochMs = now.millisecondsSinceEpoch;
      _hasUnsyncedChanges = false;
      _cloudStatus = CloudBackupStatus.synced;
      _lastCloudError = null;
      return true;
    } on DriveOfflineException catch (e) {
      _cloudStatus = CloudBackupStatus.offlinePending;
      _lastCloudError = e.message;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastCloudError, e.message);
      return false;
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError = e.message;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastCloudError, e.message);
      return false;
    } on DriveConfigException catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.message;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastCloudError, e.message);
      return false;
    } catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.toString();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastCloudError, _lastCloudError!);
      return false;
    } finally {
      if (tempSnapshot != null && await tempSnapshot.exists()) {
        try {
          await tempSnapshot.delete();
        } catch (_) {}
      }
      _isCloudSyncing = false;
      notifyListeners();
    }
  }

  Future<List<DriveBackupEntry>> listCloudBackups() async {
    await _initFuture;
    try {
      return await _driveService.listBackups();
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError = e.message;
      notifyListeners();
      rethrow;
    } on DriveOfflineException catch (e) {
      _cloudStatus = CloudBackupStatus.offlinePending;
      _lastCloudError = e.message;
      notifyListeners();
      rethrow;
    }
  }

  Future<bool> restoreFromGoogleDrive(DriveBackupEntry entry) async {
    await _initFuture;
    _debounceTimer?.cancel();
    _isBusy = true;
    _isRestoring = true;
    notifyListeners();

    File? downloadedFile;
    try {
      final tempDir = await getTemporaryDirectory();
      final tempPath = p.join(
        tempDir.path,
        'restore_${DateTime.now().millisecondsSinceEpoch}.db',
      );

      downloadedFile =
          await _driveService.downloadBackupFile(entry.id, tempPath);

      await DatabaseHelper.instance.replaceDatabaseFile(downloadedFile);

      final now = DateTime.now();
      final formattedDate = _formatDateTime(now);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastBackupTime, formattedDate);
      await prefs.setBool(_keyDirtyFlag, false);
      _lastBackupTimestamp = formattedDate;
      _hasUnsyncedChanges = false;
      _cloudStatus = CloudBackupStatus.synced;
      _lastCloudError = null;
      return true;
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError = e.message;
      return false;
    } on DriveOfflineException catch (e) {
      _lastCloudError = e.message;
      return false;
    } catch (e) {
      _lastCloudError = e.toString();
      return false;
    } finally {
      if (downloadedFile != null && await downloadedFile.exists()) {
        try {
          await downloadedFile.delete();
        } catch (_) {}
      }
      _isRestoring = false;
      _isBusy = false;
      notifyListeners();
    }
  }

  /// Export database backup file and share via WhatsApp, Email, USB, etc.
  Future<bool> exportBackup(BuildContext context) async {
    _isBusy = true;
    notifyListeners();

    File? backupFile;
    try {
      final now = DateTime.now();
      final timestamp =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
      final backupFileName = 'billing_backup_$timestamp.db';

      final tempDir = await getTemporaryDirectory();
      final tempPath = p.join(tempDir.path, backupFileName);
      backupFile = await DatabaseHelper.instance.exportSafeSnapshot(tempPath);

      await Share.shareXFiles(
        [XFile(backupFile.path)],
        subject: 'Billing System Database Backup',
        text:
            'Billing System backup from $timestamp. Use "Import Backup" in the app to restore.',
      );

      final formattedDate = _formatDateTime(now);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastBackupTime, formattedDate);
      _lastBackupTimestamp = formattedDate;

      return true;
    } catch (e) {
      return false;
    } finally {
      _isBusy = false;
      notifyListeners();
    }
  }

  /// Import and restore database from a local backup .db file.
  Future<bool> importBackup() async {
    _debounceTimer?.cancel();
    _isBusy = true;
    _isRestoring = true;
    notifyListeners();

    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: false,
      );

      if (result == null ||
          result.files.isEmpty ||
          result.files.first.path == null) {
        return false;
      }

      final selectedFile = File(result.files.first.path!);
      await DatabaseHelper.instance.replaceDatabaseFile(selectedFile);

      final now = DateTime.now();
      final formattedDate = _formatDateTime(now);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastBackupTime, formattedDate);
      await prefs.setBool(_keyDirtyFlag, true);
      _lastBackupTimestamp = formattedDate;
      _hasUnsyncedChanges = true;

      return true;
    } catch (e) {
      return false;
    } finally {
      _isRestoring = false;
      _isBusy = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    super.dispose();
  }
}
