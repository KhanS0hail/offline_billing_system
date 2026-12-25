import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'database/database_helper.dart';
import 'providers/company_provider.dart';
import 'providers/customer_provider.dart';
import 'providers/invoice_provider.dart';
import 'providers/product_provider.dart';
import 'screens/main_shell.dart';
import 'screens/pin_lock_screen.dart';
import 'services/app_lock_service.dart';
import 'services/backup_service.dart';
import 'theme/theme_provider.dart';
import 'widgets/cloud_sync_ui.dart';

final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize SQLite database & core services before first frame
  await DatabaseHelper.instance.database;

  final backupService = BackupService();
  DatabaseHelper.instance.onDataMutated = backupService.onDatabaseMutated;

  final appLockService = AppLockService();
  await Future.wait([
    backupService.ensureInitialized(),
    appLockService.ensureInitialized(),
  ]);

  // Global Error Handler: Suppress debug overflow banners & render clean responsive layout fallbacks
  ErrorWidget.builder = (FlutterErrorDetails details) {
    bool isOverflowError = false;
    if (details.exception is FlutterError) {
      final exception = details.exception as FlutterError;
      isOverflowError = exception.diagnostics.any(
        (e) => e.value.toString().startsWith("A RenderFlex overflowed by"),
      );
    }
    if (isOverflowError) {
      // Gracefully return an invisible shrink widget instead of yellow/black error banners!
      return const SizedBox.shrink();
    }
    return ErrorWidget(details.exception);
  };

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider(create: (_) => CompanyProvider()),
        ChangeNotifierProvider(create: (_) => CustomerProvider()),
        ChangeNotifierProvider(create: (_) => ProductProvider()),
        ChangeNotifierProvider(create: (_) => InvoiceProvider()),
        ChangeNotifierProvider<AppLockService>.value(value: appLockService),
        ChangeNotifierProvider<BackupService>.value(value: backupService),
      ],
      child: const BillingApp(),
    ),
  );
}

class BillingApp extends StatefulWidget {
  const BillingApp({super.key});

  @override
  State<BillingApp> createState() => _BillingAppState();
}

class _BillingAppState extends State<BillingApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final backupService = Provider.of<BackupService>(context, listen: false);
    final lockService = Provider.of<AppLockService>(context, listen: false);

    if (state == AppLifecycleState.resumed) {
      if (lockService.isLocked) return;
      unawaited(() async {
        final result = await backupService.syncOnAppLaunchOrResume(
          isResume: true,
        );
        final overlayContext = appNavigatorKey.currentState?.overlay?.context;
        if (overlayContext != null &&
            overlayContext.mounted &&
            !lockService.isLocked) {
          await CloudSyncUi.handleSyncResult(
            overlayContext,
            result,
            isResume: true,
          );
        }
      }());
    } else if (state == AppLifecycleState.paused) {
      if (Platform.isAndroid || Platform.isIOS) {
        unawaited(backupService.flushPendingAutoBackupOnPause());
      }
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (CloudSyncUi.bypassNextExitRequest) {
      CloudSyncUi.bypassNextExitRequest = false;
      return AppExitResponse.exit;
    }

    final lockService = Provider.of<AppLockService>(context, listen: false);
    if (lockService.isLocked) {
      return AppExitResponse.exit;
    }

    final overlayContext = appNavigatorKey.currentState?.overlay?.context;
    if (overlayContext == null || !overlayContext.mounted) {
      return AppExitResponse.exit;
    }

    try {
      final shouldExit = await CloudSyncUi.performSaveAndExitFlow(
        overlayContext,
        explicitlyTriggered: false,
        skipPromptIfClean: true,
      );
      if (!shouldExit) {
        return AppExitResponse.cancel;
      }
      await DatabaseHelper.instance.close();
    } catch (_) {
      // Allow close cleanly if UI overlay is no longer active.
    }
    return AppExitResponse.exit;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);

    return MaterialApp(
      navigatorKey: appNavigatorKey,
      title: 'Offline Billing System',
      debugShowCheckedModeBanner: false,
      themeMode: themeProvider.themeMode,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        colorSchemeSeed: Colors.blue,
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: Colors.blue,
      ),
      home: Consumer<AppLockService>(
        builder: (context, lockService, child) {
          if (lockService.isLocked) {
            return const PinLockScreen(mode: PinMode.verify);
          }
          return const MainShell();
        },
      ),
    );
  }
}
