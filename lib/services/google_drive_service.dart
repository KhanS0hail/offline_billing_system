import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis_auth/auth_io.dart' as auth;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

class DriveBackupEntry {
  final String id;
  final String name;
  final int sizeBytes;
  final DateTime? modifiedTime;
  final String? platform;

  const DriveBackupEntry({
    required this.id,
    required this.name,
    required this.sizeBytes,
    this.modifiedTime,
    this.platform,
  });

  String get formattedSize {
    if (sizeBytes <= 0) return '-';
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class DriveConfigException implements Exception {
  final String message;
  const DriveConfigException(this.message);
  @override
  String toString() => message;
}

class DriveAuthExpiredException implements Exception {
  final String message;
  const DriveAuthExpiredException(this.message);
  @override
  String toString() => message;
}

class DriveOfflineException implements Exception {
  final String message;
  const DriveOfflineException(this.message);
  @override
  String toString() => message;
}

class GoogleDriveService {
  static const String backupFolderName = 'OfflineBillingBackups';
  static const List<String> _driveScopes = <String>[
    drive.DriveApi.driveFileScope,
  ];

  // Build-time OAuth definitions injected via --dart-define in CI/CD
  static const String _envDesktopClientId =
      String.fromEnvironment('GDRIVE_DESKTOP_CLIENT_ID');
  static const String _envDesktopClientSecret =
      String.fromEnvironment('GDRIVE_DESKTOP_CLIENT_SECRET');
  static const String _envAndroidServerClientId =
      String.fromEnvironment('GDRIVE_ANDROID_SERVER_CLIENT_ID');

  static const String _keyDesktopCredentials = 'gdrive_desktop_credentials_json';
  static const String _keyConnectedEmail = 'gdrive_connected_email';
  static const String _keyBackupFolderId = 'gdrive_backup_folder_id';

  static const String _keyOverrideDesktopId = 'gdrive_override_desktop_client_id';
  static const String _keyOverrideDesktopSecret =
      'gdrive_override_desktop_client_secret';
  static const String _keyOverrideAndroidServerId =
      'gdrive_override_android_server_client_id';

  bool _mobileInitialized = false;
  String? _initializedServerClientId;

  bool get isDesktopPlatform =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  bool get isMobilePlatform => Platform.isAndroid || Platform.isIOS;

  String get currentPlatformLabel {
    if (Platform.isAndroid) return 'Android';
    if (Platform.isIOS) return 'iOS';
    if (Platform.isMacOS) return 'macOS';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isLinux) return 'Linux';
    return 'Device';
  }

  bool hasCompiledConfigForCurrentPlatform() {
    if (isDesktopPlatform) {
      return _envDesktopClientId.trim().isNotEmpty &&
          _envDesktopClientSecret.trim().isNotEmpty;
    }
    if (Platform.isAndroid) {
      return _envAndroidServerClientId.trim().isNotEmpty;
    }
    return true;
  }

  Future<Map<String, String>> getEffectiveOAuthConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final desktopId = _envDesktopClientId.trim().isNotEmpty
        ? _envDesktopClientId.trim()
        : (prefs.getString(_keyOverrideDesktopId) ?? '').trim();
    final desktopSecret = _envDesktopClientSecret.trim().isNotEmpty
        ? _envDesktopClientSecret.trim()
        : (prefs.getString(_keyOverrideDesktopSecret) ?? '').trim();
    final androidServerId = _envAndroidServerClientId.trim().isNotEmpty
        ? _envAndroidServerClientId.trim()
        : (prefs.getString(_keyOverrideAndroidServerId) ?? '').trim();

    return {
      'desktopClientId': desktopId,
      'desktopClientSecret': desktopSecret,
      'androidServerClientId': androidServerId,
    };
  }

