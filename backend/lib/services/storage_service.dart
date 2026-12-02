import 'dart:convert';
import 'dart:math';

import 'package:gisila/gisila.dart' hide Query;
import 'package:gisila_orm/gisila.dart';
import 'package:gisila_panel/authz/authz.dart';
import 'package:gisila_panel/infra/redis_client.dart';
import 'package:gisila_panel/models/models.dart';
import 'package:gisila_panel/services/apps_service.dart';
import 'package:gisila_panel/infra/secret_box.dart';

/// S3-compatible object storage (Model B).
///
/// A [StorageProvider] is an endpoint — a self-hosted server installed and run
/// by the panel (`kind=garage`; `kind=minio` for installs from before MinIO
/// stopped publishing downloads) or an external connector (`kind=external`,
/// credentials only). [StorageBucket]s are provisioned inside
/// a provider and surfaced to apps as `<prefix>_*` env vars via
/// [AppStorageLink], which injects the credentials into the app's env on link.
class StorageService extends Service {
  Database get _db => db<Database>();

  // ── Providers ───────────────────────────────────────────────────────────────

  Future<List<StorageProvider>> listProviders() =>
      Query<StorageProvider>(StorageProviderTable.metadata)
          .orderBy(StorageProviderTable.createdAt, desc: true)
          .all(_db.context());

  Future<StorageProvider> findProvider(int id) async {
    final row = await Query<StorageProvider>(StorageProviderTable.metadata)
        .where(StorageProviderTable.id.eq(id))
        .first(_db.context());
    if (row == null) throw NotFound('Storage provider #$id not found.');
    return row;
  }

  /// Whether [kind] is a server the panel installs and runs on this host.
  static bool isLocal(String kind) => kind == 'garage' || kind == 'minio';

  /// Why Garage can't be installed on [port] next to the [existing]
  /// providers, or null.
  ///
  /// One Garage per host. A MinIO may stay installed alongside it (migration
  /// mode): its buckets are copied to Garage while the apps keep using MinIO,
  /// then the apps switch over and MinIO is removed. A failed Garage doesn't
  /// count; [installGarage] replaces it.
  static String? garageInstallConflict(
    Iterable<({String kind, String status, String endpoint})> existing,
    int port,
  ) {
    for (final p in existing) {
      if (p.kind == 'garage' && p.status != 'failed') {
        return 'Garage is already installed.';
      }
    }
    // Garage takes port..port+2; MinIO its API port and the console on +1.
    final garagePorts = {port, port + 1, port + 2};
    for (final p in existing.where((p) => p.kind == 'minio')) {
      final minioPort = Uri.tryParse(p.endpoint)?.port;
      if (minioPort == null) continue;
      if (garagePorts.contains(minioPort) ||
          garagePorts.contains(minioPort + 1)) {
        return 'Ports $port-${port + 2} overlap MinIO (${p.endpoint}); '
            'pick another port.';
      }
    }
    return null;
  }

  /// Lower-case host of [url], or null when there is none.
  static String? hostOf(String? url) {
    final host = Uri.tryParse((url ?? '').trim())?.host.toLowerCase() ?? '';
    return host.isEmpty ? null : host;
  }

  /// Why [urls] can't be published for provider [selfId], or null: each
  /// hostname gets one nginx vhost, so two providers can't share one. During
  /// a MinIO to Garage move, MinIO gives its hostname up first (expose with
  /// an empty URL), then Garage takes it.
  static String? publicHostConflict(
    Iterable<({int id, String displayName, String? publicUrl, String? consoleUrl})>
        providers,
    int? selfId,
    Iterable<String?> urls,
  ) {
    final wanted = urls.map(hostOf).whereType<String>().toSet();
    for (final p in providers) {
      if (p.id == selfId) continue;
      for (final taken in [hostOf(p.publicUrl), hostOf(p.consoleUrl)]) {
        if (taken != null && wanted.contains(taken)) {
          return '$taken is already used by "${p.displayName}". Clear it '
              'there first.';
        }
      }
    }
    return null;
  }

