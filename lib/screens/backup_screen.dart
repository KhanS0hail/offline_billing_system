import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/app_lock_service.dart';
import '../services/backup_service.dart';
import '../services/google_drive_service.dart';
import '../widgets/cloud_sync_ui.dart';
import 'pin_lock_screen.dart';

class BackupScreen extends StatefulWidget {
  const BackupScreen({super.key});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  void _reloadAllProviders(BuildContext context) {
    CloudSyncUi.reloadAllAppProviders(context);
  }

  Future<void> _handleConnectDrive(
    BuildContext context,
    BackupService backupService,
  ) async {
    final configured =
        await backupService.driveService.isConfiguredForCurrentPlatform();
    if (!configured && context.mounted) {
      final saved = await _showOAuthSetupDialog(context, backupService);
      if (saved != true || !context.mounted) return;
    }

    try {
      final result = await backupService.connectGoogleDrive();
      if (!context.mounted) return;

      switch (result.outcome) {
        case CloudConnectSyncOutcome.restoredFromCloud:
          _reloadAllProviders(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Google Drive connected & latest backup (${result.cloudEntry?.name ?? ''}) restored!',
              ),
              backgroundColor: Colors.green,
            ),
          );
        case CloudConnectSyncOutcome.uploadedInitialBackup:
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content:
                  Text('Google Drive connected and initial backup uploaded!'),
              backgroundColor: Colors.green,
            ),
          );
        case CloudConnectSyncOutcome.alreadyUpToDate:
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Google Drive connected (${result.email}). Already up to date.',
              ),
              backgroundColor: Colors.green,
            ),
          );
        case CloudConnectSyncOutcome.conflictNeedsResolution:
          await CloudSyncUi.showCloudConflictDialog(
            context,
            cloudEntry: result.cloudEntry,
            localSummary: result.localSummary,
          );
        case CloudConnectSyncOutcome.connectedWithoutSync:
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Google Drive connected (${result.email}). Sync will retry when online.',
              ),
              backgroundColor: Colors.orange.shade800,
            ),
          );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString()),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    }
  }

  Future<bool?> _showOAuthSetupDialog(
    BuildContext context,
    BackupService backupService,
  ) async {
    final driveService = backupService.driveService;
    final currentCfg = await driveService.getEffectiveOAuthConfig();
    final hasCompiled = driveService.hasCompiledConfigForCurrentPlatform();

    if (!context.mounted) return false;

    String desktopId = currentCfg['desktopClientId'] ?? '';
    String desktopSecret = currentCfg['desktopClientSecret'] ?? '';
    String androidWebId = currentCfg['androidServerClientId'] ?? '';

    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Google Drive OAuth Setup'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              hasCompiled
                  ? 'OAuth credentials are injected at build time via GitHub Secrets (--dart-define).'
                  : 'Enter your Google Cloud OAuth Client credentials below, or configure them in GitHub Repository Secrets for build.yml.',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
            ),
            const SizedBox(height: 12),
            if (driveService.isDesktopPlatform) ...[
              TextFormField(
                initialValue: desktopId,
                readOnly: hasCompiled,
                onChanged: (v) => desktopId = v,
                decoration: const InputDecoration(
                  labelText: 'Desktop Client ID (macOS & Windows)',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                initialValue: desktopSecret,
                readOnly: hasCompiled,
                obscureText: true,
                onChanged: (v) => desktopSecret = v,
                decoration: const InputDecoration(
                  labelText: 'Desktop Client Secret',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ] else ...[
              TextFormField(
                initialValue: androidWebId,
                readOnly: hasCompiled,
                onChanged: (v) => androidWebId = v,
                decoration: const InputDecoration(
                  labelText: 'Web Client ID (Android serverClientId)',
                  helperText:
                      'Create a "Web application" OAuth Client ID in Google Cloud Console.',
                  helperMaxLines: 2,
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Close'),
          ),
          if (!hasCompiled)
            ElevatedButton(
              onPressed: () async {
                await driveService.saveOverrideOAuthConfig(
                  desktopClientId:
                      driveService.isDesktopPlatform ? desktopId : null,
                  desktopClientSecret:
                      driveService.isDesktopPlatform ? desktopSecret : null,
                  androidServerClientId:
                      !driveService.isDesktopPlatform ? androidWebId : null,
                );
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('Save Credentials'),
            ),
        ],
      ),
    );
  }

  Future<void> _showCloudRestorePicker(
    BuildContext context,
    BackupService backupService,
  ) async {
    final backupsFuture = backupService.listCloudBackups();
    final screenContext = context;

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restore from Google Drive'),
        content: SizedBox(
          width: 460,
          height: ((MediaQuery.of(ctx).size.height -
                      MediaQuery.of(ctx).viewInsets.bottom) *
                  0.55)
              .clamp(160.0, 420.0),
          child: FutureBuilder<List<DriveBackupEntry>>(
            future: backupsFuture,
            builder: (dialogCtx, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const SizedBox(
                  height: 160,
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              if (snapshot.hasError) {
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16.0),
                  child: Text(
                    snapshot.error.toString(),
                    style: TextStyle(color: Colors.red.shade700),
                  ),
                );
              }

              final backups = snapshot.data ?? [];
              if (backups.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24.0),
                  child: Center(
                    child: Text(
                      'No backups found in Google Drive (OfflineBillingBackups).',
                      textAlign: TextAlign.center,
                    ),
                  ),
                );
              }

              return ListView.separated(
                shrinkWrap: true,
                itemCount: backups.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (itemCtx, index) {
                  final entry = backups[index];
                  final modified = entry.modifiedTime;
                  final dateLabel = modified != null
                      ? '${modified.day.toString().padLeft(2, '0')}-${modified.month.toString().padLeft(2, '0')}-${modified.year} ${modified.hour.toString().padLeft(2, '0')}:${modified.minute.toString().padLeft(2, '0')}'
                      : 'Unknown date';

                  return ListTile(
                    leading: CircleAvatar(
                      backgroundColor: Colors.blue.shade50,
                      child: Icon(Icons.cloud_done_rounded,
                          color: Colors.blue.shade700, size: 20),
                    ),
                    title: Text(
                      entry.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontWeight: FontWeight.w600, fontSize: 13),
                    ),
                    subtitle: Text(
                      '$dateLabel • ${entry.formattedSize}${entry.platform != null ? ' • ${entry.platform}' : ''}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: const Icon(Icons.restore_rounded),
                    onTap: () async {
                      final confirm = await showDialog<bool>(
                        context: ctx,
                        builder: (confirmCtx) => AlertDialog(
                          scrollable: true,
                          title: const Text('Restore Cloud Backup?'),
                          content: Text(
                            'Restore "${entry.name}" from $dateLabel?\n\nThis will REPLACE all current invoices, customers, and products. A local safety copy (pre_restore_safety.db) will be saved automatically first.',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(confirmCtx, false),
                              child: const Text('Cancel'),
                            ),
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.orange),
                              onPressed: () => Navigator.pop(confirmCtx, true),
                              child: const Text('Yes, Restore'),
                            ),
                          ],
                        ),
                      );

                      if (confirm != true || !ctx.mounted) return;
                      Navigator.pop(ctx);

                      final ok =
                          await backupService.restoreFromGoogleDrive(entry);
                      if (screenContext.mounted) {
                        if (ok) {
                          _reloadAllProviders(screenContext);
                        }
                        ScaffoldMessenger.of(screenContext).showSnackBar(
                          SnackBar(
                            content: Text(
                              ok
                                  ? 'Database restored from Google Drive!'
                                  : (backupService.lastCloudError ??
                                      'Cloud restore failed.'),
                            ),
                            backgroundColor:
                                ok ? Colors.green : Colors.red.shade700,
                          ),
                        );
                      }
                    },
                  );
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _buildCloudStatusChip(BackupService backupService) {
    IconData icon;
    Color color;
    String label;

    switch (backupService.cloudStatus) {
      case CloudBackupStatus.disconnected:
        icon = Icons.cloud_off_rounded;
        color = Colors.grey;
        label = 'Not connected';
      case CloudBackupStatus.syncing:
        icon = Icons.sync_rounded;
        color = Colors.blue;
        label = 'Syncing...';
      case CloudBackupStatus.synced:
        icon = Icons.cloud_done_rounded;
        color = Colors.green;
        label = backupService.lastCloudBackupTimestamp ?? 'Synced';
      case CloudBackupStatus.offlinePending:
        icon = Icons.cloud_queue_rounded;
        color = Colors.orange;
        label = 'Pending (Offline)';
      case CloudBackupStatus.authRequired:
        icon = Icons.warning_amber_rounded;
        color = Colors.deepOrange;
        label = 'Reconnect Required';
      case CloudBackupStatus.conflict:
        icon = Icons.sync_problem_rounded;
        color = Colors.deepOrange;
        label = 'Conflict Detected';
      case CloudBackupStatus.error:
        icon = Icons.error_outline_rounded;
        color = Colors.red;
        label = 'Sync Error';
      case CloudBackupStatus.idle:
        icon = Icons.cloud_outlined;
        color = Colors.blueGrey;
        label = backupService.lastCloudBackupTimestamp ?? 'Ready';
    }

    return Chip(
      avatar: backupService.isCloudSyncing
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(icon, color: color, size: 16),
      label: Text(label, style: const TextStyle(fontSize: 11)),
    );
  }

  String _frequencyLabel(AutoBackupFrequency freq) {
    switch (freq) {
      case AutoBackupFrequency.onChange:
        return 'After Every Change (15s debounce)';
      case AutoBackupFrequency.daily:
        return 'Daily (Every 24 hours)';
      case AutoBackupFrequency.weekly:
        return 'Weekly (Every 7 days)';
    }
  }

  @override
  Widget build(BuildContext context) {
    final backupService = Provider.of<BackupService>(context);
    final lockService = Provider.of<AppLockService>(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Backup & Security'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. GOOGLE DRIVE AUTO-BACKUP CARD
            Card(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.cloud_sync_rounded,
                            color: Colors.indigo, size: 28),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Google Drive Auto-Backup',
                                style: TextStyle(
                                    fontSize: 17, fontWeight: FontWeight.bold),
                              ),
                              Text(
                                'Automatic cloud sync to OfflineBillingBackups folder',
                                style:
                                    TextStyle(fontSize: 12, color: Colors.grey),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.tune_rounded),
                          tooltip: 'OAuth Configuration',
                          onPressed: () =>
                              _showOAuthSetupDialog(context, backupService),
                        ),
                      ],
                    ),
                    const Divider(height: 24),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text(
                          'Cloud Sync Status:',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        _buildCloudStatusChip(backupService),
                      ],
                    ),
                    if (backupService.lastCloudError != null &&
                        backupService.cloudStatus != CloudBackupStatus.synced) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: (backupService.cloudStatus ==
                                      CloudBackupStatus.offlinePending ||
                                  backupService.cloudStatus ==
                                      CloudBackupStatus.conflict)
                              ? Colors.orange.shade50
                              : Colors.red.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: (backupService.cloudStatus ==
                                        CloudBackupStatus.offlinePending ||
                                    backupService.cloudStatus ==
                                        CloudBackupStatus.conflict)
                                ? Colors.orange.shade200
                                : Colors.red.shade200,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              backupService.lastCloudError!,
                              style: TextStyle(
                                fontSize: 12,
                                color: (backupService.cloudStatus ==
                                            CloudBackupStatus.offlinePending ||
                                        backupService.cloudStatus ==
                                            CloudBackupStatus.conflict)
                                    ? Colors.orange.shade900
                                    : Colors.red.shade900,
                              ),
                            ),
                            if (backupService.hasCloudConflict) ...[
                              const SizedBox(height: 8),
                              SizedBox(
                                width: double.infinity,
                                child: ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.deepOrange,
                                    foregroundColor: Colors.white,
                                  ),
                                  onPressed: backupService.isBusy
                                      ? null
                                      : () => CloudSyncUi.showCloudConflictDialog(
                                          context),
                                  icon: const Icon(Icons.sync_problem_rounded),
                                  label: const Text('Resolve Sync Conflict'),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    if (!backupService.hasConfiguredDriveAccount) ...[
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton.icon(
                          onPressed: backupService.isBusy
                              ? null
                              : () =>
                                  _handleConnectDrive(context, backupService),
                          icon: backupService.isBusy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2, color: Colors.white),
                                )
                              : const Icon(Icons.login_rounded),
                          label: const Text('Connect Google Drive'),
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Sign in once via browser/Google to automatically keep your last 10 database backups in Google Drive.',
                        style: TextStyle(fontSize: 11, color: Colors.grey),
                      ),
                    ] else ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest
                              .withOpacity(0.4),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.account_circle_rounded,
                                    color: Colors.indigo, size: 20),
                                const SizedBox(width: 8),
                                ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 220),
                                  child: Text(
                                    backupService.connectedEmail ?? '',
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 13),
                                  ),
                                ),
                              ],
                            ),
                            if (backupService.cloudStatus ==
                                CloudBackupStatus.authRequired)
                              Wrap(
                                spacing: 4,
                                children: [
                                  TextButton.icon(
                                    onPressed: backupService.isBusy
                                        ? null
                                        : () => _handleConnectDrive(
                                            context, backupService),
                                    icon: const Icon(Icons.refresh, size: 16),
                                    label: const Text('Reconnect'),
                                  ),
                                  TextButton(
                                    onPressed: backupService.isBusy
                                        ? null
                                        : () => backupService
                                            .disconnectGoogleDrive(),
                                    child: const Text('Sign Out'),
                                  ),
                                ],
                              )
                            else
                              TextButton(
                                onPressed: backupService.isBusy
                                    ? null
                                    : () async {
                                        final confirm = await showDialog<bool>(
                                          context: context,
                                          builder: (ctx) => AlertDialog(
                                            scrollable: true,
                                            title: const Text(
                                                'Disconnect Google Drive?'),
                                            content: const Text(
                                              'Auto-backup will stop until you connect a Google account again. Existing backups in Google Drive will NOT be deleted.',
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () =>
                                                    Navigator.pop(ctx, false),
                                                child: const Text('Cancel'),
                                              ),
                                              ElevatedButton(
                                                onPressed: () =>
                                                    Navigator.pop(ctx, true),
                                                child: const Text('Disconnect'),
                                              ),
                                            ],
                                          ),
                                        );
                                        if (confirm == true) {
                                          await backupService
                                              .disconnectGoogleDrive();
                                        }
                                      },
                                child: const Text('Disconnect'),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Enable Automatic Backup'),
                        subtitle: Text(
                          backupService.autoBackupEnabled
                              ? 'Automatically uploads snapshots to Google Drive'
                              : 'Auto-backup is paused (manual sync still available)',
                          style: const TextStyle(fontSize: 12),
                        ),
                        value: backupService.autoBackupEnabled,
                        onChanged: backupService.isBusy
                            ? null
                            : (val) => backupService.setAutoBackupEnabled(val),
                      ),
                      const SizedBox(height: 8),
                      DropdownButtonFormField<AutoBackupFrequency>(
                        value: backupService.autoBackupFrequency,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: 'Backup Frequency',
                          prefixIcon: Icon(Icons.schedule_rounded),
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        items: AutoBackupFrequency.values
                            .map(
                              (freq) => DropdownMenuItem(
                                value: freq,
                                child: Text(
                                  _frequencyLabel(freq),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (backupService.autoBackupEnabled &&
                                !backupService.isBusy)
                            ? (val) {
                                if (val != null) {
                                  backupService.setAutoBackupFrequency(val);
                                }
                              }
                            : null,
                      ),
                      const SizedBox(height: 14),
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final syncNowBtn = ElevatedButton.icon(
                            onPressed: (backupService.isBusy ||
                                    backupService.isCloudSyncing)
                                ? null
                                : () async {
                                    if (backupService.hasCloudConflict) {
                                      await CloudSyncUi.showCloudConflictDialog(
                                          context);
                                      return;
                                    }
                                    final ok = await backupService
                                        .runAutoBackupIfNeeded(force: true);
                                    if (!context.mounted) return;
                                    if (!ok && backupService.hasCloudConflict) {
                                      await CloudSyncUi.showCloudConflictDialog(
                                          context);
                                      return;
                                    }
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          ok
                                              ? 'Cloud backup uploaded to Google Drive!'
                                              : (backupService.lastCloudError ??
                                                  'Cloud backup failed.'),
                                        ),
                                        backgroundColor: ok
                                            ? Colors.green
                                            : Colors.orange.shade800,
                                      ),
                                    );
                                  },
                            icon: backupService.isCloudSyncing
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2, color: Colors.white),
                                  )
                                : const Icon(Icons.cloud_upload_rounded),
                            label: const Text('Backup Now to Drive'),
                            style: ElevatedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 13),
                            ),
                          );

                          final restoreCloudBtn = OutlinedButton.icon(
                            onPressed: backupService.isBusy
                                ? null
                                : () => _showCloudRestorePicker(
                                    context, backupService),
                            icon: const Icon(Icons.cloud_download_rounded),
                            label: const Text('Restore from Drive'),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 13),
                            ),
                          );

                          if (constraints.maxWidth < 430) {
                            return Column(
                              children: [
                                SizedBox(
                                    width: double.infinity, child: syncNowBtn),
                                const SizedBox(height: 10),
                                SizedBox(
                                    width: double.infinity,
                                    child: restoreCloudBtn),
                              ],
                            );
                          }

                          return Row(
                            children: [
                              Expanded(child: syncNowBtn),
                              const SizedBox(width: 10),
                              Expanded(child: restoreCloudBtn),
                            ],
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),

            const SizedBox(height: 20),

            // 2. LOCAL FILE BACKUP & RESTORE CARD
            Card(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.backup_rounded, color: Colors.blue, size: 28),
                        SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Local Database Backup & Restore',
                                  style: TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.bold)),
                              Text(
                                'Export or import your offline .db file manually',
                                style:
                                    TextStyle(fontSize: 12, color: Colors.grey),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 24),

                    // Last Backup Status
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text('Last Local Backup:',
                            style: TextStyle(fontWeight: FontWeight.w600)),
                        Chip(
                          avatar: Icon(
                            backupService.lastBackupTimestamp != null
                                ? Icons.check_circle
                                : Icons.info_outline,
                            color: backupService.lastBackupTimestamp != null
                                ? Colors.green
                                : Colors.grey,
                            size: 16,
                          ),
                          label: Text(
                            backupService.lastBackupTimestamp ??
                                'No backup yet',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // Export Backup Button
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: backupService.isBusy
                            ? null
                            : () async {
                                final success =
                                    await backupService.exportBackup(context);
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(success
                                          ? 'Backup exported! Share via WhatsApp, Email, or save to Files.'
                                          : 'Export failed. Please try again.'),
                                    ),
                                  );
                                }
                              },
                        icon: backupService.isBusy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.upload_file_rounded),
                        label: const Text('Export Backup'),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Share your database via WhatsApp, Email, USB, or save to your device storage.',
                      style: TextStyle(fontSize: 11, color: Colors.grey),
                    ),

                    const SizedBox(height: 16),

                    // Import / Restore Backup Button
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: backupService.isBusy
                            ? null
                            : () async {
                                final confirm = await showDialog<bool>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    scrollable: true,
                                    title: const Text('Restore from Backup?'),
                                    content: const Text(
                                      'This will REPLACE all current invoices, customers, and products with the backup file data.\n\nAre you sure?',
                                    ),
                                    actions: [
                                      TextButton(
                                          onPressed: () =>
                                              Navigator.pop(ctx, false),
                                          child: const Text('Cancel')),
                                      ElevatedButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, true),
                                        style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.orange),
                                        child: const Text('Yes, Restore'),
                                      ),
                                    ],
                                  ),
                                );
                                if (confirm == true) {
                                  final success =
                                      await backupService.importBackup();
                                  if (context.mounted) {
                                    if (success) {
                                      _reloadAllProviders(context);
                                    }
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(success
                                            ? 'Database restored successfully! All data updated.'
                                            : 'Restore failed. Please select a valid .db backup file.'),
                                      ),
                                    );
                                  }
                                }
                              },
                        icon: const Icon(Icons.download_rounded),
                        label: const Text('Import & Restore Backup'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Pick a .db backup file from your device to restore all data.',
                      style: TextStyle(fontSize: 11, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 20),

            // 3. APP SECURITY PIN LOCK CARD
            Card(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.shield_rounded,
                            color: Colors.purple, size: 28),
                        SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('App Security & PIN Lock',
                                  style: TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.bold)),
                              Text('Protect billing data with 4-digit passcode',
                                  style: TextStyle(
                                      fontSize: 12, color: Colors.grey)),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 24),
                    SwitchListTile(
                      title: const Text('Enable Security PIN'),
                      subtitle: Text(
                        lockService.isPinSet
                            ? 'Passcode protection is currently ACTIVE'
                            : 'No PIN code set yet',
                      ),
                      value: lockService.isPinEnabled && lockService.isPinSet,
                      onChanged: (val) async {
                        if (val) {
                          if (!lockService.isPinSet) {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) =>
                                      const PinLockScreen(mode: PinMode.create)),
                            );
                          } else {
                            await lockService.setPinEnabled(true);
                          }
                        } else {
                          await lockService.setPinEnabled(false);
                        }
                      },
                    ),
                    if (lockService.isPinSet) ...[
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.password_rounded),
                        title: const Text('Change Security PIN'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) =>
                                  const PinLockScreen(mode: PinMode.create)),
                        ),
                      ),
                      ListTile(
                        leading: const Icon(Icons.delete_forever_rounded,
                            color: Colors.red),
                        title: const Text('Remove Security PIN',
                            style: TextStyle(color: Colors.red)),
                        onTap: () async {
                          await lockService.removePin();
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                  content: Text('Security PIN removed.')),
                            );
                          }
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
