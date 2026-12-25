import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../database/database_helper.dart';
import '../providers/company_provider.dart';
import '../providers/customer_provider.dart';
import '../providers/invoice_provider.dart';
import '../providers/product_provider.dart';
import '../screens/backup_screen.dart';
import '../services/backup_service.dart';
import '../services/google_drive_service.dart';

enum _ExitDialogPhase {
  uploading,
  uploadSucceeded,
  readyAlreadySynced,
  offlineOrError,
  authRequired,
  disconnectedWithUnsynced,
  disconnectedClean,
  conflict,
}

class CloudSyncUi {
  static bool _isConflictDialogOpen = false;
  static bool _isExitDialogOpen = false;
  static bool bypassNextExitRequest = false;

  static void reloadAllAppProviders(BuildContext context) {
    if (!context.mounted) return;
    Provider.of<CompanyProvider>(context, listen: false).loadCompany();
    Provider.of<InvoiceProvider>(context, listen: false).loadInvoices();
    Provider.of<CustomerProvider>(context, listen: false).loadCustomers();
    Provider.of<ProductProvider>(context, listen: false).loadProducts();
  }

  static String _formatDateTime(DateTime? dt) {
    if (dt == null) return 'Unknown date';
    return '${dt.day.toString().padLeft(2, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.year} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  static Future<void> openDriveAction(BuildContext context) async {
    final scaffold = Scaffold.maybeOf(context);
    if (scaffold?.isDrawerOpen ?? false) {
      scaffold!.closeDrawer();
    }
    final backupService = Provider.of<BackupService>(context, listen: false);
    if (backupService.hasCloudConflict) {
      await showCloudConflictDialog(context);
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const BackupScreen()),
    );
  }

  static Future<void> handleSyncResult(
    BuildContext context,
    StartupSyncResult result, {
    required bool isResume,
  }) async {
    if (!context.mounted) return;
    switch (result.outcome) {
      case StartupSyncOutcome.restoredLatestFromCloud:
        reloadAllAppProviders(context);
        final platform = result.cloudEntry?.platform;
        final suffix = platform != null ? ' ($platform)' : '';
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              'Synced latest backup from Google Drive$suffix!',
            ),
            backgroundColor: Colors.green,
          ),
        );
      case StartupSyncOutcome.uploadedPendingLocalChanges:
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text('Pending local changes backed up to Google Drive.'),
            backgroundColor: Colors.green,
            duration: Duration(seconds: 2),
          ),
        );
      case StartupSyncOutcome.conflictDetected:
        await showCloudConflictDialog(
          context,
          cloudEntry: result.cloudEntry,
          localSummary: result.localSummary,
        );
      case StartupSyncOutcome.authExpired:
        if (!isResume) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(
              content: Text(
                'Google Drive session expired. Tap Drive status in the menu to reconnect.',
              ),
              backgroundColor: Colors.deepOrange,
            ),
          );
        }
      case StartupSyncOutcome.skippedNotConnected:
      case StartupSyncOutcome.skippedBusy:
      case StartupSyncOutcome.alreadyUpToDate:
      case StartupSyncOutcome.noCloudBackupsYet:
      case StartupSyncOutcome.offline:
      case StartupSyncOutcome.error:
        break;
    }
  }

  static Future<bool> showCloudConflictDialog(
    BuildContext context, {
    DriveBackupEntry? cloudEntry,
    LocalDataSummary? localSummary,
  }) async {
    if (_isConflictDialogOpen || !context.mounted) return false;

    final backupService = Provider.of<BackupService>(context, listen: false);
    final resolvedCloud = cloudEntry ?? backupService.pendingConflictCloudEntry;
    if (resolvedCloud == null) return false;

    final resolvedLocal = localSummary ??
        backupService.pendingConflictLocalSummary ??
        await DatabaseHelper.instance.getLocalDataSummary();
    if (!context.mounted) return false;

    _isConflictDialogOpen = true;
    try {
      bool working = false;
      String? actionError;
      String workingMessage = '';

      final result = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final isDark = Theme.of(ctx).brightness == Brightness.dark;
            final cloudDate = _formatDateTime(resolvedCloud.modifiedTime);
            final cloudMeta =
                '$cloudDate • ${resolvedCloud.formattedSize}${resolvedCloud.platform != null ? ' • ${resolvedCloud.platform}' : ''}';

            Future<void> handleUseCloud() async {
              setDialogState(() {
                working = true;
                actionError = null;
                workingMessage =
                    'Downloading cloud backup & updating database...';
              });
              final ok = await backupService.restoreFromGoogleDrive(
                resolvedCloud,
              );
              if (!ctx.mounted) return;
              if (ok) {
                if (context.mounted) {
                  reloadAllAppProviders(context);
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    const SnackBar(
                      content: Text(
                        'Latest Google Drive backup restored! Data updated.',
                      ),
                      backgroundColor: Colors.green,
                    ),
                  );
                }
                Navigator.pop(ctx, true);
              } else {
                setDialogState(() {
                  working = false;
                  actionError =
                      backupService.lastCloudError ?? 'Cloud restore failed.';
                });
              }
            }

            Future<void> handleUploadLocal() async {
              setDialogState(() {
                working = true;
                actionError = null;
                workingMessage =
                    'Uploading this device database to Google Drive...';
              });
              final ok =
                  await backupService.resolveConflictKeepLocalAndUpload();
              if (!ctx.mounted) return;
              if (ok) {
                if (context.mounted) {
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    const SnackBar(
                      content: Text(
                        'Uploaded this device database as the latest cloud backup.',
                      ),
                      backgroundColor: Colors.green,
                    ),
                  );
                }
                Navigator.pop(ctx, true);
              } else {
                setDialogState(() {
                  working = false;
                  actionError =
                      backupService.lastCloudError ?? 'Cloud upload failed.';
                });
              }
            }

            return AlertDialog(
              scrollable: true,
              title: const Row(
                children: [
                  Icon(Icons.sync_problem_rounded, color: Colors.deepOrange),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Cloud Sync Conflict',
                      style: TextStyle(fontSize: 18),
                    ),
                  ),
                ],
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Google Drive has a backup from another session while this device also has local data. Choose which copy to keep active:',
                      style: TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 12),
                    _ConflictOptionCard(
                      icon: Icons.cloud_download_rounded,
                      accentColor: Colors.blue,
                      isDark: isDark,
                      title: 'Google Drive (Latest Cloud)',
                      line1: resolvedCloud.name,
                      line2: cloudMeta,
                    ),
                    const SizedBox(height: 8),
                    _ConflictOptionCard(
                      icon: Icons.devices_rounded,
                      accentColor: Colors.orange,
                      isDark: isDark,
                      title: 'This Device (Local Database)',
                      line1: resolvedLocal.shortDescription,
                      line2: backupService.hasUnsyncedChanges
                          ? 'Contains unuploaded local edits'
                          : 'Saved locally on this device',
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Safety note: Restoring cloud backup automatically saves a local copy (pre_restore_safety.db) first.',
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(ctx).textTheme.bodySmall?.color,
                      ),
                    ),
                    if (working) ...[
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              workingMessage,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (actionError != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        actionError!,
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.red.shade700,
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: working ? null : handleUseCloud,
                        icon: const Icon(Icons.cloud_download_rounded),
                        label: const Text('Use Cloud Backup'),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: working ? null : handleUploadLocal,
                        icon: const Icon(Icons.cloud_upload_rounded),
                        label: const Text('Keep Local & Upload to Cloud'),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: working ? null : () => Navigator.pop(ctx, false),
                  child: const Text('Decide Later'),
                ),
              ],
            );
          },
        ),
      );
      return result == true;
    } finally {
      _isConflictDialogOpen = false;
    }
  }

  /// Shows "Save & Exit" dialog and uploads any pending backup before closing.
  /// Returns true if the application should exit now.
  static Future<bool> performSaveAndExitFlow(
    BuildContext context, {
    required bool explicitlyTriggered,
    bool skipPromptIfClean = false,
  }) async {
    if (_isExitDialogOpen || !context.mounted) return false;

    final backupService = Provider.of<BackupService>(context, listen: false);
    await backupService.ensureInitialized();
    if (!context.mounted) return false;

    if (!explicitlyTriggered &&
        skipPromptIfClean &&
        !backupService.hasUnsyncedChanges &&
        !backupService.isCloudSyncing &&
        backupService.cloudStatus != CloudBackupStatus.conflict) {
      return true;
    }

    _ExitDialogPhase computeInitialPhase() {
      if (backupService.cloudStatus == CloudBackupStatus.conflict) {
        return _ExitDialogPhase.conflict;
      }
      if (backupService.cloudStatus == CloudBackupStatus.authRequired) {
        return _ExitDialogPhase.authRequired;
      }
      if (!backupService.hasConfiguredDriveAccount) {
        return backupService.hasUnsyncedChanges
            ? _ExitDialogPhase.disconnectedWithUnsynced
            : _ExitDialogPhase.disconnectedClean;
      }
      if (backupService.hasUnsyncedChanges || backupService.isCloudSyncing) {
        return _ExitDialogPhase.uploading;
      }
      return _ExitDialogPhase.readyAlreadySynced;
    }

    _isExitDialogOpen = true;
    try {
      _ExitDialogPhase phase = computeInitialPhase();
      bool startedInitialUpload = false;
      bool cancelledByUser = false;
      bool conflictActionBusy = false;
      String? openBackupScreenAfterClose;

      final shouldExit = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            Future<void> runUploadAndAutoClose() async {
              final ok = await backupService.runAutoBackupIfNeeded(force: true);
              if (cancelledByUser || !ctx.mounted) return;
              if (ok) {
                setDialogState(() {
                  phase = _ExitDialogPhase.uploadSucceeded;
                });
                await Future<void>.delayed(const Duration(milliseconds: 350));
                if (!cancelledByUser && ctx.mounted) {
                  Navigator.pop(ctx, true);
                }
              } else {
                setDialogState(() {
                  if (backupService.cloudStatus == CloudBackupStatus.conflict) {
                    phase = _ExitDialogPhase.conflict;
                  } else if (backupService.cloudStatus ==
                      CloudBackupStatus.authRequired) {
                    phase = _ExitDialogPhase.authRequired;
                  } else {
                    phase = _ExitDialogPhase.offlineOrError;
                  }
                });
              }
            }

            if (phase == _ExitDialogPhase.uploading && !startedInitialUpload) {
              startedInitialUpload = true;
              Future<void>.microtask(runUploadAndAutoClose);
            }

            IconData headerIcon;
            Color headerColor;
            String bodyText;

            switch (phase) {
              case _ExitDialogPhase.uploading:
                headerIcon = Icons.cloud_upload_rounded;
                headerColor = Colors.blue;
                bodyText =
                    'Uploading latest database backup to Google Drive before closing...';
              case _ExitDialogPhase.uploadSucceeded:
                headerIcon = Icons.cloud_done_rounded;
                headerColor = Colors.green;
                bodyText =
                    'Saved and backed up to Google Drive! Closing now...';
              case _ExitDialogPhase.readyAlreadySynced:
                headerIcon = Icons.cloud_done_rounded;
                headerColor = Colors.green;
                bodyText =
                    'All changes are already backed up to Google Drive${backupService.lastCloudBackupTimestamp != null ? ' (${backupService.lastCloudBackupTimestamp})' : ''}.';
              case _ExitDialogPhase.offlineOrError:
                headerIcon = Icons.cloud_off_rounded;
                headerColor = Colors.orange;
                bodyText =
                    'Could not upload to Google Drive right now.\n\n${backupService.lastCloudError ?? 'Please check your internet connection.'}\n\nYour changes are still saved locally on this device.';
              case _ExitDialogPhase.authRequired:
                headerIcon = Icons.warning_amber_rounded;
                headerColor = Colors.red;
                bodyText =
                    'Google Drive is signed out / disconnected. Your latest changes are saved locally but have NOT been uploaded to Google Drive.';
              case _ExitDialogPhase.disconnectedWithUnsynced:
                headerIcon = Icons.cloud_off_rounded;
                headerColor = Colors.orange;
                bodyText =
                    'Google Drive auto-backup is not connected. Your changes are saved locally on this device only.';
              case _ExitDialogPhase.disconnectedClean:
                headerIcon = Icons.exit_to_app_rounded;
                headerColor = Colors.blueGrey;
                bodyText =
                    'Exit Offline Billing System? (Google Drive auto-backup is currently disconnected.)';
              case _ExitDialogPhase.conflict:
                headerIcon = Icons.sync_problem_rounded;
                headerColor = Colors.deepOrange;
                bodyText =
                    'Another device uploaded a newer backup (${backupService.pendingConflictCloudEntry?.name ?? 'Drive backup'}). Uploading now would overwrite it unless confirmed.';
            }

            return AlertDialog(
              scrollable: true,
              title: Row(
                children: [
                  Icon(headerIcon, color: headerColor),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text('Save & Exit', style: TextStyle(fontSize: 18)),
                  ),
                ],
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (phase == _ExitDialogPhase.uploading ||
                        conflictActionBusy) ...[
                      const Row(
                        children: [
                          SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          ),
                          SizedBox(width: 12),
                          Expanded(child: Text('Syncing with Google Drive...')),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                    Text(bodyText, style: const TextStyle(fontSize: 13)),
                  ],
                ),
              ),
              actions: _buildExitDialogActions(
                ctx: ctx,
                phase: phase,
                conflictActionBusy: conflictActionBusy,
                onCancel: () {
                  cancelledByUser = true;
                  Navigator.pop(ctx, false);
                },
                onExitNow: () {
                  cancelledByUser = true;
                  Navigator.pop(ctx, true);
                },
                onRetryUpload: () {
                  setDialogState(() {
                    phase = _ExitDialogPhase.uploading;
                  });
                  Future<void>.microtask(runUploadAndAutoClose);
                },
                onConnectDrive: () {
                  cancelledByUser = true;
                  openBackupScreenAfterClose = 'backup';
                  Navigator.pop(ctx, false);
                },
                onReviewConflict: () {
                  cancelledByUser = true;
                  openBackupScreenAfterClose = 'conflict';
                  Navigator.pop(ctx, false);
                },
                onOverwriteCloudAndExit: () async {
                  setDialogState(() {
                    conflictActionBusy = true;
                  });
                  final ok =
                      await backupService.resolveConflictKeepLocalAndUpload();
                  if (!ctx.mounted) return;
                  if (ok) {
                    setDialogState(() {
                      conflictActionBusy = false;
                      phase = _ExitDialogPhase.uploadSucceeded;
                    });
                    await Future<void>.delayed(
                      const Duration(milliseconds: 350),
                    );
                    if (ctx.mounted) Navigator.pop(ctx, true);
                  } else {
                    setDialogState(() {
                      conflictActionBusy = false;
                      phase = _ExitDialogPhase.offlineOrError;
                    });
                  }
                },
              ),
            );
          },
        ),
      );

      if (context.mounted && openBackupScreenAfterClose != null) {
        if (openBackupScreenAfterClose == 'conflict') {
          await showCloudConflictDialog(context);
        } else {
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const BackupScreen()),
          );
        }
      }

      return shouldExit == true;
    } finally {
      _isExitDialogOpen = false;
    }
  }

  static List<Widget> _buildExitDialogActions({
    required BuildContext ctx,
    required _ExitDialogPhase phase,
    required bool conflictActionBusy,
    required VoidCallback onCancel,
    required VoidCallback onExitNow,
    required VoidCallback onRetryUpload,
    required VoidCallback onConnectDrive,
    required VoidCallback onReviewConflict,
    required VoidCallback onOverwriteCloudAndExit,
  }) {
    switch (phase) {
      case _ExitDialogPhase.uploading:
        return [
          TextButton(onPressed: onCancel, child: const Text('Cancel')),
        ];
      case _ExitDialogPhase.uploadSucceeded:
        return const [];
      case _ExitDialogPhase.readyAlreadySynced:
      case _ExitDialogPhase.disconnectedClean:
        return [
          TextButton(onPressed: onCancel, child: const Text('Cancel')),
          ElevatedButton.icon(
            onPressed: onExitNow,
            icon: const Icon(Icons.exit_to_app_rounded, size: 18),
            label: const Text('Save & Exit'),
          ),
        ];
      case _ExitDialogPhase.offlineOrError:
        return [
          TextButton(onPressed: onCancel, child: const Text('Cancel')),
          OutlinedButton.icon(
            onPressed: onRetryUpload,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('Retry Upload'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
            onPressed: onExitNow,
            child: const Text('Exit Anyway'),
          ),
        ];
      case _ExitDialogPhase.authRequired:
      case _ExitDialogPhase.disconnectedWithUnsynced:
        return [
          TextButton(onPressed: onCancel, child: const Text('Cancel')),
          OutlinedButton.icon(
            onPressed: onConnectDrive,
            icon: const Icon(Icons.login_rounded, size: 18),
            label: const Text('Connect Drive'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
            onPressed: onExitNow,
            child: const Text('Exit Without Upload'),
          ),
        ];
      case _ExitDialogPhase.conflict:
        return [
          TextButton(
            onPressed: conflictActionBusy ? null : onCancel,
            child: const Text('Cancel'),
          ),
          OutlinedButton(
            onPressed: conflictActionBusy ? null : onReviewConflict,
            child: const Text('Review Conflict'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
            onPressed: conflictActionBusy ? null : onOverwriteCloudAndExit,
            child: const Text('Upload & Exit'),
          ),
          TextButton(
            onPressed: conflictActionBusy ? null : onExitNow,
            child: const Text('Exit Without Upload'),
          ),
        ];
    }
  }

  static Future<void> finalizeAndExitApp() async {
    bypassNextExitRequest = true;
    try {
      await DatabaseHelper.instance.close();
    } catch (_) {}

    if (Platform.isAndroid || Platform.isIOS) {
      await SystemNavigator.pop();
    } else {
      await ServicesBinding.instance.exitApplication(AppExitType.required);
    }
  }
}

class _ConflictOptionCard extends StatelessWidget {
  final IconData icon;
  final Color accentColor;
  final bool isDark;
  final String title;
  final String line1;
  final String line2;

  const _ConflictOptionCard({
    required this.icon,
    required this.accentColor,
    required this.isDark,
    required this.title,
    required this.line1,
    required this.line2,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: accentColor.withOpacity(isDark ? 0.14 : 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: accentColor.withOpacity(isDark ? 0.45 : 0.35),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: accentColor, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                    color: accentColor,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  line1,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                  ),
                ),
                Text(
                  line2,
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).textTheme.bodySmall?.color,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DriveVisualInfo {
  final IconData icon;
  final Color color;
  final String shortBadge;
  final String cardTitle;
  final String cardSubtitle;
  final bool isSpinning;

  const _DriveVisualInfo({
    required this.icon,
    required this.color,
    required this.shortBadge,
    required this.cardTitle,
    required this.cardSubtitle,
    this.isSpinning = false,
  });

  factory _DriveVisualInfo.from(BackupService backup) {
    final email = backup.connectedEmail ?? '';
    final syncTime = backup.lastCloudBackupTimestamp;

    switch (backup.cloudStatus) {
      case CloudBackupStatus.synced:
        return _DriveVisualInfo(
          icon: Icons.cloud_done_rounded,
          color: Colors.green.shade600,
          shortBadge: 'Drive On',
          cardTitle: 'Drive Connected',
          cardSubtitle: syncTime != null
              ? '$email\nLast synced: $syncTime'
              : '$email\nSynced',
        );
      case CloudBackupStatus.idle:
        return _DriveVisualInfo(
          icon: Icons.cloud_done_outlined,
          color: Colors.teal.shade600,
          shortBadge: 'Drive On',
          cardTitle: 'Drive Connected',
          cardSubtitle: '$email\nAuto-backup ready',
        );
      case CloudBackupStatus.syncing:
        return _DriveVisualInfo(
          icon: Icons.sync_rounded,
          color: Colors.blue.shade600,
          shortBadge: 'Syncing',
          cardTitle: 'Syncing Drive...',
          cardSubtitle: email.isNotEmpty ? email : 'Checking Google Drive...',
          isSpinning: true,
        );
      case CloudBackupStatus.offlinePending:
        return _DriveVisualInfo(
          icon: Icons.cloud_upload_rounded,
          color: Colors.orange.shade700,
          shortBadge: 'Pending',
          cardTitle: 'Drive Connected (Pending)',
          cardSubtitle: email.isNotEmpty
              ? '$email\nLocal changes waiting to sync'
              : 'Local changes waiting to sync',
        );
      case CloudBackupStatus.conflict:
        return _DriveVisualInfo(
          icon: Icons.sync_problem_rounded,
          color: Colors.deepOrange.shade600,
          shortBadge: 'Conflict',
          cardTitle: 'Drive Sync Conflict',
          cardSubtitle: 'Newer cloud backup found — tap to resolve',
        );
      case CloudBackupStatus.authRequired:
        return _DriveVisualInfo(
          icon: Icons.warning_amber_rounded,
          color: Colors.red.shade600,
          shortBadge: 'Signed Out',
          cardTitle: 'Drive Signed Out',
          cardSubtitle: 'Session expired — tap to reconnect',
        );
      case CloudBackupStatus.error:
        return _DriveVisualInfo(
          icon: Icons.error_outline_rounded,
          color: Colors.red.shade600,
          shortBadge: 'Drive Error',
          cardTitle: 'Drive Sync Error',
          cardSubtitle: 'Tap to check Backup & Security',
        );
      case CloudBackupStatus.disconnected:
        return _DriveVisualInfo(
          icon: Icons.cloud_off_rounded,
          color: Colors.blueGrey.shade600,
          shortBadge: 'Drive Off',
          cardTitle: 'Drive Not Connected',
          cardSubtitle: 'Signed out — tap to connect Google Drive',
        );
    }
  }
}

/// Compact pill badge shown in mobile top AppBar so Drive connection state is always visible.
class DriveAppBarBadge extends StatelessWidget {
  const DriveAppBarBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final backup = context.watch<BackupService>();
    final info = _DriveVisualInfo.from(backup);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? _lightenForDark(info.color) : info.color;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
      child: Tooltip(
        message: '${info.cardTitle} — ${info.cardSubtitle.replaceAll('\n', ' • ')}',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => CloudSyncUi.openDriveAction(context),
            borderRadius: BorderRadius.circular(20),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: accent.withOpacity(isDark ? 0.18 : 0.12),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: accent.withOpacity(0.45)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (info.isSpinning)
                    SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: accent,
                      ),
                    )
                  else
                    Icon(info.icon, size: 15, color: accent),
                  const SizedBox(width: 5),
                  Text(
                    info.shortBadge,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: accent,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Detailed Google Drive status banner shown in the Desktop Sidebar & Mobile Drawer.
class DriveSidebarStatusCard extends StatelessWidget {
  const DriveSidebarStatusCard({super.key});

  @override
  Widget build(BuildContext context) {
    final backup = context.watch<BackupService>();
    final info = _DriveVisualInfo.from(backup);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? _lightenForDark(info.color) : info.color;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Material(
        color: accent.withOpacity(isDark ? 0.16 : 0.09),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          onTap: () => CloudSyncUi.openDriveAction(context),
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: accent.withOpacity(0.38)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (info.isSpinning)
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: accent,
                    ),
                  )
                else
                  Icon(info.icon, size: 20, color: accent),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        info.cardTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                          color: accent,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        info.cardSubtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          height: 1.25,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withOpacity(0.75),
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: accent.withOpacity(0.8),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Color _lightenForDark(Color c) {
  final hsl = HSLColor.fromColor(c);
  final newLightness = (hsl.lightness + 0.18).clamp(0.45, 0.85);
  return hsl.withLightness(newLightness).toColor();
}
