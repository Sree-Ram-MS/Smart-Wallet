import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'agent_inbox_protocol.dart';
import 'auth_service.dart';
import 'backup_service.dart';
import 'hive_service.dart';
import 'sync_coordinator.dart';
import 'sync_guard.dart';

export 'agent_inbox_protocol.dart';

class AgentInboxException implements Exception {
  final String message;
  const AgentInboxException(this.message);

  @override
  String toString() => message;
}

class AgentInboxStatus {
  final bool connected;
  final String? ownerEmail;
  final DateTime? lastSyncAt;
  final int pendingCount;
  final String? lastResult;

  const AgentInboxStatus({
    required this.connected,
    this.ownerEmail,
    this.lastSyncAt,
    this.pendingCount = 0,
    this.lastResult,
  });
}

class AgentInboxSyncResult {
  final int applied;
  final int skipped;
  final int failed;
  final List<String> failureReasons;

  const AgentInboxSyncResult({
    required this.applied,
    required this.skipped,
    required this.failed,
    this.failureReasons = const [],
  });

  String get summary =>
      '$applied applied, $skipped skipped, $failed failed';
}

class _GoogleHttpClient extends http.BaseClient {
  final GoogleSignInAccount _account;
  final http.Client _client = http.Client();

  _GoogleHttpClient(this._account);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final headers = await _account.authHeaders;
    request.headers.addAll(headers);
    return _client.send(request);
  }

  @override
  void close() {
    _client.close();
    super.close();
  }
}

/// Drive Agent Inbox: lets a trusted agent (Muse) add records to Smart
/// Wallet without a backend server.
///
/// The app creates two files in the user's Google Drive with the
/// `drive.file` scope, so the app can always find and update its own files:
///
/// - `smartwallet_agent_inbox.json` — queue of records written by the
///   agent through the user's connected Drive access.
/// - `smartwallet_agent_snapshot.json` — latest database snapshot, so the
///   agent can read current accounts/categories/balances before writing.
///
/// Threat model (protocol v2): Drive write access IS the authorization
/// boundary — only the owner's Google account (and an agent the owner has
/// connected to that Drive) can write the inbox file, so unsigned records
/// are accepted. The pairing key identifies the pairing (`keyHash` in the
/// inbox); it is not a signing secret. A record that does carry a
/// signature must verify against the key or it is rejected. The raw key
/// is kept in the local Hive settings box; only its SHA-256 hash is stored
/// in the inbox file. See AGENT_INBOX.md.
class AgentInboxService {
  static const String _keySetting = 'agent_inbox_api_key';
  static const String _ownerSetting = 'agent_inbox_owner_email';
  static const String _inboxFileIdSetting = 'agent_inbox_file_id';
  static const String _snapshotFileIdSetting = 'agent_inbox_snapshot_file_id';
  static const String _lastSyncSetting = 'agent_inbox_last_sync';
  static const String _pendingSetting = 'agent_inbox_pending_count';
  static const String _lastResultSetting = 'agent_inbox_last_result';
  static const String _processedSetting = 'agent_inbox_processed_ids';

  static bool _syncing = false;

  static bool get isConnected {
    final key = HiveService.settingsBox.get(_keySetting);
    return key is String && key.isNotEmpty;
  }

  static AgentInboxStatus status() {
    final box = HiveService.settingsBox;
    final lastSyncRaw = box.get(_lastSyncSetting);
    final pendingRaw = box.get(_pendingSetting);
    return AgentInboxStatus(
      connected: isConnected,
      ownerEmail: box.get(_ownerSetting) as String?,
      lastSyncAt:
          lastSyncRaw is String ? DateTime.tryParse(lastSyncRaw) : null,
      pendingCount: pendingRaw is int ? pendingRaw : 0,
      lastResult: box.get(_lastResultSetting) as String?,
    );
  }