  Future<List<({int id, String displayName, String? publicUrl, String? consoleUrl})>>
      _providerHosts() async {
    final all = await Query<StorageProvider>(StorageProviderTable.metadata)
        .all(_db.context());
    return [
      for (final p in all)
        (
          id: p.id!,
          displayName: p.displayName,
          publicUrl: p.publicUrl,
          consoleUrl: p.consoleUrl,
        ),
    ];
  }

  /// Install (or re-install) the self-hosted Garage server. See
  /// [garageInstallConflict] for what may already be installed.
  Future<StorageProvider> installGarage({
    required String displayName,
    int port = 3900,
    String? publicUrl,
  }) async {
    // Garage also takes port+1 (RPC) and port+2 (website endpoint).
    if (port < 1024 || port > 65533) {
      throw HttpException(422, 'Port must be between 1024 and 65533.');
    }
    final locals = await Query<StorageProvider>(StorageProviderTable.metadata)
        .where(StorageProviderTable.kind.inList(['garage', 'minio']))
        .all(_db.context());
    final conflict = garageInstallConflict([
      for (final p in locals)
        (kind: p.kind, status: p.status ?? '', endpoint: p.endpoint),
    ], port);
    if (conflict != null) throw HttpException(409, conflict);
    final hostConflict =
        publicHostConflict(await _providerHosts(), null, [publicUrl]);
    if (hostConflict != null) throw HttpException(409, hostConflict);
    for (final failed in locals.where(
        (p) => p.kind == 'garage' && p.status == 'failed')) {
      await Query<StorageProvider>(StorageProviderTable.metadata)
          .where(StorageProviderTable.id.eq(failed.id!))
          .delete()
          .run(_db.context());
    }

    final now = DateTime.now().toUtc();
    final provider =
        await Query<StorageProvider>(StorageProviderTable.metadata)
            .insert(<String, Object?>{
      'kind': 'garage',
      'displayName': displayName,
      'endpoint': 'http://127.0.0.1:$port',
      'region': 'us-east-1',
      'publicUrl': publicUrl,
      // Admin key the worker passes to the agent on install.
      'accessKey': _garageKeyId(),
      'secretKey': SecretBox.instance
          .seal(_garageSecret(), SecretBox.storageProviderSecret),
      'forcePathStyle': true,
      'status': 'pending',
      'createdAt': now.toIso8601String(),
    }).one(_db.context());

    await _enqueue('install_server', {'providerId': provider.id});
    return findProvider(provider.id!);
  }

  /// Register an external S3-compatible endpoint (R2, AWS S3, Backblaze B2 …).
  /// Nothing is installed — it is usable immediately (`config_only`).
  Future<StorageProvider> addExternal({
    required String displayName,
    required String endpoint,
    required String accessKey,
    required String secretKey,
    String region = 'us-east-1',
    String? publicUrl,
    bool forcePathStyle = true,
  }) async {
    if (!endpoint.startsWith('http://') && !endpoint.startsWith('https://')) {
      throw HttpException(422, 'Endpoint must start with http:// or https://');
    }
    final now = DateTime.now().toUtc();
    final provider =
        await Query<StorageProvider>(StorageProviderTable.metadata)
            .insert(<String, Object?>{
      'kind': 'external',
      'displayName': displayName,
      'endpoint': endpoint,
      'region': region,
      'publicUrl': publicUrl,
      'accessKey': accessKey,
      'secretKey':
          SecretBox.instance.seal(secretKey, SecretBox.storageProviderSecret),
      'forcePathStyle': forcePathStyle,
      'status': 'config_only',
      'installedAt': now.toIso8601String(),
      'createdAt': now.toIso8601String(),
    }).one(_db.context());
    return findProvider(provider.id!);
  }

