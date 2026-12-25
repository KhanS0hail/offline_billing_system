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
  conflict,
  error,
}

enum CloudConnectSyncOutcome {
  restoredFromCloud,
  uploadedInitialBackup,
  alreadyUpToDate,
  conflictNeedsResolution,
  connectedWithoutSync,
}

class CloudConnectResult {
  final String email;
  final CloudConnectSyncOutcome outcome;
  final DriveBackupEntry? cloudEntry;
  final LocalDataSummary? localSummary;

  const CloudConnectResult({
    required this.email,
    required this.outcome,
    this.cloudEntry,
    this.localSummary,
  });
}

enum StartupSyncOutcome {
  skippedNotConnected,
  skippedBusy,
  alreadyUpToDate,
  restoredLatestFromCloud,
  uploadedPendingLocalChanges,
  noCloudBackupsYet,
  conflictDetected,
  offline,
  authExpired,
  error,
}

class StartupSyncResult {
  final StartupSyncOutcome outcome;
  final DriveBackupEntry? cloudEntry;
  final LocalDataSummary? localSummary;
  final String? message;

  const StartupSyncResult({
    required this.outcome,
    this.cloudEntry,
    this.localSummary,
    this.message,
  });

  bool get didRestoreDatabase =>
      outcome == StartupSyncOutcome.restoredLatestFromCloud;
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
  static const String _keyLastSyncedCloudFileId =
      'gdrive_last_synced_cloud_file_id';

  static const int defaultCloudKeepCount = 10;
  static const Duration _onChangeDebounce = Duration(seconds: 15);
  static const Duration _resumeCheckCooldown = Duration(seconds: 20);

  final GoogleDriveService _driveService = GoogleDriveService();

  late final Future<void> _initFuture;
  Timer? _debounceTimer;
  Future<bool>? _inFlightBackupFuture;
  Future<StartupSyncResult>? _inFlightStartupSyncFuture;
  DateTime? _lastCloudCheckAt;

  String? _lastBackupTimestamp;
  bool _isBusy = false;
  bool _isCloudSyncing = false;
  bool _isRestoring = false;
  int _mutationGeneration = 0;

  bool _autoBackupEnabled = false;
  AutoBackupFrequency _autoBackupFrequency = AutoBackupFrequency.onChange;
  bool _hasUnsyncedChanges = false;
  String? _connectedEmail;
  String? _lastCloudBackupTimestamp;
  int? _lastCloudBackupEpochMs;
  String? _lastSyncedCloudFileId;
  CloudBackupStatus _cloudStatus = CloudBackupStatus.disconnected;
  String? _lastCloudError;
  DriveBackupEntry? _pendingConflictCloudEntry;
  LocalDataSummary? _pendingConflictLocalSummary;

  GoogleDriveService get driveService => _driveService;
  String? get lastBackupTimestamp => _lastBackupTimestamp;
  bool get isBusy => _isBusy;
  bool get isCloudSyncing => _isCloudSyncing;
  bool get isRestoring => _isRestoring;

  bool get autoBackupEnabled => _autoBackupEnabled;
  AutoBackupFrequency get autoBackupFrequency => _autoBackupFrequency;
  bool get hasUnsyncedChanges => _hasUnsyncedChanges;
  String? get connectedEmail => _connectedEmail;
  String? get lastCloudBackupTimestamp => _lastCloudBackupTimestamp;
  String? get lastSyncedCloudFileId => _lastSyncedCloudFileId;
  CloudBackupStatus get cloudStatus => _cloudStatus;
  String? get lastCloudError => _lastCloudError;
  DriveBackupEntry? get pendingConflictCloudEntry => _pendingConflictCloudEntry;
  LocalDataSummary? get pendingConflictLocalSummary =>
      _pendingConflictLocalSummary;
  bool get hasCloudConflict =>
      _cloudStatus == CloudBackupStatus.conflict &&
      _pendingConflictCloudEntry != null;

  bool get isDriveConnected =>
      _connectedEmail != null &&
      _connectedEmail!.isNotEmpty &&
      _cloudStatus != CloudBackupStatus.disconnected &&
      _cloudStatus != CloudBackupStatus.authRequired;

  bool get hasConfiguredDriveAccount =>
      _connectedEmail != null &&
      _connectedEmail!.isNotEmpty &&
      _cloudStatus != CloudBackupStatus.disconnected;

  BackupService() {
    _initFuture = _init();
  }