  static String _generateApiKey() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    final encoded = base64Url.encode(bytes).replaceAll('=', '');
    return 'swk_$encoded';
  }

  /// Generates a fresh API key, creates/finds the Drive inbox + snapshot
  /// files, and returns the raw key so the UI can show it exactly once.
  ///
  /// Used for both first connect and regenerate: regenerating replaces the
  /// pairing key and the inbox `keyHash`; records signed with the old key
  /// stop verifying (unsigned records are unaffected).
  static Future<String> connectAndGenerateKey() async {
    final api = await _driveApi(interactive: true);
    final account = AuthService.googleSignIn.currentUser;
    if (api == null || account == null) {
      throw const AgentInboxException(
        'Google sign-in is required. Connect your Google account first, '
        'then try again.',
      );
    }

    final apiKey = _generateApiKey();
    final box = HiveService.settingsBox;
    await box.put(_keySetting, apiKey);
    await box.put(_ownerSetting, account.email);

    try {
      final inbox = await _ensureInboxFile(api, apiKey, account.email);
      await _uploadSnapshot(api);
      await box.put(_pendingSetting, inbox.records.length);
      await box.put(
        _lastResultSetting,
        'Connected. Waiting for agent records.',
      );
    } catch (e) {
      // Do not leave a half-connected state behind.
      await box.delete(_keySetting);
      await box.delete(_ownerSetting);
      if (e is AgentInboxException) rethrow;
      throw AgentInboxException('Could not set up Drive inbox files: $e');
    }
    return apiKey;
  }

  /// Stops agent sync. The Drive files are left in place (they are the
  /// user's files); only the local key and pairing state are cleared.
  static Future<void> revoke() async {
    final box = HiveService.settingsBox;
    await box.delete(_keySetting);
    await box.delete(_ownerSetting);
    await box.delete(_inboxFileIdSetting);
    await box.delete(_snapshotFileIdSetting);
    await box.delete(_pendingSetting);
    await box.delete(_lastResultSetting);
    await box.delete(_lastSyncSetting);
    await box.delete(_processedSetting);
  }

  /// Fire-and-forget sync for app start. Never throws and never prompts:
  /// it only runs when a key exists and a Google session is already
  /// available silently.
  static Future<AgentInboxSyncResult?> syncInBackground() async {
    if (!isConnected) return null;
    try {
      // Deterministic order via SyncCoordinator: cloud reconcile/pull
      // first, then this import, then cloud backup upload if records
      // were applied (hooks wired by the web build; no-op on main).
      AgentInboxSyncResult? result;
      await SyncCoordinator.launchSync(
        agentImport: () async {
          result = await syncNow(interactive: false);
          return result!.applied;
        },
      );
      return result;
    } catch (e) {
      debugPrint('[AgentInbox] Background sync skipped: $e');
      return null;
    }
  }

  /// Manual "Sync now": import, then upload the cloud backup if records
  /// were applied, so auto-sync can never pull the pre-import backup
  /// over them. UI should call this, not [syncNow] directly.
  static Future<AgentInboxSyncResult> syncNowAndUploadBackup() async {
    AgentInboxSyncResult? result;
    await SyncCoordinator.agentSync(
      agentImport: () async {
        result = await syncNow();
        return result!.applied;
      },
    );
    return result!;
  }

  static Future<AgentInboxSyncResult> syncNow({
    bool interactive = true,
  }) async {
    final box = HiveService.settingsBox;
    final apiKey = box.get(_keySetting);
    if (apiKey is! String || apiKey.isEmpty) {
      throw const AgentInboxException(
        'Agent Inbox is not connected yet. Generate an API key first.',
      );
    }
    if (_syncing) {
      throw const AgentInboxException('A sync is already in progress.');
    }
    _syncing = true;
    try {
      final api = await _driveApi(interactive: interactive);
      final account = AuthService.googleSignIn.currentUser;
      if (api == null || account == null) {
        throw const AgentInboxException(
          'Could not reach Google Drive. Check you are signed in and online.',
        );
      }

      final inbox = await _ensureInboxFile(api, apiKey, account.email);

      final processedIds = <String>{
        ...inbox.processedIds,
        ..._localProcessedIds(),
      };

      var applied = 0;
      var skipped = 0;
      final failures = <String>[];
      final remaining = <Object?>[];
      final seenIds = <String>{};

      for (final raw in inbox.records) {
        AgentRecord record;
        try {
          record = AgentRecord.parse(raw);
        } on FormatException catch (e) {
          failures.add(e.message);
          remaining.add(raw);
          continue;
        }

        if (processedIds.contains(record.id) || !seenIds.add(record.id)) {
          skipped++;
          continue;
        }

        if (!AgentInboxProtocol.verifyRecord(apiKey, record)) {
          failures.add('Record ${record.id}: invalid signature');
          remaining.add(raw);
          continue;
        }

        try {
          await _applyRecord(record);
          processedIds.add(record.id);
          applied++;
        } catch (e) {
          failures.add('Record ${record.id}: $e');
          remaining.add(raw);
        }
      }

      if (applied > 0) {
        // Mark local data dirty for cloud sync BEFORE any further
        // network awaits. Without this stamp, cloud sync's initial
        // reconcile (started in parallel on launch) can see "remote
        // changed, local unchanged" and auto-pull the old Drive backup
        // over these just-imported records. See sync_guard.dart.
        final appliedAt = DateTime.now();
        await box.put(
          SyncGuard.cloudSyncLocalModifiedKey,
          appliedAt.toIso8601String(),
        );
        // A cloud backup modified at/before this stamp predates the
        // import and must never be restored over it (SyncGuard).
        await box.put(
          SyncGuard.lastAgentImportKey,
          appliedAt.toIso8601String(),
        );
      }

      final updatedInbox = <String, dynamic>{
        'version': AgentInboxProtocol.version,
        'ownerEmail': account.email,
        'keyHash': AgentInboxProtocol.keyHash(apiKey),
        'createdAt': inbox.createdAt ?? DateTime.now().toUtc().toIso8601String(),
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
        'records': remaining,
        'processedIds': processedIds.toList()..sort(),
      };
      await _uploadJson(
        api,
        fileId: box.get(_inboxFileIdSetting) as String?,
        name: AgentInboxProtocol.inboxFileName,
        content: updatedInbox,
        settingKey: _inboxFileIdSetting,
      );
      await _uploadSnapshot(api);

      final result = AgentInboxSyncResult(
        applied: applied,
        skipped: skipped,
        failed: failures.length,
        failureReasons: failures,
      );
      await box.put(_processedSetting, processedIds.toList());
      await box.put(_pendingSetting, remaining.length);
      await box.put(_lastSyncSetting, DateTime.now().toIso8601String());
      await box.put(_lastResultSetting, result.summary);
      await box.put(_ownerSetting, account.email);
      return result;
    } finally {
      _syncing = false;
    }
  }

  // ─── Record application ─────────────────────────────────────────────────

  static Future<void> _applyRecord(AgentRecord record) async {
    final p = record.payload;
    switch (record.type) {
      case 'debt_credit':
        final accountId = _resolveAccountId(p['accountId'] as String?);
        final status = (p['status'] as String?) ?? 'active';
        var affectsAccount = (p['affectsAccount'] as bool?) ?? false;
        if (status == 'closed') affectsAccount = false;
        await HiveService.addDebtCredit(
          DebtCredit(
            id: '',
            direction: p['direction'] as String,
            personName: (p['personName'] as String).trim(),
            amount: (p['amount'] as num).toDouble(),
            accountId: accountId,
            categoryId: _resolveCategoryId(p['categoryId'] as String?),
            startDate: DateTime.parse(p['startDate'] as String),
            dueDate: p['dueDate'] == null
                ? null
                : DateTime.parse(p['dueDate'] as String),
            status: status,
            notes: (p['notes'] as String?) ?? '',
            affectsAccount: affectsAccount,
          ),
        );
        break;
      case 'transaction':
        final accountId = _resolveAccountId(
          p['accountId'] as String?,
          required: true,
        );
        String? toAccountId;
        if (p['toAccountId'] != null) {
          toAccountId = _resolveAccountId(
            p['toAccountId'] as String?,
            required: true,
          );
        }
        await HiveService.addTransaction(
          Transaction(
            id: '',
            type: p['type'] as String,
            amount: (p['amount'] as num).toDouble(),
            accountId: accountId,
            toAccountId: toAccountId,
            categoryId: _resolveCategoryId(p['categoryId'] as String?),
            date: DateTime.parse(p['date'] as String),
            note: (p['note'] as String?) ?? '',
          ),
        );
        break;
      case 'planned_payment':
        final accountId = _resolveAccountId(p['accountId'] as String?);
        await HiveService.addPlanned(
          PlannedPayment(
            id: '',
            name: (p['name'] as String).trim(),
            amount: (p['amount'] as num).toDouble(),
            accountId: accountId,
            categoryId: _resolveCategoryId(p['categoryId'] as String?),
            isRecurring: (p['isRecurring'] as bool?) ?? false,
            period: p['period'] as String?,
            nextDueDate: DateTime.parse(p['nextDueDate'] as String),
            note: (p['note'] as String?) ?? '',
          ),
        );
        break;
      default:
        throw AgentInboxException('Unknown record type: ${record.type}');
    }
  }

  /// Account resolution for agent records.
  ///
  /// A supplied accountId must exist in the wallet. When it is omitted
  /// (allowed for debt_credit and planned_payment, where the model still
  /// needs one), the first wallet account is used — the same default the
  /// debt form picks. With no accounts at all the record fails and stays
  /// pending until the user creates an account.
  static String _resolveAccountId(String? accountId, {bool required = false}) {
    final accounts = HiveService.getAccounts();
    if (accountId != null && accountId.isNotEmpty) {
      final exists = accounts.any((a) => a.id == accountId);
      if (!exists) {
        throw AgentInboxException('accountId $accountId not found in wallet');
      }
      return accountId;
    }
    if (required) {
      throw const AgentInboxException('accountId is required');
    }
    if (accounts.isEmpty) {
      throw const AgentInboxException(
        'no account exists in the wallet yet; create one and sync again',
      );
    }
    return accounts.first.id;
  }

  /// Unknown category ids are dropped rather than failing the record: the
  /// money movement matters more than its label, and categories can be
  /// renamed/deleted between snapshot and sync.
  static String? _resolveCategoryId(String? categoryId) {
    if (categoryId == null || categoryId.isEmpty) return null;
    final exists = HiveService.getCategories().any((c) => c.id == categoryId);
    return exists ? categoryId : null;
  }

  static Set<String> _localProcessedIds() {
    final raw = HiveService.settingsBox.get(_processedSetting);
    if (raw is List) {
      return raw.map((e) => e.toString()).toSet();
    }
    return <String>{};
  }

  // ─── Drive plumbing ─────────────────────────────────────────────────────

  static Future<drive.DriveApi?> _driveApi({
    required bool interactive,
  }) async {
    try {
      GoogleSignInAccount? account = AuthService.googleSignIn.currentUser;
      account ??= await AuthService.googleSignIn.signInSilently();
      if (account == null && interactive) {
        account = await AuthService.googleSignIn.signIn();
      }
      if (account == null) return null;

      try {
        final hasScope = await AuthService.googleSignIn.canAccessScopes([
          drive.DriveApi.driveFileScope,
        ]);
        if (!hasScope && interactive) {
          final granted = await AuthService.googleSignIn.requestScopes([
            drive.DriveApi.driveFileScope,
            drive.DriveApi.driveAppdataScope,
          ]);
          if (!granted) return null;
        }
      } catch (e) {
        debugPrint('[AgentInbox] Scope check warning: $e');
      }

      return drive.DriveApi(_GoogleHttpClient(account));
    } catch (e, st) {
      debugPrint('[AgentInbox] Drive auth error: $e\n$st');
      return null;
    }
  }

  static Future<String?> _findFileId(drive.DriveApi api, String name) async {
    final list = await api.files.list(
      q: "name = '$name' and trashed = false",
      $fields: 'files(id, name, modifiedTime)',
    );
    final files = list.files;
    if (files == null || files.isEmpty) return null;
    return files.first.id;
  }

  static Future<Map<String, dynamic>> _downloadJson(
    drive.DriveApi api,
    String fileId,
  ) async {
    final media = await api.files.get(
      fileId,
      downloadOptions: drive.DownloadOptions.fullMedia,
    ) as drive.Media;
    final bytes = <int>[];
    await for (final chunk in media.stream) {
      bytes.addAll(chunk);
    }
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) {
      throw const AgentInboxException('Drive file is not a JSON object');
    }
    return decoded.map((k, v) => MapEntry(k.toString(), v));
  }

  static Future<String> _uploadJson(
    drive.DriveApi api, {
    required String? fileId,
    required String name,
    required Map<String, dynamic> content,
    required String settingKey,
  }) async {
    final bytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(content),
    );
    final media = drive.Media(Stream.value(bytes), bytes.length);

    String id;
    if (fileId != null && fileId.isNotEmpty) {
      final meta = drive.File()..modifiedTime = DateTime.now().toUtc();
      final updated = await api.files.update(
        meta,
        fileId,
        uploadMedia: media,
      );
      id = updated.id ?? fileId;
    } else {
      final meta = drive.File()
        ..name = name
        ..description = 'Smart Wallet Agent Inbox (managed by the app)';
      final created = await api.files.create(meta, uploadMedia: media);
      id = created.id ?? '';
      if (id.isEmpty) {
        throw const AgentInboxException('Drive did not return a file id');
      }
    }
    await HiveService.settingsBox.put(settingKey, id);
    return id;
  }

  static Future<_InboxEnvelope> _ensureInboxFile(
    drive.DriveApi api,
    String apiKey,
    String ownerEmail,
  ) async {
    final box = HiveService.settingsBox;
    var fileId = box.get(_inboxFileIdSetting) as String?;
    fileId ??= await _findFileId(api, AgentInboxProtocol.inboxFileName);

    if (fileId == null) {
      final createdAt = DateTime.now().toUtc().toIso8601String();
      await _uploadJson(
        api,
        fileId: null,
        name: AgentInboxProtocol.inboxFileName,
        content: {
          'version': AgentInboxProtocol.version,
          'ownerEmail': ownerEmail,
          'keyHash': AgentInboxProtocol.keyHash(apiKey),
          'createdAt': createdAt,
          'updatedAt': createdAt,
          'records': <Object?>[],
          'processedIds': <String>[],
        },
        settingKey: _inboxFileIdSetting,
      );
      return _InboxEnvelope(
        records: const [],
        processedIds: const {},
        createdAt: createdAt,
      );
    }

    await box.put(_inboxFileIdSetting, fileId);
    final json = await _downloadJson(api, fileId);
    final rawRecords = json['records'];
    final rawProcessed = json['processedIds'];
    return _InboxEnvelope(
      records: rawRecords is List ? rawRecords : const [],
      processedIds: rawProcessed is List
          ? rawProcessed.map((e) => e.toString()).toSet()
          : const {},
      createdAt: json['createdAt'] as String?,
    );
  }

  static Future<void> _uploadSnapshot(drive.DriveApi api) async {
    final box = HiveService.settingsBox;
    var fileId = box.get(_snapshotFileIdSetting) as String?;
    fileId ??= await _findFileId(api, AgentInboxProtocol.snapshotFileName);
    await _uploadJson(
      api,
      fileId: fileId,
      name: AgentInboxProtocol.snapshotFileName,
      content: BackupService.createDatabaseSnapshot(),
      settingKey: _snapshotFileIdSetting,
    );
  }
}

class _InboxEnvelope {
  final List<Object?> records;
  final Set<String> processedIds;
  final String? createdAt;

  const _InboxEnvelope({
    required this.records,
    required this.processedIds,
    this.createdAt,
  });
}