  /// Set (or clear) a provider's public URL (and, for MinIO, its console URL).
  /// For a local server this also (re)creates the nginx reverse-proxy vhost(s)
  /// so it is reachable at those hostnames — it only binds 127.0.0.1, so
  /// without this the URLs 404. The public URL is re-injected into
  /// every linked app's `<prefix>_PUBLIC_URL` env var.
  Future<StorageProvider> setPublicUrl(
    int id,
    String? publicUrl, {
    String? consoleUrl,
    bool updateConsole = false,
    bool issueCert = true,
  }) async {
    final p = await findProvider(id);
    final clean = (publicUrl ?? '').trim();
    if (clean.isNotEmpty &&
        !clean.startsWith('http://') &&
        !clean.startsWith('https://')) {
      throw HttpException(422, 'Public URL must start with http:// or https://');
    }
    final cleanConsole = (consoleUrl ?? '').trim();
    if (updateConsole &&
        cleanConsole.isNotEmpty &&
        !cleanConsole.startsWith('http://') &&
        !cleanConsole.startsWith('https://')) {
      throw HttpException(422, 'Console URL must start with http:// or https://');
    }
    if (isLocal(p.kind)) {
      final conflict = publicHostConflict(await _providerHosts(), id,
          [clean, if (updateConsole) cleanConsole]);
      if (conflict != null) throw HttpException(409, conflict);
    }
    await _patchProvider(id, {
      'publicUrl': clean.isEmpty ? null : clean,
      if (updateConsole) 'consoleUrl': cleanConsole.isEmpty ? null : cleanConsole,
    });
    await _reinjectProviderLinks(id);
    // Only a local server needs an nginx front; external providers' public
    // URL is just a CDN/base metadata value with nothing to expose.
    if (isLocal(p.kind)) {
      await _enqueue('expose_server', {'providerId': id, 'issueCert': issueCert});
    }
    return findProvider(id);
  }

  /// Re-write `<prefix>_*` env vars for every app linked to any bucket under
  /// [providerId] (used when the public URL or other provider settings change).
  Future<void> _reinjectProviderLinks(int providerId) async {
    final provider = await findProvider(providerId);
    final buckets = await listBuckets(providerId);
    for (final b in buckets) {
      final links = await Query<AppStorageLink>(AppStorageLinkTable.metadata)
          .where(AppStorageLinkTable.bucketId.eq(b.id!))
          .all(_db.context());
      for (final link in links) {
        await _injectEnv(link.appId, link.envPrefix ?? 'S3', provider, b);
      }
    }
  }

  Future<StorageProvider> startProvider(int id) async {
    final p = await findProvider(id);
    if (!isLocal(p.kind)) return p; // external is always "on"
    if (p.status == 'running') return p;
    await _patchProvider(id, {'status': 'pending'});
    await _enqueue('start_server', {'providerId': id});
    return findProvider(id);
  }

  Future<StorageProvider> stopProvider(int id) async {
    final p = await findProvider(id);
    if (!isLocal(p.kind)) {
      throw HttpException(422, 'Only a local storage server can be stopped.');
    }
    if (p.status == 'stopped') return p;
    await _enqueue('stop_server', {'providerId': id});
    return findProvider(id);
  }

  /// Remove a provider. A local server gets an agent uninstall; for external
  /// it just drops the record. Either way, every bucket linked to an app first
  /// has its injected env vars stripped so apps aren't left with dead creds.
  Future<void> uninstallProvider(int id) async {
    final p = await findProvider(id);
    // Strip injected env vars for all buckets under this provider.
    final buckets = await listBuckets(id);
    for (final b in buckets) {
      await _removeAllLinksForBucket(b.id!);
    }
    if (isLocal(p.kind)) {
      await _patchProvider(id, {'status': 'uninstalling'});
      await _enqueue('uninstall_server', {'providerId': id});
    } else {
      await Query<StorageProvider>(StorageProviderTable.metadata)
          .where(StorageProviderTable.id.eq(id))
          .delete()
          .run(_db.context());
    }
  }

  // ── Buckets ─────────────────────────────────────────────────────────────────