  Future<void> ensureInitialized() => _initFuture;

  void cancelPendingDebounce() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    _lastBackupTimestamp = prefs.getString(_keyLastBackupTime);
    _autoBackupEnabled = prefs.getBool(_keyAutoBackupEnabled) ?? false;
    _hasUnsyncedChanges = prefs.getBool(_keyDirtyFlag) ?? false;
    _lastCloudBackupTimestamp = prefs.getString(_keyLastCloudBackupTime);
    _lastCloudBackupEpochMs = prefs.getInt(_keyLastCloudBackupEpoch);
    _lastCloudError = prefs.getString(_keyLastCloudError);
    _lastSyncedCloudFileId = prefs.getString(_keyLastSyncedCloudFileId);

    final freqStr = prefs.getString(_keyAutoBackupFrequency);
    _autoBackupFrequency = _parseFrequency(freqStr);

    _connectedEmail = await _driveService.getConnectedEmail();
    final hasSession = await _driveService.hasSavedSession();

    if (_connectedEmail != null && _connectedEmail!.isNotEmpty && hasSession) {
      if (_hasUnsyncedChanges) {
        _cloudStatus = CloudBackupStatus.offlinePending;
      } else if (_lastCloudBackupTimestamp != null ||
          _lastSyncedCloudFileId != null) {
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

  bool _isSameAsLocalSyncedBackup(DriveBackupEntry latestCloud) {
    if (_lastSyncedCloudFileId != null) {
      return latestCloud.id == _lastSyncedCloudFileId;
    }
    // Compatibility path for devices upgrading from an older build that stored
    // lastCloudBackupEpochMs without lastSyncedCloudFileId.
    if (_lastCloudBackupEpochMs != null && latestCloud.modifiedTime != null) {
      final cloudMs = latestCloud.modifiedTime!.millisecondsSinceEpoch;
      return cloudMs <= _lastCloudBackupEpochMs! + 15000;
    }
    return false;
  }

  void _setConflictState(
    DriveBackupEntry latestCloud,
    LocalDataSummary localSummary,
  ) {
    _pendingConflictCloudEntry = latestCloud;
    _pendingConflictLocalSummary = localSummary;
    _cloudStatus = CloudBackupStatus.conflict;
    _lastCloudError =
        'Google Drive has a newer backup (${latestCloud.name}) while this device has local data.';
  }

  /// Called by DatabaseHelper whenever any DB write occurs.
  void onDatabaseMutated() {
    if (!_isRestoring) {
      _mutationGeneration++;
    }
    unawaited(_handleDatabaseMutated());
  }

  Future<void> _handleDatabaseMutated() async {
    await _initFuture;
    if (_isRestoring) return;

    _hasUnsyncedChanges = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyDirtyFlag, true);

    if (!_autoBackupEnabled ||
        !isDriveConnected ||
        _cloudStatus == CloudBackupStatus.conflict) {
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

  /// Connects the user's Google account and auto-syncs safely based on cloud/local state.
  Future<CloudConnectResult> connectGoogleDrive() async {
    await _initFuture;
    cancelPendingDebounce();
    _isBusy = true;
    _lastCloudError = null;
    notifyListeners();

    try {
      final email = await _driveService.signInInteractive();
      final prefs = await SharedPreferences.getInstance();

      _connectedEmail = email;
      _cloudStatus = CloudBackupStatus.syncing;
      await prefs.remove(_keyLastCloudError);

      final userAlreadyChose =
          prefs.getBool(_keyAutoBackupUserToggled) ?? false;
      if (!userAlreadyChose) {
        _autoBackupEnabled = true;
        await prefs.setBool(_keyAutoBackupEnabled, true);
      }
      notifyListeners();

      DriveBackupEntry? latestCloud;
      try {
        latestCloud = await _driveService.getLatestBackup();
      } on DriveOfflineException catch (e) {
        _cloudStatus = _hasUnsyncedChanges
            ? CloudBackupStatus.offlinePending
            : CloudBackupStatus.idle;
        _lastCloudError = e.message;
        await prefs.setString(_keyLastCloudError, e.message);
        return CloudConnectResult(
          email: email,
          outcome: CloudConnectSyncOutcome.connectedWithoutSync,
        );
      }

      _lastCloudCheckAt = DateTime.now();
      final localSummary = await DatabaseHelper.instance.getLocalDataSummary();

      if (latestCloud == null) {
        final uploaded = await _uploadSnapshotDirect();
        return CloudConnectResult(
          email: email,
          outcome: CloudConnectSyncOutcome.uploadedInitialBackup,
          cloudEntry: uploaded,
          localSummary: localSummary,
        );
      }

      if (_isSameAsLocalSyncedBackup(latestCloud)) {
        _lastSyncedCloudFileId = latestCloud.id;
        await prefs.setString(_keyLastSyncedCloudFileId, latestCloud.id);
        if (_hasUnsyncedChanges) {
          final uploaded = await _uploadSnapshotDirect();
          return CloudConnectResult(
            email: email,
            outcome: CloudConnectSyncOutcome.uploadedInitialBackup,
            cloudEntry: uploaded,
            localSummary: localSummary,
          );
        }
        _pendingConflictCloudEntry = null;
        _pendingConflictLocalSummary = null;
        _cloudStatus = CloudBackupStatus.synced;
        return CloudConnectResult(
          email: email,
          outcome: CloudConnectSyncOutcome.alreadyUpToDate,
          cloudEntry: latestCloud,
          localSummary: localSummary,
        );
      }

      // First-time connect on a completely fresh/empty device -> auto-restore latest from Drive!
      if (!localSummary.hasAnyData) {
        await _restoreEntryInternal(latestCloud);
        return CloudConnectResult(
          email: email,
          outcome: CloudConnectSyncOutcome.restoredFromCloud,
          cloudEntry: latestCloud,
          localSummary: localSummary,
        );
      }

      // Device already has local data AND Drive has a different backup -> ask user.
      _setConflictState(latestCloud, localSummary);
      await prefs.setString(_keyLastCloudError, _lastCloudError!);
      return CloudConnectResult(
        email: email,
        outcome: CloudConnectSyncOutcome.conflictNeedsResolution,
        cloudEntry: latestCloud,
        localSummary: localSummary,
      );
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus =
          (_connectedEmail != null && _connectedEmail!.isNotEmpty)
              ? CloudBackupStatus.authRequired
              : CloudBackupStatus.disconnected;
      _lastCloudError = e.message;
      rethrow;
    } on DriveOfflineException catch (e) {
      _lastCloudError = e.message;
      rethrow;
    } on DriveConfigException catch (e) {
      _lastCloudError = e.message;
      rethrow;
    } catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.toString();
      rethrow;
    } finally {
      _isBusy = false;
      notifyListeners();
    }
  }

  Future<void> disconnectGoogleDrive() async {
    await _initFuture;
    cancelPendingDebounce();
    _isBusy = true;
    notifyListeners();

    try {
      await _driveService.signOut();
      final prefs = await SharedPreferences.getInstance();
      _connectedEmail = null;
      _cloudStatus = CloudBackupStatus.disconnected;
      _lastCloudError = null;
      _lastCloudBackupTimestamp = null;
      _lastCloudBackupEpochMs = null;
      _lastSyncedCloudFileId = null;
      _pendingConflictCloudEntry = null;
      _pendingConflictLocalSummary = null;
      _autoBackupEnabled = false;
      await prefs.setBool(_keyAutoBackupEnabled, false);
      await prefs.remove(_keyLastCloudError);
      await prefs.remove(_keyLastCloudBackupTime);
      await prefs.remove(_keyLastCloudBackupEpoch);
      await prefs.remove(_keyLastSyncedCloudFileId);
    } finally {
      _isBusy = false;
      notifyListeners();
    }
  }

  /// Checks Google Drive on app launch or resume and automatically pulls newer backups
  /// or pushes local changes when safe. Flags conflicts without overwriting data.
  Future<StartupSyncResult> syncOnAppLaunchOrResume({bool isResume = false}) {
    if (_inFlightStartupSyncFuture != null) {
      return _inFlightStartupSyncFuture!;
    }
    final future = _syncOnAppLaunchOrResumeInternal(isResume: isResume);
    _inFlightStartupSyncFuture = future;
    future.whenComplete(() {
      if (identical(_inFlightStartupSyncFuture, future)) {
        _inFlightStartupSyncFuture = null;
      }
    });
    return future;
  }

  Future<StartupSyncResult> _syncOnAppLaunchOrResumeInternal({
    required bool isResume,
  }) async {
    await _initFuture;

    if (_isBusy || _isRestoring || _isCloudSyncing) {
      return const StartupSyncResult(outcome: StartupSyncOutcome.skippedBusy);
    }

    if (isResume &&
        _lastCloudCheckAt != null &&
        DateTime.now().difference(_lastCloudCheckAt!) < _resumeCheckCooldown) {
      return const StartupSyncResult(outcome: StartupSyncOutcome.skippedBusy);
    }

    if (!hasConfiguredDriveAccount) {
      return const StartupSyncResult(
        outcome: StartupSyncOutcome.skippedNotConnected,
      );
    }

    final hasSession = await _driveService.hasSavedSession();
    if (!hasSession) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError =
          'Google Drive session expired. Please reconnect your account.';
      notifyListeners();
      return StartupSyncResult(
        outcome: StartupSyncOutcome.authExpired,
        message: _lastCloudError,
      );
    }

    _isCloudSyncing = true;
    _cloudStatus = CloudBackupStatus.syncing;
    _lastCloudError = null;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    try {
      final latestCloud = await _driveService.getLatestBackup();
      _lastCloudCheckAt = DateTime.now();
      final localSummary = await DatabaseHelper.instance.getLocalDataSummary();

      if (latestCloud == null) {
        if ((_hasUnsyncedChanges || localSummary.hasAnyData) &&
            _autoBackupEnabled) {
          final uploaded = await _uploadSnapshotDirect();
          return StartupSyncResult(
            outcome: StartupSyncOutcome.uploadedPendingLocalChanges,
            cloudEntry: uploaded,
            localSummary: localSummary,
          );
        }
        _cloudStatus = _hasUnsyncedChanges
            ? CloudBackupStatus.offlinePending
            : CloudBackupStatus.idle;
        return StartupSyncResult(
          outcome: StartupSyncOutcome.noCloudBackupsYet,
          localSummary: localSummary,
        );
      }

      if (_isSameAsLocalSyncedBackup(latestCloud)) {
        if (_lastSyncedCloudFileId == null) {
          _lastSyncedCloudFileId = latestCloud.id;
          await prefs.setString(_keyLastSyncedCloudFileId, latestCloud.id);
        }
        _pendingConflictCloudEntry = null;
        _pendingConflictLocalSummary = null;

        if (_hasUnsyncedChanges &&
            _autoBackupEnabled &&
            _isDueForScheduledBackup()) {
          final uploaded = await _uploadSnapshotDirect();
          return StartupSyncResult(
            outcome: StartupSyncOutcome.uploadedPendingLocalChanges,
            cloudEntry: uploaded,
            localSummary: localSummary,
          );
        }

        _cloudStatus = _hasUnsyncedChanges
            ? CloudBackupStatus.offlinePending
            : CloudBackupStatus.synced;
        return StartupSyncResult(
          outcome: StartupSyncOutcome.alreadyUpToDate,
          cloudEntry: latestCloud,
          localSummary: localSummary,
        );
      }

      // Newer/different backup exists on Drive!
      final canAutoPullCloud =
          (!_hasUnsyncedChanges &&
              (_lastSyncedCloudFileId != null ||
                  _lastCloudBackupEpochMs != null)) ||
          (!localSummary.hasAnyData && !_hasUnsyncedChanges);

      if (canAutoPullCloud) {
        await _restoreEntryInternal(latestCloud);
        return StartupSyncResult(
          outcome: StartupSyncOutcome.restoredLatestFromCloud,
          cloudEntry: latestCloud,
          localSummary: localSummary,
        );
      }

      _setConflictState(latestCloud, localSummary);
      await prefs.setString(_keyLastCloudError, _lastCloudError!);
      return StartupSyncResult(
        outcome: StartupSyncOutcome.conflictDetected,
        cloudEntry: latestCloud,
        localSummary: localSummary,
        message: _lastCloudError,
      );
    } on DriveOfflineException catch (e) {
      _cloudStatus = _hasUnsyncedChanges
          ? CloudBackupStatus.offlinePending
          : (_lastSyncedCloudFileId != null
              ? CloudBackupStatus.synced
              : CloudBackupStatus.idle);
      _lastCloudError = e.message;
      return StartupSyncResult(
        outcome: StartupSyncOutcome.offline,
        message: e.message,
      );
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError = e.message;
      await prefs.setString(_keyLastCloudError, e.message);
      return StartupSyncResult(
        outcome: StartupSyncOutcome.authExpired,
        message: e.message,
      );
    } on DriveConfigException catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.message;
      await prefs.setString(_keyLastCloudError, e.message);
      return StartupSyncResult(
        outcome: StartupSyncOutcome.error,
        message: e.message,
      );
    } catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.toString();
      await prefs.setString(_keyLastCloudError, _lastCloudError!);
      return StartupSyncResult(
        outcome: StartupSyncOutcome.error,
        message: _lastCloudError,
      );
    } finally {
      _isCloudSyncing = false;
      notifyListeners();
    }
  }

  /// Flushes any debounced pending upload when the mobile app goes to background.
  Future<void> flushPendingAutoBackupOnPause() async {
    await _initFuture;
    if (_isBusy || _isRestoring) return;
    if (!_autoBackupEnabled || !isDriveConnected || !_hasUnsyncedChanges) {
      return;
    }
    if (_cloudStatus == CloudBackupStatus.conflict) return;
    cancelPendingDebounce();
    await runAutoBackupIfNeeded(force: true);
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
  /// If an upload is already in progress, awaits the in-flight upload cleanly.
  Future<bool> runAutoBackupIfNeeded({
    bool force = false,
    bool allowOverwriteConflict = false,
  }) async {
    await _initFuture;
    if (_isRestoring) return false;

    if (_isCloudSyncing && _inFlightBackupFuture != null) {
      final inFlightResult = await _inFlightBackupFuture!;
      if (!force || !_hasUnsyncedChanges) {
        return inFlightResult;
      }
    }

    if (!force && !_autoBackupEnabled) return false;

    if (!hasConfiguredDriveAccount) return false;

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

    cancelPendingDebounce();
    final future = _performUpload(
      allowOverwriteConflict: allowOverwriteConflict,
    );
    _inFlightBackupFuture = future;
    future.whenComplete(() {
      if (identical(_inFlightBackupFuture, future)) {
        _inFlightBackupFuture = null;
      }
    });
    return future;
  }

  Future<bool> _performUpload({required bool allowOverwriteConflict}) async {
    _isCloudSyncing = true;
    _cloudStatus = CloudBackupStatus.syncing;
    _lastCloudError = null;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    try {
      if (!allowOverwriteConflict) {
        final latestCloud = await _driveService.getLatestBackup();
        _lastCloudCheckAt = DateTime.now();

        if (latestCloud != null) {
          if (_isSameAsLocalSyncedBackup(latestCloud)) {
            if (_lastSyncedCloudFileId == null) {
              _lastSyncedCloudFileId = latestCloud.id;
              await prefs.setString(_keyLastSyncedCloudFileId, latestCloud.id);
            }
          } else {
            final localSummary =
                await DatabaseHelper.instance.getLocalDataSummary();
            _setConflictState(latestCloud, localSummary);
            await prefs.setString(_keyLastCloudError, _lastCloudError!);
            return false;
          }
        }
      }

      await _uploadSnapshotDirect();
      return true;
    } on DriveOfflineException catch (e) {
      _cloudStatus = CloudBackupStatus.offlinePending;
      _lastCloudError = e.message;
      await prefs.setString(_keyLastCloudError, e.message);
      return false;
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError = e.message;
      await prefs.setString(_keyLastCloudError, e.message);
      return false;
    } on DriveConfigException catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.message;
      await prefs.setString(_keyLastCloudError, e.message);
      return false;
    } catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.toString();
      await prefs.setString(_keyLastCloudError, _lastCloudError!);
      return false;
    } finally {
      _isCloudSyncing = false;
      notifyListeners();
    }
  }

  Future<DriveBackupEntry> _uploadSnapshotDirect() async {
    File? tempSnapshot;
    try {
      final exportGeneration = _mutationGeneration;
      final now = DateTime.now();
      final stamp = _fileTimestamp(now);
      final platformTag = _driveService.currentPlatformLabel;
      final fileName = 'billing_backup_${platformTag}_$stamp.db';

      final tempDir = await getTemporaryDirectory();
      final tempPath = p.join(tempDir.path, fileName);

      tempSnapshot = await DatabaseHelper.instance.exportSafeSnapshot(tempPath);

      final uploaded = await _driveService.uploadBackupFile(
        tempSnapshot,
        fileName,
        keepCount: defaultCloudKeepCount,
      );

      final epochMs =
          uploaded.modifiedTime?.millisecondsSinceEpoch ??
          now.millisecondsSinceEpoch;
      final formatted = _formatDateTime(uploaded.modifiedTime ?? now);
      final hasNewerLocalMutations = _mutationGeneration != exportGeneration;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastCloudBackupTime, formatted);
      await prefs.setInt(_keyLastCloudBackupEpoch, epochMs);
      await prefs.setString(_keyLastSyncedCloudFileId, uploaded.id);
      await prefs.setBool(_keyDirtyFlag, hasNewerLocalMutations);
      await prefs.remove(_keyLastCloudError);

      _lastCloudBackupTimestamp = formatted;
      _lastCloudBackupEpochMs = epochMs;
      _lastSyncedCloudFileId = uploaded.id;
      _lastCloudCheckAt = DateTime.now();
      _hasUnsyncedChanges = hasNewerLocalMutations;
      _pendingConflictCloudEntry = null;
      _pendingConflictLocalSummary = null;
      _cloudStatus = hasNewerLocalMutations
          ? CloudBackupStatus.offlinePending
          : CloudBackupStatus.synced;
      _lastCloudError = null;
      return uploaded;
    } finally {
      if (tempSnapshot != null && await tempSnapshot.exists()) {
        try {
          await tempSnapshot.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _restoreEntryInternal(DriveBackupEntry entry) async {
    final prevRestoring = _isRestoring;
    _isRestoring = true;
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
      final formattedLocalRestore = _formatDateTime(now);
      final cloudTime = entry.modifiedTime ?? now;
      final cloudFormatted = _formatDateTime(cloudTime);
      final cloudEpochMs = cloudTime.millisecondsSinceEpoch;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyLastBackupTime, formattedLocalRestore);
      await prefs.setString(_keyLastCloudBackupTime, cloudFormatted);
      await prefs.setInt(_keyLastCloudBackupEpoch, cloudEpochMs);
      await prefs.setString(_keyLastSyncedCloudFileId, entry.id);
      await prefs.setBool(_keyDirtyFlag, false);
      await prefs.remove(_keyLastCloudError);

      _lastBackupTimestamp = formattedLocalRestore;
      _lastCloudBackupTimestamp = cloudFormatted;
      _lastCloudBackupEpochMs = cloudEpochMs;
      _lastSyncedCloudFileId = entry.id;
      _lastCloudCheckAt = now;
      _hasUnsyncedChanges = false;
      _pendingConflictCloudEntry = null;
      _pendingConflictLocalSummary = null;
      _cloudStatus = CloudBackupStatus.synced;
      _lastCloudError = null;
    } finally {
      _isRestoring = prevRestoring;
      if (downloadedFile != null && await downloadedFile.exists()) {
        try {
          await downloadedFile.delete();
        } catch (_) {}
      }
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
    cancelPendingDebounce();
    _isBusy = true;
    _isRestoring = true;
    _cloudStatus = CloudBackupStatus.syncing;
    notifyListeners();

    try {
      await _restoreEntryInternal(entry);
      return true;
    } on DriveAuthExpiredException catch (e) {
      _cloudStatus = CloudBackupStatus.authRequired;
      _lastCloudError = e.message;
      return false;
    } on DriveOfflineException catch (e) {
      _cloudStatus = _hasUnsyncedChanges
          ? CloudBackupStatus.offlinePending
          : CloudBackupStatus.idle;
      _lastCloudError = e.message;
      return false;
    } catch (e) {
      _cloudStatus = CloudBackupStatus.error;
      _lastCloudError = e.toString();
      return false;
    } finally {
      _isRestoring = false;
      _isBusy = false;
      notifyListeners();
    }
  }

  /// Resolves a cloud sync conflict by downloading the latest cloud backup.
  Future<bool> resolveConflictUseCloud() async {
    final entry = _pendingConflictCloudEntry ??
        await _driveService.getLatestBackup();
    if (entry == null) return false;
    return restoreFromGoogleDrive(entry);
  }

  /// Resolves a cloud sync conflict by uploading the local database and overwriting cloud newest.
  Future<bool> resolveConflictKeepLocalAndUpload() async {
    return runAutoBackupIfNeeded(
      force: true,
      allowOverwriteConflict: true,
    );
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
    cancelPendingDebounce();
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
      if (isDriveConnected && _cloudStatus != CloudBackupStatus.conflict) {
        _cloudStatus = CloudBackupStatus.offlinePending;
      }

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
    cancelPendingDebounce();
    super.dispose();
  }
}