  Future<void> saveOverrideOAuthConfig({
    String? desktopClientId,
    String? desktopClientSecret,
    String? androidServerClientId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (desktopClientId != null) {
      await prefs.setString(_keyOverrideDesktopId, desktopClientId.trim());
    }
    if (desktopClientSecret != null) {
      await prefs.setString(
          _keyOverrideDesktopSecret, desktopClientSecret.trim());
    }
    if (androidServerClientId != null) {
      await prefs.setString(
          _keyOverrideAndroidServerId, androidServerClientId.trim());
    }
    // Reset mobile initialization if server client ID changed
    _mobileInitialized = false;
  }

  Future<bool> isConfiguredForCurrentPlatform() async {
    final cfg = await getEffectiveOAuthConfig();
    if (isDesktopPlatform) {
      return cfg['desktopClientId']!.isNotEmpty &&
          cfg['desktopClientSecret']!.isNotEmpty;
    }
    if (Platform.isAndroid) {
      return cfg['androidServerClientId']!.isNotEmpty;
    }
    return false;
  }

  Future<String?> getConnectedEmail() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_keyConnectedEmail);
  }

  Future<bool> hasSavedSession() async {
    final prefs = await SharedPreferences.getInstance();
    if (isDesktopPlatform) {
      final raw = prefs.getString(_keyDesktopCredentials);
      if (raw == null || raw.isEmpty) return false;
      try {
        final creds = auth.AccessCredentials.fromJson(
          jsonDecode(raw) as Map<String, dynamic>,
        );
        return creds.refreshToken != null && creds.refreshToken!.isNotEmpty;
      } catch (_) {
        return false;
      }
    }
    final email = prefs.getString(_keyConnectedEmail);
    return email != null && email.isNotEmpty;
  }

  Future<void> _ensureMobileInitialized() async {
    final cfg = await getEffectiveOAuthConfig();
    final serverClientId = cfg['androidServerClientId']!;
    if (Platform.isAndroid && serverClientId.isEmpty) {
      throw const DriveConfigException(
        'Android Web Client ID (GDRIVE_ANDROID_SERVER_CLIENT_ID) is not configured yet.',
      );
    }

    if (_mobileInitialized && _initializedServerClientId == serverClientId) {
      return;
    }

    await GoogleSignIn.instance.initialize(
      serverClientId: serverClientId.isNotEmpty ? serverClientId : null,
    );
    _mobileInitialized = true;
    _initializedServerClientId = serverClientId;
  }

  Future<auth.AuthClient?> _createAuthClient({required bool interactive}) async {
    if (isDesktopPlatform) {
      return await _createDesktopAuthClient(interactive: interactive);
    }
    if (isMobilePlatform) {
      return await _createMobileAuthClient(interactive: interactive);
    }
    throw UnsupportedError('Google Drive backup is not supported on this OS.');
  }

  Future<auth.AuthClient?> _createDesktopAuthClient({
    required bool interactive,
  }) async {
    final cfg = await getEffectiveOAuthConfig();
    final clientIdStr = cfg['desktopClientId']!;
    final clientSecret = cfg['desktopClientSecret']!;

    if (clientIdStr.isEmpty || clientSecret.isEmpty) {
      if (interactive) {
        throw const DriveConfigException(
          'Desktop OAuth Client ID & Secret are not configured yet.',
        );
      }
      return null;
    }

    final clientId = auth.ClientId(clientIdStr, clientSecret);
    final prefs = await SharedPreferences.getInstance();

    if (!interactive) {
      final raw = prefs.getString(_keyDesktopCredentials);
      if (raw == null || raw.isEmpty) return null;

      try {
        final creds = auth.AccessCredentials.fromJson(
          jsonDecode(raw) as Map<String, dynamic>,
        );
        if (creds.refreshToken == null || creds.refreshToken!.isEmpty) {
          return null;
        }
        final autoClient = auth.autoRefreshingClient(
          clientId,
          creds,
          http.Client(),
        );
        autoClient.credentialUpdates.listen((updated) {
          unawaited(
            prefs.setString(
              _keyDesktopCredentials,
              jsonEncode(updated.toJson()),
            ),
          );
        });
        return autoClient;
      } catch (_) {
        return null;
      }
    }

    final client = await auth.clientViaUserConsent(
      clientId,
      _driveScopes,
      (String url) async {
        final uri = Uri.parse(url);
        final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
        if (!ok) {
          throw Exception('Could not open web browser for Google login.');
        }
      },
    );

    await prefs.setString(
      _keyDesktopCredentials,
      jsonEncode(client.credentials.toJson()),
    );
    return client;
  }

  Future<auth.AuthClient?> _createMobileAuthClient({
    required bool interactive,
  }) async {
    await _ensureMobileInitialized();
    final prefs = await SharedPreferences.getInstance();

    GoogleSignInAccount? account;
    final Future<GoogleSignInAccount?>? lightweightFuture =
        GoogleSignIn.instance.attemptLightweightAuthentication();
    if (lightweightFuture != null) {
      try {
        account = await lightweightFuture;
      } catch (_) {
        account = null;
      }
    }

    if (account == null && interactive) {
      if (!GoogleSignIn.instance.supportsAuthenticate()) {
        throw const DriveConfigException(
          'Interactive Google Sign-In is unavailable on this device.',
        );
      }
      account = await GoogleSignIn.instance.authenticate(
        scopeHint: _driveScopes,
      );
    }

    if (account == null) {
      return null;
    }

    GoogleSignInClientAuthorization? authorization =
        await account.authorizationClient.authorizationForScopes(_driveScopes);

    if (authorization == null && interactive) {
      authorization =
          await account.authorizationClient.authorizeScopes(_driveScopes);
    }

    if (authorization == null) {
      return null;
    }

    await prefs.setString(_keyConnectedEmail, account.email);
    return authorization.authClient(scopes: _driveScopes);
  }

  /// Interactively connects a Google account and returns the user's email.
  Future<String> signInInteractive() async {
    auth.AuthClient? client;
    try {
      client = await _createAuthClient(interactive: true);
      if (client == null) {
        throw const DriveAuthExpiredException('Google sign-in was cancelled.');
      }

      final driveApi = drive.DriveApi(client);
      final about = await driveApi.about.get(
        $fields: 'user(emailAddress,displayName)',
      );
      final email = about.user?.emailAddress ??
          (await getConnectedEmail()) ??
          'Connected Google Account';

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyConnectedEmail, email);

      if (isDesktopPlatform && client is auth.AutoRefreshingAuthClient) {
        await prefs.setString(
          _keyDesktopCredentials,
          jsonEncode(client.credentials.toJson()),
        );
      }

      return email;
    } catch (e) {
      throw _classifyError(e);
    } finally {
      client?.close();
    }
  }

  Future<void> signOut() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyDesktopCredentials);
    await prefs.remove(_keyConnectedEmail);
    await prefs.remove(_keyBackupFolderId);

    if (isMobilePlatform) {
      try {
        await _ensureMobileInitialized();
        await GoogleSignIn.instance.disconnect();
      } catch (_) {
        try {
          await GoogleSignIn.instance.signOut();
        } catch (_) {}
      }
    }
  }

  Future<String> _getOrCreateBackupFolder(drive.DriveApi driveApi) async {
    final prefs = await SharedPreferences.getInstance();
    final cachedId = prefs.getString(_keyBackupFolderId);

    if (cachedId != null && cachedId.isNotEmpty) {
      try {
        final existing = await driveApi.files.get(
          cachedId,
          $fields: 'id,trashed',
        ) as drive.File;
        if (existing.id != null && existing.trashed != true) {
          return existing.id!;
        }
      } on drive.DetailedApiRequestError catch (e) {
        if (e.status != 404) rethrow;
      }
    }

    final query =
        "name = '$backupFolderName' and mimeType = 'application/vnd.google-apps.folder' and trashed = false";
    final listRes = await driveApi.files.list(
      q: query,
      spaces: 'drive',
      pageSize: 1,
      $fields: 'files(id,name)',
    );

    if (listRes.files != null && listRes.files!.isNotEmpty) {
      final folderId = listRes.files!.first.id!;
      await prefs.setString(_keyBackupFolderId, folderId);
      return folderId;
    }

    final folderMetadata = drive.File()
      ..name = backupFolderName
      ..mimeType = 'application/vnd.google-apps.folder';
    final created = await driveApi.files.create(
      folderMetadata,
      $fields: 'id',
    );
    final newId = created.id!;
    await prefs.setString(_keyBackupFolderId, newId);
    return newId;
  }

  Future<DriveBackupEntry> uploadBackupFile(
    File file,
    String fileName, {
    int keepCount = 10,
  }) async {
    auth.AuthClient? client;
    try {
      client = await _createAuthClient(interactive: false);
      if (client == null) {
        throw const DriveAuthExpiredException(
          'Google Drive session expired. Please sign in again.',
        );
      }

      final driveApi = drive.DriveApi(client);
      final folderId = await _getOrCreateBackupFolder(driveApi);
      final fileLength = await file.length();

      final metadata = drive.File()
        ..name = fileName
        ..parents = <String>[folderId]
        ..appProperties = <String, String>{
          'app': 'offline_billing_system',
          'platform': currentPlatformLabel,
        };

      final media = drive.Media(
        file.openRead(),
        fileLength,
        contentType: 'application/x-sqlite3',
      );

      final uploaded = await driveApi.files.create(
        metadata,
        uploadMedia: media,
        $fields: 'id,name,size,modifiedTime,appProperties',
      );

      if (keepCount > 0) {
        await _pruneOldBackupsInternal(driveApi, folderId, keepCount: keepCount);
      }

      if (isDesktopPlatform && client is auth.AutoRefreshingAuthClient) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          _keyDesktopCredentials,
          jsonEncode(client.credentials.toJson()),
        );
      }

      return DriveBackupEntry(
        id: uploaded.id!,
        name: uploaded.name ?? fileName,
        sizeBytes: int.tryParse(uploaded.size ?? '') ?? fileLength,
        modifiedTime: uploaded.modifiedTime?.toLocal(),
        platform: uploaded.appProperties?['platform'] ?? currentPlatformLabel,
      );
    } catch (e) {
      throw _classifyError(e);
    } finally {
      client?.close();
    }
  }

  Future<List<DriveBackupEntry>> listBackups({int maxResults = 30}) async {
    auth.AuthClient? client;
    try {
      client = await _createAuthClient(interactive: false);
      if (client == null) {
        throw const DriveAuthExpiredException(
          'Google Drive session expired. Please sign in again.',
        );
      }

      final driveApi = drive.DriveApi(client);
      final folderId = await _getOrCreateBackupFolder(driveApi);

      final res = await driveApi.files.list(
        q: "'$folderId' in parents and trashed = false",
        orderBy: 'modifiedTime desc',
        pageSize: maxResults,
        $fields: 'files(id,name,size,modifiedTime,appProperties)',
      );

      final files = res.files ?? <drive.File>[];
      return files
          .where((f) => f.id != null)
          .map(
            (f) => DriveBackupEntry(
              id: f.id!,
              name: f.name ?? 'billing_backup.db',
              sizeBytes: int.tryParse(f.size ?? '') ?? 0,
              modifiedTime: f.modifiedTime?.toLocal(),
              platform: f.appProperties?['platform'],
            ),
          )
          .toList();
    } catch (e) {
      throw _classifyError(e);
    } finally {
      client?.close();
    }
  }

  /// Returns the most recently modified backup in OfflineBillingBackups, or null if none exist.
  Future<DriveBackupEntry?> getLatestBackup() async {
    final list = await listBackups(maxResults: 1);
    if (list.isEmpty) return null;
    return list.first;
  }

  Future<File> downloadBackupFile(String fileId, String destinationPath) async {
    auth.AuthClient? client;
    try {
      client = await _createAuthClient(interactive: false);
      if (client == null) {
        throw const DriveAuthExpiredException(
          'Google Drive session expired. Please sign in again.',
        );
      }

      final driveApi = drive.DriveApi(client);
      final media = await driveApi.files.get(
        fileId,
        downloadOptions: drive.DownloadOptions.fullMedia,
      ) as drive.Media;

      final outFile = File(destinationPath);
      await outFile.parent.create(recursive: true);
      final sink = outFile.openWrite();
      try {
        await sink.addStream(media.stream);
        await sink.flush();
      } finally {
        await sink.close();
      }
      return outFile;
    } catch (e) {
      throw _classifyError(e);
    } finally {
      client?.close();
    }
  }

  Future<void> _pruneOldBackupsInternal(
    drive.DriveApi driveApi,
    String folderId, {
    required int keepCount,
  }) async {
    try {
      final res = await driveApi.files.list(
        q: "'$folderId' in parents and trashed = false",
        orderBy: 'modifiedTime desc',
        pageSize: 100,
        $fields: 'files(id,name)',
      );

      final files = res.files ?? <drive.File>[];
      if (files.length <= keepCount) return;

      for (final oldFile in files.skip(keepCount)) {
        if (oldFile.id != null) {
          try {
            await driveApi.files.delete(oldFile.id!);
          } catch (_) {
            // Best-effort cleanup
          }
        }
      }
    } catch (_) {
      // Best-effort cleanup
    }
  }

  Exception _classifyError(Object error) {
    if (error is DriveConfigException ||
        error is DriveAuthExpiredException ||
        error is DriveOfflineException) {
      return error as Exception;
    }

    if (error is SocketException ||
        error is TimeoutException ||
        error is HandshakeException) {
      return const DriveOfflineException(
        'No internet connection. Backup will retry automatically when online.',
      );
    }

    if (error is http.ClientException) {
      return const DriveOfflineException(
        'Network error reaching Google Drive. Will retry automatically.',
      );
    }

    if (error is auth.UserConsentException) {
      return const DriveAuthExpiredException('Google sign-in was cancelled.');
    }

    if (error is auth.AccessDeniedException) {
      return const DriveAuthExpiredException(
        'Google Drive access denied or expired. Please sign in again.',
      );
    }

    if (error is auth.ServerRequestFailedException) {
      final msg = error.toString().toLowerCase();
      if (msg.contains('invalid_grant') ||
          msg.contains('token') ||
          msg.contains('401') ||
          msg.contains('400')) {
        unawaited(_clearDesktopTokens());
        return const DriveAuthExpiredException(
          'Google Drive session expired. Please reconnect your account.',
        );
      }
      return DriveOfflineException('Could not reach Google auth server: $error');
    }

    if (error is drive.DetailedApiRequestError) {
      if (error.status == 401 || error.status == 403) {
        unawaited(_clearDesktopTokens());
        return const DriveAuthExpiredException(
          'Google Drive authorization expired. Please reconnect your account.',
        );
      }
    }

    if (error is GoogleSignInException) {
      if (error.code == GoogleSignInExceptionCode.canceled) {
        return const DriveAuthExpiredException('Google sign-in was cancelled.');
      }
      if (error.code == GoogleSignInExceptionCode.clientConfigurationError) {
        return DriveConfigException(
          'Google Sign-In configuration error: ${error.description ?? error.code.name}',
        );
      }
      return DriveAuthExpiredException(
        error.description ?? 'Google Sign-In failed (${error.code.name}).',
      );
    }

    final lower = error.toString().toLowerCase();
    if (lower.contains('socketexception') ||
        lower.contains('failed host lookup') ||
        lower.contains('network is unreachable') ||
        lower.contains('connection refused') ||
        lower.contains('timed out')) {
      return const DriveOfflineException(
        'Offline or unstable network. Backup will sync when online.',
      );
    }

    if (lower.contains('invalid_grant') || lower.contains('unauthorized')) {
      unawaited(_clearDesktopTokens());
      return const DriveAuthExpiredException(
        'Google Drive login expired. Please sign in again.',
      );
    }

    return Exception(error.toString());
  }

  Future<void> _clearDesktopTokens() async {
    if (!isDesktopPlatform) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyDesktopCredentials);
  }
}