  Future<List<StorageBucket>> listBuckets(int providerId) =>
      Query<StorageBucket>(StorageBucketTable.metadata)
          .where(StorageBucketTable.providerId.eq(providerId))
          .orderBy(StorageBucketTable.createdAt, desc: true)
          .all(_db.context());

  Future<StorageBucket> findBucket(int id) async {
    final row = await Query<StorageBucket>(StorageBucketTable.metadata)
        .where(StorageBucketTable.id.eq(id))
        .first(_db.context());
    if (row == null) throw NotFound('Bucket #$id not found.');
    return row;
  }

  Future<StorageBucket> createBucket({
    required int providerId,
    required String bucketName,
    bool isPublic = false,
  }) async {
    final provider = await findProvider(providerId);
    if (isLocal(provider.kind) && provider.status != 'running') {
      throw HttpException(
          422, 'The storage server must be running to create a bucket.');
    }
    _validateBucketName(bucketName);

    // Local servers get a dedicated, bucket-scoped key; external providers
    // reuse the provider credentials (no IAM user minting over plain S3).
    final (scopedAccess, scopedSecret) = switch (provider.kind) {
      'garage' => (_garageKeyId(), _garageSecret()),
      'minio' => (_generateAccessKey(), _generateSecret()),
      _ => (provider.accessKey, provider.plainSecretKey),
    };

    final now = DateTime.now().toUtc();
    final bucket = await Query<StorageBucket>(StorageBucketTable.metadata)
        .insert(<String, Object?>{
      'providerId': providerId,
      'bucketName': bucketName,
      'accessKey': scopedAccess,
      'secretKey':
          SecretBox.instance.seal(scopedSecret, SecretBox.storageBucketSecret),
      'isPublic': isPublic,
      'status': 'pending',
      'createdAt': now.toIso8601String(),
    }).one(_db.context());

    await _enqueue('create_bucket', {
      'providerId': providerId,
      'bucketId': bucket.id,
    });
    return findBucket(bucket.id!);
  }

  Future<void> deleteBucket(int id) async {
    final bucket = await findBucket(id);
    // Strip injected env vars from every app this bucket is linked to.
    await _removeAllLinksForBucket(id);

    if (bucket.status == 'pending' || bucket.status == 'failed') {
      // Never provisioned on the server — drop the row directly.
      await Query<StorageBucket>(StorageBucketTable.metadata)
          .where(StorageBucketTable.id.eq(id))
          .delete()
          .run(_db.context());
      return;
    }
    await _patchBucket(id, {'status': 'deleted'});
    await _enqueue('delete_bucket', {
      'providerId': bucket.providerId,
      'bucketId': id,
    });
  }

  /// Connection details for a bucket (used by serializers + env injection).
  Map<String, Object?> connectionInfo(
      StorageProvider provider, StorageBucket bucket) {
    return {
      'endpoint': provider.endpoint,
      'region': provider.region ?? 'us-east-1',
      'bucket': bucket.bucketName,
      'accessKey': bucket.accessKey,
      'secretKey': bucket.plainSecretKey,
      'publicUrl': provider.publicUrl,
      'forcePathStyle': provider.forcePathStyle ?? true,
    };
  }

  // ── App links (credential auto-injection) ─────────────────────────────────────

  Future<List<AppStorageLink>> listAppLinks(User actor, int appId) async {
    final appsSvc = AppsService()..attach(ctx);
    final app = await appsSvc.findForUser(actor, appId);
    return Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .where(AppStorageLinkTable.appId.eq(app.id!))
        .orderBy(AppStorageLinkTable.createdAt, desc: true)
        .all(_db.context());
  }

  /// Link a bucket to an app and inject `<prefix>_*` env vars (live on the next
  /// deploy). Developer role on the app is required.
  Future<AppStorageLink> linkToApp(
    User actor,
    int appId,
    int bucketId, {
    String envPrefix = 'S3',
  }) async {
    final appsSvc = AppsService()..attach(ctx);
    final app = await appsSvc.requireAppRole(actor, appId, TeamRole.developer);
    final bucket = await findBucket(bucketId);
    final provider = await findProvider(bucket.providerId);

    final prefix = _sanitizePrefix(envPrefix);

    final existing = await Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .where(AppStorageLinkTable.appId.eq(app.id!))
        .where(AppStorageLinkTable.bucketId.eq(bucketId))
        .first(_db.context());
    if (existing != null) {
      throw Conflict('This bucket is already linked to the app.',
          code: 'bucket_already_linked');
    }

    final now = DateTime.now().toUtc();
    final link = await Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .insert(<String, Object?>{
      'appId': app.id,
      'bucketId': bucketId,
      'envPrefix': prefix,
      'createdAt': now.toIso8601String(),
    }).one(_db.context());

    await _injectEnv(app.id!, prefix, provider, bucket);
    return link;
  }

  Future<void> unlinkFromApp(User actor, int appId, int linkId) async {
    final appsSvc = AppsService()..attach(ctx);
    final app = await appsSvc.requireAppRole(actor, appId, TeamRole.developer);
    final link = await Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .where(AppStorageLinkTable.id.eq(linkId))
        .where(AppStorageLinkTable.appId.eq(app.id!))
        .first(_db.context());
    if (link == null) throw NotFound('Storage link #$linkId not found.');
    await _removeEnv(app.id!, link.envPrefix ?? 'S3');
    await Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .where(AppStorageLinkTable.id.eq(linkId))
        .delete()
        .run(_db.context());
  }

  // ── Env injection helpers ─────────────────────────────────────────────────────

  /// The env var names injected for a given [prefix].
  static List<String> envVarNames(String prefix) => [
        '${prefix}_ENDPOINT',
        '${prefix}_REGION',
        '${prefix}_BUCKET',
        '${prefix}_ACCESS_KEY',
        '${prefix}_SECRET_KEY',
        '${prefix}_PUBLIC_URL',
        '${prefix}_FORCE_PATH_STYLE',
      ];

  Future<void> _injectEnv(
    int appId,
    String prefix,
    StorageProvider provider,
    StorageBucket bucket,
  ) async {
    final values = <String, ({String value, bool secret})>{
      '${prefix}_ENDPOINT': (value: provider.endpoint, secret: false),
      '${prefix}_REGION': (value: provider.region ?? 'us-east-1', secret: false),
      '${prefix}_BUCKET': (value: bucket.bucketName, secret: false),
      '${prefix}_ACCESS_KEY': (value: bucket.accessKey, secret: true),
      '${prefix}_SECRET_KEY': (value: bucket.plainSecretKey, secret: true),
      if (provider.publicUrl != null && provider.publicUrl!.isNotEmpty)
        '${prefix}_PUBLIC_URL': (value: provider.publicUrl!, secret: false),
      '${prefix}_FORCE_PATH_STYLE': (
        value: (provider.forcePathStyle ?? true).toString(),
        secret: false
      ),
    };
    final now = DateTime.now().toUtc().toIso8601String();
    for (final entry in values.entries) {
      final existing = await Query<EnvVar>(EnvVarTable.metadata)
          .where(EnvVarTable.appId.eq(appId))
          .where(EnvVarTable.name.eq(entry.key))
          .first(_db.context());
      if (existing == null) {
        await Query<EnvVar>(EnvVarTable.metadata).insert(<String, Object?>{
          'appId': appId,
          'name': entry.key,
          'value': SecretBox.instance
              .seal(entry.value.value, SecretBox.envVarValue),
          'isSecret': entry.value.secret,
          'updatedAt': now,
        }).run(_db.context());
      } else {
        await Query<EnvVar>(EnvVarTable.metadata)
            .where(EnvVarTable.id.eq(existing.id!))
            .update(<String, Object?>{
          'value': SecretBox.instance
              .seal(entry.value.value, SecretBox.envVarValue),
          'isSecret': entry.value.secret,
          'updatedAt': now,
        }).run(_db.context());
      }
    }
    // If the provider has no public URL, make sure a previously-injected
    // `<prefix>_PUBLIC_URL` doesn't linger after it was cleared.
    if (provider.publicUrl == null || provider.publicUrl!.isEmpty) {
      await Query<EnvVar>(EnvVarTable.metadata)
          .where(EnvVarTable.appId.eq(appId))
          .where(EnvVarTable.name.eq('${prefix}_PUBLIC_URL'))
          .delete()
          .run(_db.context());
    }
  }

  Future<void> _removeEnv(int appId, String prefix) async {
    for (final name in envVarNames(prefix)) {
      await Query<EnvVar>(EnvVarTable.metadata)
          .where(EnvVarTable.appId.eq(appId))
          .where(EnvVarTable.name.eq(name))
          .delete()
          .run(_db.context());
    }
  }

  /// Remove every app link for a bucket and strip the injected env vars. Used
  /// when a bucket or its provider is deleted.
  Future<void> _removeAllLinksForBucket(int bucketId) async {
    final links = await Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .where(AppStorageLinkTable.bucketId.eq(bucketId))
        .all(_db.context());
    for (final link in links) {
      await _removeEnv(link.appId, link.envPrefix ?? 'S3');
    }
    await Query<AppStorageLink>(AppStorageLinkTable.metadata)
        .where(AppStorageLinkTable.bucketId.eq(bucketId))
        .delete()
        .run(_db.context());
  }

  // ── Validation + helpers ──────────────────────────────────────────────────────

  void _validateBucketName(String name) {
    // S3 bucket naming: 3–63 chars, lowercase letters, digits, hyphens; must
    // start/end alphanumeric; no consecutive dots (we disallow dots entirely
    // for path-style + TLS simplicity).
    final re = RegExp(r'^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$');
    if (!re.hasMatch(name)) {
      throw HttpException(
          422,
          'Invalid bucket name "$name". Use 3–63 lowercase letters, digits and '
          'hyphens, starting and ending alphanumerically.');
    }
  }

  String _sanitizePrefix(String? raw) {
    final p = (raw ?? 'S3').trim().toUpperCase();
    final re = RegExp(r'^[A-Z][A-Z0-9_]{0,30}$');
    if (!re.hasMatch(p)) {
      throw HttpException(
          422,
          'Invalid env prefix "$raw". Use letters, digits and underscores, '
          'starting with a letter.');
    }
    return p;
  }

  Future<void> _patchProvider(int id, Map<String, Object?> data) =>
      Query<StorageProvider>(StorageProviderTable.metadata)
          .where(StorageProviderTable.id.eq(id))
          .update(data)
          .run(_db.context());

  Future<void> _patchBucket(int id, Map<String, Object?> data) =>
      Query<StorageBucket>(StorageBucketTable.metadata)
          .where(StorageBucketTable.id.eq(id))
          .update(data)
          .run(_db.context());

  Future<void> _enqueue(String action, Map<String, Object?> payload) =>
      RedisClient.instance.enqueueJob(
        'gisila:queue:storage',
        jsonEncode({'action': action, ...payload}),
      );
}

// S3-style credential generators. Access keys are 20 uppercase-alnum chars,
// secrets are 40 URL-safe alnum chars (so they embed cleanly in an MC_HOST URL
// and an .env file without escaping).
const _accessAlphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
const _secretAlphabet =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';

String _generateAccessKey() {
  final rng = Random.secure();
  return List.generate(20, (_) => _accessAlphabet[rng.nextInt(_accessAlphabet.length)])
      .join();
}

// Garage only imports keys in its own format: `GK` + 12 random bytes in hex,
// and a 32-byte hex secret.
String _garageKeyId() => 'GK${_hex(12)}';
String _garageSecret() => _hex(32);

String _hex(int bytes) {
  final rng = Random.secure();
  return [
    for (var i = 0; i < bytes; i++)
      rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

String _generateSecret() {
  final rng = Random.secure();
  return List.generate(40, (_) => _secretAlphabet[rng.nextInt(_secretAlphabet.length)])
      .join();
}
