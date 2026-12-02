import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:args/args.dart';
import 'package:gisila_agent/databases/mongodb.dart';
import 'package:gisila_agent/firewall/firewall.dart';
import 'package:gisila_agent/generators/nginx_vhost.dart';
import 'package:gisila_agent/generators/supervisor_conf.dart'
    show supervisorLogDir;
import 'package:gisila_agent/runtime/applier.dart';
import 'package:gisila_agent/runtime/build_cache.dart';
import 'package:gisila_agent/runtime/builders.dart';
import 'package:gisila_agent/runtime/deploy_mode.dart';
import 'package:gisila_agent/runtime/exec_resolver.dart';
import 'package:gisila_agent/runtime/node_framework.dart';
import 'package:gisila_agent/runtime/provision.dart';
import 'package:gisila_agent/runtime/priv.dart';
import 'package:gisila_agent/runtime/runtime_plugin.dart';
import 'package:gisila_agent/runtime/runtime_registry.dart';
import 'package:gisila_agent/runtime/validators.dart';
import 'package:gisila_agent/version.dart';
import 'package:gisila_agent/services/handler.dart';
import 'package:gisila_agent/storage/s3_client.dart';

/// gisila-agent — the privileged host-side CLI invoked by the worker.
Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    _usage();
    exitCode = 64;
    return;
  }

  final command = args.first;
  final rest = args.sublist(1);

  try {
    switch (command) {
      case 'provision':
        await _provision(rest);
        break;
      case 'build':
        await _build(rest);
        break;
      case 'runtime':
        await _runtime(rest);
        return; // _runtime prints its own JSON line.
      case 'apply-unit':
        await _applyUnit(rest);
        break;
      case 'apply-vhost':
        await _applyVhost(rest);
        break;
      case 'activate-release':
        await _activateRelease(rest);
        break;
      case 'version':
        // Read by the panel's /system/info (unprivileged, no sudo needed).
        stdout.writeln(jsonEncode({
          'version': gisilaVersion,
          'commit': gisilaCommit,
          'builtAt': gisilaBuiltAt,
        }));
        return;
      case 'expose-port':
        await _exposePort(rest, allow: true);
        break;
      case 'unexpose-port':
        await _exposePort(rest, allow: false);
        break;
      case 'issue-cert':
        await _issueCert(rest);
        break;
      case 'start':
      case 'stop':
      case 'restart':
        await _lifecycle(command, rest);
        break;
      case 'app-health':
        await _appHealth(rest);
        return; // _appHealth prints its own JSON line.
      case 'uninstall':
        await _uninstall(rest);
        break;
      case 'logs':
        await _logs(rest);
        return; // _logs streams and exits on its own.
      case 'stat':
        await _stat(rest);
        return; // _stat prints a single JSON line and exits.
      case 'exec':
        await _exec(rest);
        return; // _exec streams output and sets exitCode itself.
      case 'service':
        await _service(rest);
        break;
      case 'mail':
        await _mail(rest);
        break;
      case 'postgres':
        await _postgres(rest);
        break;
      case 'mongo':
        await runMongo(rest);
        break;
      case 'firewall':
        await runFirewall(rest);
        return; // runFirewall prints its own JSON line.
      case 'storage':
        await _storage(rest);
        break;
      case 'python':
        await _pythonCmd(rest);
        break;
      default:
        _usage();
        exitCode = 64;
        return;
    }
    _ok({'command': command});
  } catch (e, st) {
    stderr.writeln(e);
    stderr.writeln(st);
    _err({'command': command, 'error': e.toString()});
    exitCode = 1;
  }
}

/// The only value `build` ever writes to `$workDir/.pnpm-bin`; see _applyUnit.
final _pnpmBinDirRe = RegExp(r'^/opt/pnpm-versions/[0-9][0-9A-Za-z.\-]*/bin$');

ArgResults _parse(List<String> args, void Function(ArgParser) build) {
  final parser = ArgParser();
  build(parser);
  return parser.parse(args);
}

Future<void> _provision(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('app-id', mandatory: true);
    p.addOption('user', mandatory: true);
    p.addOption('work-dir', mandatory: true);
    // Optional: static apps have no port. Validate only when supplied.
    p.addOption('port');
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final workDir = AgentValidators.requireWorkDir(r['work-dir'] as String?);
  final portRaw = r['port'] as String?;
  if (portRaw != null && portRaw.isNotEmpty) {
    AgentValidators.requirePort(portRaw);
  }
  await Provisioner.ensureLinuxUser(user);
  await Provisioner.ensureWorkDir(workDir, user);
  // Placeholder env file so each unit's EnvironmentFile= never dangles; the
  // real vars are written by apply-unit once they're known. Only create it when
  // absent — never clobber a populated .env from a prior deploy, otherwise a
  // redeploy (or a build that fails before apply-unit) would leave the app with
  // an empty env and break console management commands that source it.
  await Provisioner.ensureEnvFile(workDir, user, const {}, onlyIfMissing: true);
}

/// Open (`expose-port`) or close (`unexpose-port`) a `tcp`-exposed app's
/// internal port on the host firewall.
///
/// This is the app equivalent of the `postgres expose`/`unexpose` firewall
/// step (see `_ufwAllow`/`_ufwDeny` below) but skips all the TLS/nginx
/// machinery those carry — a raw TCP app has no HTTP semantics to reverse
/// proxy, so there is nothing else to reconcile here. No-op when `ufw` isn't
/// installed (same as the Postgres/Mongo paths), and idempotent either way.
Future<void> _exposePort(List<String> args, {required bool allow}) async {
  final r = _parse(args, (p) {
    p.addOption('port', mandatory: true);
  });
  final port = AgentValidators.requirePort(r['port'] as String?);
  if (allow) {
    await Priv.ufwAllow(port);
  } else {
    await Priv.ufwDeny(port);
  }
}

Future<void> _build(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('app-id', mandatory: true);
    p.addOption('user', mandatory: true);
    p.addOption('work-dir', mandatory: true);
    p.addOption('runtime', mandatory: true);
    p.addOption('source-type', mandatory: true);
    p.addOption('git-url');
    p.addOption('git-branch');
    // Monorepo support: build/run from a subdirectory of the cloned repo.
    p.addOption('source-subdir');
    p.addOption('build-command');
    p.addOption('artifact-path');
    // SSH deploy key path (optional — for private git repos).
    p.addOption('deploy-key-path');
    // Python / Celery
    p.addOption('python-version');
    p.addOption('wsgi-app');
    // Runtime version pins (one per runtime)
    p.addOption('node-version');
    p.addOption('dart-version');
    p.addOption('go-version');
    p.addOption('rust-version');
    p.addOption('bun-version');
    // Fallback version flag for runtimes without their own named flag above.
    p.addOption('version');
    // build_execute | direct_run | static_publish — forwarded to the plugin
    // so it can branch when its Application supports more than one mode.
    p.addOption('deploy-mode');
    // App env vars (JSON object) so build-time Django commands — migrate,
    // collectstatic — run against the same DB/config as the runtime unit.
    p.addOption('env-json');
    // Force a clean rebuild: bypass the dependency/build cache, wipe preserved
    // artifacts, and reinstall everything from scratch.
    p.addFlag('no-cache', defaultsTo: false);
    // Names the directory this build is published to (`releases/<id>`). The
    // panel passes the deployment id; falls back to a timestamp when absent so
    // a hand-run agent still produces a valid release.
    p.addOption('release-id');
    // Comma-separated release ids the panel can still roll back to; every
    // other published release is pruned. Absent → keep the newest few.
    p.addOption('keep-release-ids');
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final workDir = AgentValidators.requireWorkDir(r['work-dir'] as String?);
  Applier.requirePlainAppTree(workDir);
  final runtime = AgentValidators.requireRuntime(r['runtime'] as String?);
  final sourceType =
      AgentValidators.requireSourceType(r['source-type'] as String?);
  final buildCommand =
      AgentValidators.optionalCommand(r['build-command'] as String?);
  final sourceSubdir =
      AgentValidators.optionalSourceSubdir(r['source-subdir'] as String?);
  final noCache = r['no-cache'] as bool? ?? false;
  final releaseId =
      AgentValidators.optionalReleaseId(r['release-id'] as String?);
  final keepIds =
      AgentValidators.optionalReleaseIds(r['keep-release-ids'] as String?);
  // Drop every cache marker up front so a force-rebuild starts from a clean
  // slate and re-records fresh fingerprints as each step reinstalls.
  if (noCache) await BuildCache.clear(workDir);
  // Decode app env vars (if supplied) into a String→String map for build-time
  // Django management commands.
  Map<String, String>? appEnv;
  final envJson = r['env-json'] as String?;
  if (envJson != null && envJson.isNotEmpty) {
    final decoded = jsonDecode(envJson) as Map<String, dynamic>;
    appEnv = {for (final e in decoded.entries) e.key: '${e.value}'};
    // Write the real env to <workDir>/.env up front, before the (potentially
    // failing) build runs. apply-unit rewrites the same file on success, but
    // writing it here means console / management commands see the configured
    // env even while the build is in progress or after a build that fails
    // before apply-unit — instead of sourcing the empty provisioning
    // placeholder.
    await Provisioner.ensureEnvFile(workDir, user, appEnv);
  }

  String? commit;
  switch (sourceType) {
    case 'binary':
      final artifact = AgentValidators.requireArtifactPath(
          r['artifact-path'] as String?,
          appId: '${r['app-id']}',
          sourceType: sourceType);
      await Builders.binaryArtifact(
          workDir: workDir, user: user, artifactPath: artifact);
      // No source tree, but the installed executable is still worth keeping
      // per deployment so a rollback can put it back.
      final published = await Builders.publishRelease(
        workDir: workDir,
        user: user,
        releaseId: releaseId,
        keepIds: keepIds,
        sourceless: true,
      );
      _printBuildResult(release: published.split('/').last);
      return;
    case 'git':
      final url = AgentValidators.requireGitUrl(r['git-url'] as String?);
      commit = await Builders.fromGit(
        workDir: workDir,
        user: user,
        url: url,
        branch: AgentValidators.optionalGitRef(r['git-branch'] as String?),
        deployKeyPath: r['deploy-key-path'] as String?,
        noCache: noCache,
      );
      break;
    case 'zip':
      final artifact = AgentValidators.requireArtifactPath(
          r['artifact-path'] as String?,
          appId: '${r['app-id']}',
          sourceType: sourceType);
      await Builders.fromZip(
          workDir: workDir, user: user, zipPath: artifact, noCache: noCache);
      break;
  }

  // Runtime-specific version pin: each plugin owns exactly one of these CLI
  // flags today (python/celery share --python-version). Falls back to
  // --version for any future plugin that doesn't need a runtime-specific
  // flag name of its own.
  final ownFlag = const <String, String>{
    'dart': 'dart-version',
    'go': 'go-version',
    'rust': 'rust-version',
    'node': 'node-version',
    // Static sites with a Node build (Vite/Next export/…) use the same pin.
    'static': 'node-version',
    'bun': 'bun-version',
    'python': 'python-version',
    'celery': 'python-version',
  }[runtime];
  final versionFlag =
      ownFlag != null && r[ownFlag] != null ? ownFlag : 'version';
  final version =
      AgentValidators.optionalVersion(versionFlag, r[versionFlag] as String?);

  await RuntimeRegistry.get(runtime).build(RuntimeBuildContext(
    workDir: workDir,
    user: user,
    buildCommand: buildCommand,
    version: version,
    appEnv: appEnv,
    noCache: noCache,
    sourceSubdir: sourceSubdir,
    deployMode: DeployMode.tryParse(r['deploy-mode'] as String?),
  ));

  // Only now that the build has fully succeeded does the new code become the
  // code the app runs. Until this line the live service is still reading the
  // previous release, untouched — which is the whole point: a build that fails
  // (or is still halfway through installing dependencies) can no longer take a
  // running app down with it.
  //
  // Static sites are excluded because they already have this: their published
  // output goes to `releases/web/<id>` behind the `current/web` symlink, and
  // nginx serves that rather than a source tree.
  String? release;
  if (runtime != 'static') {
    final published = await Builders.publishRelease(
      workDir: workDir,
      user: user,
      releaseId: releaseId,
      keepIds: keepIds,
    );
    release = published.split('/').last;
  }
  _printBuildResult(release: release, commit: commit);
}

/// The line the worker reads back after a build: which release directory it
/// published (it can differ from `--release-id` on a retry) and which commit
/// it built, so both are recorded on the deployment.
void _printBuildResult({String? release, String? commit}) {
  stdout.writeln(jsonEncode({
    'buildResult': true,
    if (release != null) 'release': release,
    if (commit != null) 'commit': commit,
  }));
}

/// `gisila-agent activate-release --work-dir <d> --user <u> --runtime <r>
///  --release-id <id>`
///
/// Rollback: make a release published by an earlier deploy the live one again
/// — code, built artifacts, executable, toolchain and venv as that deploy left
/// them. Nothing is fetched or built. For a service runtime the worker then
/// runs `apply-unit` with that deploy's recorded env/settings and restarts; a
/// static site is live as soon as `current/web` is repointed.
Future<void> _activateRelease(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('work-dir', mandatory: true);
    p.addOption('user', mandatory: true);
    p.addOption('runtime', mandatory: true);
    p.addOption('release-id', mandatory: true);
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final workDir = AgentValidators.requireWorkDir(r['work-dir'] as String?);
  Applier.requirePlainAppTree(workDir);
  final runtime = AgentValidators.requireRuntime(r['runtime'] as String?);
  final releaseId =
      AgentValidators.requireReleaseId(r['release-id'] as String?);
  if (runtime == 'static') {
    await Applier().activateStaticRelease(
        workDir: workDir, releaseId: releaseId, user: user);
    return;
  }
  await Builders.activateRelease(
      workDir: workDir, user: user, releaseId: releaseId);
}

/// `gisila-agent runtime install|remove|status --key <k> [--version <v>]`
///
/// Promotes toolchain provisioning from something that happens lazily on an
/// app's first deploy into an explicit, admin-triggered step — the host-side
/// half of "Application Management" (install/update/remove independently of
/// the panel itself).
Future<void> _runtime(List<String> args) async {
  if (args.isEmpty) {
    throw ArgumentError('Usage: gisila-agent runtime <install|remove|status>');
  }
  final action = args.first;
  final r = _parse(args.sublist(1), (p) {
    p.addOption('key', mandatory: true);
    p.addOption('version');
  });
  final key = r['key'] as String?;
  if (key == null || !RuntimeRegistry.has(key)) {
    throw ArgumentError('Unknown --key: $key');
  }
  final plugin = RuntimeRegistry.get(key);
  final version =
      AgentValidators.optionalVersion('version', r['version'] as String?);

  switch (action) {
    case 'install':
      await plugin.installToolchain(version: version);
      break;
    case 'remove':
      await plugin.removeToolchain(version: version);
      break;
    case 'status':
      final versions = await plugin.installedVersions();
      _ok({
        'key': key,
        'versioned': plugin.versioned,
        'versions': versions,
        // Unversioned runtimes have nothing to enumerate, so presence on the
        // host is the only thing status can honestly report for them.
        'installed': plugin.versioned ? versions.isNotEmpty : true,
      });
      return;
    case 'health':
      // Unlike `status` (directory listing only), this actually invokes each
      // version's binary — flags a broken toolchain (partial download,
      // wrong-arch binary) that's still present on disk but doesn't work.
      // Read-only; no repair counterpart — broken runtimes are surfaced for a
      // superuser to manually reinstall.
      final targets = !plugin.versioned
          ? const <String>[]
          : (version != null && version.isNotEmpty)
              ? [version]
              : await plugin.installedVersions();
      final results = <Map<String, Object?>>[];
      for (final v in targets) {
        results.add({'version': v, 'healthy': await Builders.versionHealthy(key, v)});
      }
      _ok({
        'key': key,
        'versioned': plugin.versioned,
        'healthy': plugin.versioned
            ? (results.isNotEmpty && results.every((r) => r['healthy'] == true))
            : true,
        'versions': results,
      });
      return;
    default:
      throw ArgumentError('Unknown runtime action: $action');
  }

  _ok({
    'command': 'runtime',
    'action': action,
    'key': key,
    if (version != null && version.isNotEmpty) 'version': version,
  });
}

Future<void> _applyUnit(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('app-id', mandatory: true);
    p.addOption('user', mandatory: true);
    p.addOption('work-dir', mandatory: true);
    // Optional: static apps need no port (resolved below for service runtimes).
    p.addOption('port');
    p.addOption('runtime', defaultsTo: 'binary');
    p.addOption('start-command');
    // Monorepo support: the built project lives in a subdirectory of the
    // cloned repo instead of its root.
    p.addOption('source-subdir');
    p.addOption('memory-mb', defaultsTo: '256');
    p.addOption('cpu-quota', defaultsTo: '50');
    p.addOption('tasks-max', defaultsTo: '100');
    p.addOption('env-json', defaultsTo: '{}');
    // Python-specific
    p.addOption('python-mode', defaultsTo: 'wsgi');
    p.addOption('wsgi-app');
    p.addOption('workers', defaultsTo: '4');
    p.addOption('gunicorn-threads');
    p.addOption('gunicorn-timeout');
    p.addOption('gunicorn-bind');
    p.addOption('gunicorn-extra-args');
    // Celery-specific
    p.addOption('celery-app');
    p.addOption('celery-worker-count', defaultsTo: '2');
    p.addOption('celery-concurrency', defaultsTo: '4');
    p.addOption('celery-queues');
    p.addOption('celery-extra-args');
    p.addFlag('celery-beat', defaultsTo: false);
    // Node.js / Bun runtime bin dir for PATH injection
    p.addOption('runtime-bin-dir');
    // web (default) | tcp | internal | process — see App.exposeMode.
    // tcp/internal apps bind their port and terminate every client socket
    // themselves (no nginx multiplexing in front), so they get a much higher
    // fd ceiling than a proxied web app. A process app has no port at all: it
    // is a long-running command (bot, consumer, scheduler) and nothing else.
    p.addOption('expose-mode', defaultsTo: 'web');
  });
  // Every option below can end up inside a generated unit or conf file, so none
  // may carry a control character. env-json is exempt: JSON escapes them, and
  // its names are checked after decoding.
  for (final option in r.options) {
    if (option == 'env-json') continue;
    final value = r[option];
    if (value is String) AgentValidators.rejectControlChars(option, value);
  }
  final appId = int.parse(r['app-id'] as String);
  final user = AgentValidators.requireUser(r['user'] as String?);
  final workDir = AgentValidators.requireWorkDir(r['work-dir'] as String?);
  final runtime = r['runtime'] as String;
  final exposeMode = r['expose-mode'] as String; // web|tcp|internal|process
  final directSocket = exposeMode == 'tcp' || exposeMode == 'internal';
  final isProcess = exposeMode == 'process';

  // ── Static: no process unit, no port needed ──────────────────────────────
  if (runtime == 'static') {
    stdout.writeln('[agent] static runtime — no process unit required.');
    return;
  }

  // Every remaining service runtime listens on a port — except a background
  // process, which by definition does not.
  final int? port =
      isProcess ? null : AgentValidators.requirePort(r['port'] as String?);

  final envJson = r['env-json'] as String;
  final envVars = AgentValidators.requireEnvVars(
      (jsonDecode(envJson) as Map<String, dynamic>)
          .map((k, v) => MapEntry(k, (v as String?) ?? '')));

  // Write the app's env vars to <workDir>/.env, which every unit below
  // references via EnvironmentFile=. This is the single source of the runtime
  // env (the units no longer inline per-var Environment= lines) and lets a
  // developer `set -a; source .env` before running management commands so they
  // hit the configured database instead of Django's sqlite fallback.
  await Provisioner.ensureEnvFile(workDir, user, envVars);

  // ── Celery: creates a target + worker/beat/flower services ────────────────
  if (runtime == 'celery') {
    if (port == null) {
      throw ArgumentError('Celery apps need a port for Flower.');
    }
    final celeryApp = r['celery-app'] as String?;
    if (celeryApp == null || celeryApp.isEmpty) {
      throw ArgumentError('--celery-app is required for runtime=celery');
    }
    final workerCount = int.tryParse(r['celery-worker-count'] as String) ?? 2;
    final concurrency = int.tryParse(r['celery-concurrency'] as String) ?? 4;
    await Applier().applyCeleryUnits(
      appId: appId,
      linuxUser: user,
      workDir: workDir,
      port: port,
      params: CeleryUnitParams(
        celeryApp: celeryApp,
        workerCount: workerCount.clamp(1, 32),
        concurrency: concurrency.clamp(1, 64),
        queues: r['celery-queues'] as String?,
        extraArgs: r['celery-extra-args'] as String?,
        beatEnabled: r['celery-beat'] as bool,
        memoryMb: AgentValidators.requireMemoryMb(r['memory-mb'] as String?),
        cpuQuotaPercent:
            AgentValidators.requireCpuQuota(r['cpu-quota'] as String?),
        // The units must start where the build ran migrate/collectstatic, or
        // `celery -A <app>` cannot import a project kept in a subdirectory.
        sourceSubdir: AgentValidators.optionalSourceSubdir(
            r['source-subdir'] as String?),
      ),
      envVars: envVars,
    );
    return;
  }

  // ── Standard runtimes ─────────────────────────────────────────────────────
  final isPython = runtime == 'python';
  final isJit = runtime == 'node' || runtime == 'bun';

  // Monorepo support: the project actually being run may live in a
  // subdirectory of the cloned repo rather than its root.
  final sourceSubdir =
      AgentValidators.optionalSourceSubdir(r['source-subdir'] as String?);
  // The *published* release, not the staging tree the next build will rewrite.
  // Everything below bakes this path into a systemd unit that has to stay valid
  // long after this deploy, so it must be the stable `current/src` symlink.
  final src = Builders.resolveRunSrc(workDir, sourceSubdir);

  // Node/Bun apps run from the build source tree (where package.json /
  // node_modules live). [unitWorkingDir] overrides that when a framework ships a
  // self-contained output (Next standalone). [unitWritableSource] grants the
  // tree write access so server frameworks can write their runtime caches.
  // Python (gunicorn) also runs with its cwd set explicitly here so a
  // configured source subdirectory (not just the repo root) is honoured. Rust
  // likewise: cargo leaves its binary under the source tree's target/release
  // and nothing is installed to current/, so that is the only cwd from which
  // the app's own paths mean anything. Node/Bun get [src] too so an explicit
  // start command runs inside the configured subdirectory — the Applier's
  // fallback is the repo root and knows nothing of the subdir.
  String? unitWorkingDir =
      (isPython || isJit || runtime == 'rust') ? src : null;
  var unitWritableSource = false;

  String startCommand;
  if (r['start-command'] != null && (r['start-command'] as String).isNotEmpty) {
    startCommand =
        AgentValidators.optionalCommand(r['start-command'] as String)!;
    // An explicit command still needs the corrected cwd + writable source for
    // Node/Bun — historically these ran from $workDir/current, which holds no
    // package.json, so `npm start` crashed with ENOENT.
    if (isJit) unitWritableSource = true;
  } else if (isProcess && (isPython || isJit || runtime == 'rust')) {
    // A background process has no default: every derivation below starts an
    // HTTP server on a port, and a process app has neither. Rust has no fixed
    // artifact path to fall back to either. The panel requires a start command
    // for these at creation; this catches apps changed via the API.
    throw ArgumentError(
      'No start command set for this background-process $runtime app. Set the '
      'command to run in the panel (App → Settings → Start command), e.g. '
      '"python worker.py" or "node bot.js".',
    );
  } else if (exposeMode == 'tcp' && (isPython || isJit)) {
    // Both remaining derivations below produce an HTTP server (gunicorn for
    // python, the detected web framework for node/bun). That is the right
    // guess behind nginx, but a tcp app serves its own protocol straight to
    // clients — starting an HTTP server for it would "work" as a unit yet
    // speak the wrong thing on the wire. The panel blocks this at creation
    // (AppsService.kTcpRuntimesNeedingStartCommand); this catches apps that
    // predate that rule or were changed via the API.
    throw ArgumentError(
      'No start command set for this TCP-exposed $runtime app. The default '
      'would start an HTTP server, which a raw TCP service is not. Set an '
      'explicit start command in the panel (App → Settings → Start command).',
    );
  } else if (isPython) {
    // Auto-generate the gunicorn start command from the configurable options.
    final mode = r['python-mode'] as String; // wsgi | asgi
    final wsgiApp = r['wsgi-app'] as String? ?? 'app:application';
    final workers = r['workers'] as String;
    final threads = r['gunicorn-threads'] as String?;
    final timeoutRaw = r['gunicorn-timeout'] as String?;
    final timeout =
        (timeoutRaw != null && timeoutRaw.isNotEmpty) ? timeoutRaw : '120';
    final bindRaw = r['gunicorn-bind'] as String?;
    // Use the concrete port number directly. systemd only expands $VAR when it
    // is a complete whitespace-delimited token in ExecStart; embedded occurrences
    // like "0.0.0.0:$PORT" are passed through literally, so gunicorn would
    // receive the string "$PORT" rather than the actual port number.
    final bind =
        (bindRaw != null && bindRaw.isNotEmpty) ? bindRaw : '0.0.0.0:${port!}';
    final extraArgs = r['gunicorn-extra-args'] as String?;
    final venv = '$workDir/current/.venv';
    final logs = '$workDir/logs';

    final parts = <String>[
      '$venv/bin/gunicorn',
      '--workers',
      workers,
      if (threads != null && threads.isNotEmpty) ...['--threads', threads],
      if (mode == 'asgi') ...[
        '--worker-class',
        'uvicorn.workers.UvicornWorker',
      ],
      '--bind',
      bind,
      '--timeout',
      timeout,
      '--access-logfile',
      '$logs/access.log',
      // Gunicorn's *error* log is where startup failures live: a bad import, a
      // missing setting or any exception during app load surfaces as "Worker
      // failed to boot" plus the traceback, after which the master exits 3
      // (WORKER_BOOT_ERROR). Pointed at a file, none of that reaches journald,
      // so the operator sees only systemd's "status=3/NOTIMPLEMENTED" restart
      // loop and the panel's Logs tab — which tails the journal — stays empty.
      // Send it to stderr instead, which systemd captures.
      //
      // The access log stays on a file on purpose. It is one line per request
      // and journald rate-limits (RateLimitBurst), so routing it here would let
      // ordinary traffic suppress the very error lines this exists to surface.
      // Nginx already records per-app access logs anyway.
      '--error-logfile',
      '-',
      if (extraArgs != null && extraArgs.trim().isNotEmpty) extraArgs.trim(),
      wsgiApp,
    ];
    startCommand = parts.join(' ');
  } else if (isJit) {
    // Node / Bun with no explicit start command: detect the framework from the
    // built source tree and generate the right command + working directory.
    // Only web/tcp/internal apps get here (a process app without a start
    // command was rejected above), and those always have a port.
    final plan = NodeFramework.plan(src: src, port: port!, runtime: runtime);
    if (plan.isStaticSpa) {
      throw ArgumentError(
        'This app looks like a static ${plan.label} build (output in '
        '"${plan.staticDir}") — it has no server to run on a port. Set the '
        'app runtime to "static" (with build command e.g. "npm run build" and '
        'static root "${plan.staticDir}") instead of "$runtime".',
      );
    }
    if (plan.startCommand == null) {
      throw ArgumentError(
        'Could not determine how to start this $runtime app: no "start" script '
        'and no recognised entrypoint (server.js / index.js / app.js) in '
        '$src. Set an explicit start command in the panel.',
      );
    }
    startCommand = plan.startCommand!;
    unitWorkingDir = plan.workingDir;
    unitWritableSource = true;
    // Apply framework env defaults (e.g. HOST/HOSTNAME=0.0.0.0) without
    // clobbering anything the user configured.
    plan.extraEnv.forEach((k, v) => envVars.putIfAbsent(k, () => v));
    stdout.writeln('[agent] detected ${plan.label} → '
        '$startCommand  (cwd: ${plan.workingDir})');
  } else {
    startCommand = '$workDir/current/app';
  }

  // Pin the Django settings module in the unit. manage.py and wsgi.py/asgi.py
  // each setdefault it themselves, so this changes nothing for the stock
  // entrypoints — it matters for a custom start command that imports Django
  // directly (a TCP server reusing the app's models, a management command run
  // as the service), which would otherwise die on ImproperlyConfigured. Read
  // from the project's own setdefault, so the value is the one it already
  // expects, and overridable from the app's env file.
  final unitEnvironment = <String, String>{};
  if (isPython) {
    final settingsModule = Builders.djangoSettingsModule(src);
    if (settingsModule != null) {
      unitEnvironment['DJANGO_SETTINGS_MODULE'] = settingsModule;
    }
  }

  var runtimeBinDir = r['runtime-bin-dir'] as String?;
  final extraBinDirs = <String>[];

  // Node/Bun: the build writes current/.runtime even when the app has no
  // version pin (it picks the newest installed toolchain). systemd will not
  // find `node`/`npm`/`bun` on its own PATH — they live under /opt/fnm or
  // /opt/bun-versions — so default the search path from that symlink when the
  // worker did not pass --runtime-bin-dir.
  if (runtime == 'node') {
    final nodeBin = '$workDir/current/.runtime/bin';
    if ((runtimeBinDir == null || runtimeBinDir.isEmpty) &&
        Directory(nodeBin).existsSync()) {
      runtimeBinDir = nodeBin;
    }
    // Prepend the build-resolved pnpm store bin dir (recorded by the `build`
    // step in $workDir/.pnpm-bin) so `pnpm start` invokes the exact pinned
    // pnpm by path — corepack never runs at runtime. Kept first so it wins
    // over any node-version bin dir and the system corepack shims in /usr/bin.
    //
    // The marker sits in the app's own workdir, which its build command and
    // Console can rewrite, so trust only the one shape `build` writes — a store
    // bin dir — and never follow a symlink (it could point at /etc/shadow,
    // whose contents would then land in a world-readable unit file).
    final marker = File('$workDir/.pnpm-bin');
    if (marker.existsSync() &&
        !FileSystemEntity.isLinkSync(marker.path) &&
        FileSystemEntity.isFileSync(marker.path)) {
      final pnpmBinDir = marker.readAsStringSync().trim();
      if (_pnpmBinDirRe.hasMatch(pnpmBinDir)) {
        extraBinDirs.add(pnpmBinDir);
        runtimeBinDir = (runtimeBinDir != null && runtimeBinDir.isNotEmpty)
            ? '$pnpmBinDir:$runtimeBinDir'
            : pnpmBinDir;
      }
    }
  } else if (runtime == 'bun') {
    if ((runtimeBinDir == null || runtimeBinDir.isEmpty) &&
        File('$workDir/current/.runtime').existsSync()) {
      runtimeBinDir = '$workDir/current';
    }
  }

  await Applier().applyUnit(
    appId: appId,
    linuxUser: user,
    workDir: workDir,
    startCommand: startCommand,
    port: port,
    memoryMb: AgentValidators.requireMemoryMb(r['memory-mb'] as String?),
    cpuQuotaPercent: AgentValidators.requireCpuQuota(r['cpu-quota'] as String?),
    tasksMax: AgentValidators.requireTasksMax(r['tasks-max'] as String?),
    isPython: isPython,
    isJit: isJit,
    runtimeBinDir: (runtimeBinDir != null && runtimeBinDir.isNotEmpty)
        ? runtimeBinDir
        : null,
    execResolver: ExecResolver.forRuntime(
      runtime,
      workDir: workDir,
      src: src,
      extraBinDirs: extraBinDirs,
    ),
    workingDir: unitWorkingDir,
    writableSource: unitWritableSource,
    envVars: envVars,
    unitEnvironment: unitEnvironment,
    directSocket: directSocket,
  );
}

Future<void> _applyVhost(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('app-id', mandatory: true);
    // Optional: a static vhost serves files directly and proxies no port.
    p.addOption('port');
    p.addMultiOption('hostname');
    // Static-specific
    p.addOption('runtime', defaultsTo: '');
    p.addOption('work-dir');     // app work dir; nginx serves <work-dir>/current/web
    p.addOption('user');         // app's Linux user (owns the published release)
    p.addOption('publish-from'); // build output to publish into a new release + swap
    p.addOption('release-id');   // release dir name (defaults to a timestamp)
    p.addOption('keep-release-ids'); // releases to retain when pruning
    p.addOption('static-dir');   // deprecated: superseded by --work-dir/--publish-from
    p.addFlag('static-spa', defaultsTo: false);
    // Reverse-proxy apps (e.g. Django) may additionally serve collected static
    // and uploaded media straight from disk at /static/ and /media/.
    p.addOption('static-root'); // absolute path to collected static files
    p.addOption('media-root');  // absolute path to uploaded media files
    // Model A: emit an internal /_protected/ location for X-Accel-Redirect, and
    // set the per-app client_max_body_size.
    p.addFlag('protected-media', defaultsTo: false);
    p.addOption('max-upload-mb', defaultsTo: '50');
  });
  final appId = int.parse(r['app-id'] as String);
  final runtime = r['runtime'] as String;
  final hostnames = (r['hostname'] as List<String>? ?? <String>[])
      .map(AgentValidators.requireHostname)
      .toList();

  if (runtime == 'static') {
    final workDir = AgentValidators.requireWorkDir(r['work-dir'] as String?);
    await Applier().applyStaticVhost(
      appId: appId,
      workDir: workDir,
      hostnames: hostnames,
      publishFrom: r['publish-from'] as String?,
      releaseId: AgentValidators.optionalReleaseId(r['release-id'] as String?),
      keepIds:
          AgentValidators.optionalReleaseIds(r['keep-release-ids'] as String?),
      user: r['user'] as String?,
      isSpa: r['static-spa'] as bool,
    );
    return;
  }

  // Non-static vhosts reverse-proxy to the app's listening port.
  final port = AgentValidators.requirePort(r['port'] as String?);
  await Applier().applyVhost(
    appId: appId,
    port: port,
    hostnames: hostnames,
    staticRoot: r['static-root'] as String?,
    mediaRoot: r['media-root'] as String?,
    protectedMedia: r['protected-media'] as bool,
    maxUploadMb: int.tryParse(r['max-upload-mb'] as String? ?? '50') ?? 50,
  );
}

Future<void> _issueCert(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('hostname', mandatory: true);
  });
  final hostname = AgentValidators.requireHostname(r['hostname'] as String?);
  await Applier().issueCert(hostname);
}

Future<void> _lifecycle(String action, List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('user', mandatory: true);
    p.addOption('runtime', defaultsTo: '');
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final runtime = r['runtime'] as String;
  final applier = Applier();
  switch (action) {
    case 'start':
      await applier.start(user, runtime: runtime);
      break;
    case 'stop':
      await applier.stop(user, runtime: runtime);
      break;
    case 'restart':
      await applier.restart(user, runtime: runtime);
      break;
  }
}

/// `gisila-agent app-health --user app_xxx --runtime RT [--port N]
///   [--health-path /healthz] [--expose-mode web|tcp|internal]
///   [--timeout-sec N] [--settle-sec N]`
///
/// Answer "is this app actually serving?" after a restart, as one JSON line:
/// `{"ok":true,"healthy":<bool>,"detail":"…","units":[…],"logTail":[…]}`.
///
/// The app units are `Type=simple`, so systemd reports `active` the instant it
/// forks the process — before gunicorn has imported the application object,
/// before node has bound its port. `systemctl is-active` on its own would have
/// reported green for every deploy that left a crash-looping app behind, so it
/// is never the only signal here. The strongest signal an app can offer is
/// polled instead, over a bounded window, and has to hold steady for
/// `--settle-sec` before the app counts as up:
///
///   * its unit(s) stay active/running and `NRestarts` does not climb. A
///     climbing restart counter is the cheapest crash-loop signal there is, and
///     the only one that catches a process which died and was restarted in the
///     gap between two probes.
///   * something accepts a TCP connection on 127.0.0.1:<port> — readiness for
///     anything that listens, whether or not it speaks HTTP.
///   * for a `web` app with a health check path configured, an HTTP GET of that
///     path answers. This is the strongest signal available: it proves the
///     application was imported and can route a request, which a bound socket
///     does not (a prefork master binds before any worker has finished
///     importing).
///
/// Runtimes that legitimately have no listening port are never failed for the
/// absence of one; each branch below says which check applies to it.
Future<void> _appHealth(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('user', mandatory: true);
    p.addOption('runtime', defaultsTo: '');
    p.addOption('port');
    p.addOption('health-path');
    p.addOption('expose-mode', defaultsTo: 'web');
    p.addOption('timeout-sec', defaultsTo: '45');
    p.addOption('settle-sec', defaultsTo: '5');
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final runtime = (r['runtime'] as String).trim();
  final exposeMode = (r['expose-mode'] as String).trim();
  final timeout =
      Duration(seconds: int.tryParse(r['timeout-sec'] as String) ?? 45);
  final settle = Duration(seconds: int.tryParse(r['settle-sec'] as String) ?? 5);
  final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';

  // Static apps have no process of their own: nginx serves the published
  // release straight off disk, so there is no unit and no port to probe. The
  // one thing this can honestly assert is that nginx survived the reload the
  // restart step just performed.
  if (runtime == 'static') {
    final up = await _unitIsActive('nginx');
    _ok({
      'healthy': up,
      'detail': up
          ? 'Static site: nginx is running and serving the published release.'
          : 'nginx is not running, so nothing on this host is being served. '
              'Check `nginx -t` and `systemctl status nginx`.',
    });
    return;
  }

  // Celery's workers hold no socket at all, and the port the app was assigned
  // belongs to Flower rather than to the app, so a port probe would fail a
  // perfectly healthy stack. Unit state is the whole check — see [_healthUnits].
  final port = runtime == 'celery'
      ? null
      : int.tryParse((r['port'] as String?)?.trim() ?? '');

  // An HTTP GET is only meaningful against something that speaks HTTP. A
  // tcp/internal app does listen, but it may be a game server or an MQTT
  // broker, where a GET is not a health check but garbage on the wire — those
  // stop at the TCP connect above.
  final configuredPath = (r['health-path'] as String?)?.trim() ?? '';
  final healthPath = (exposeMode == 'web' && configuredPath.startsWith('/'))
      ? configuredPath
      : null;

  final units = await _healthUnits(user, runtime, isDocker: isDocker);
  if (units.isEmpty) {
    _ok({
      'healthy': false,
      'detail': 'No process-manager unit was found for $user — apply-unit '
          'should have written one earlier in this deploy.',
    });
    return;
  }

  // NRestarts as of the first reading, so what gets reported is the restarts
  // that happened during this window rather than the unit's whole history.
  final baseline = <String, int>{};
  final startedAt = DateTime.now();
  final deadline = startedAt.add(timeout);
  DateTime? healthySince;
  var problems = <String>['no reading was taken'];
  var readings = <_UnitHealth>[];

  while (true) {
    readings = [
      for (final unit in units) await _readUnitHealth(unit, isDocker: isDocker),
    ];
    problems = <String>[];
    var parked = false;

    for (final u in readings) {
      final before = baseline.putIfAbsent(u.name, () => u.restarts);
      final state = u.subState == u.activeState
          ? u.activeState
          : '${u.activeState}/${u.subState}';
      if (u.activeState == 'failed') {
        parked = true;
        problems.add('${u.name} is $state');
      } else if (!u.up) {
        problems.add('${u.name} is $state');
      } else if (u.restarts > before) {
        final n = u.restarts - before;
        problems.add('${u.name} restarted $n time${n == 1 ? '' : 's'} since the '
            'deploy restarted it (NRestarts=${u.restarts}) — it is crash-looping');
      }
    }

    if (problems.isEmpty && port != null) {
      if (!await _tcpOpen('127.0.0.1', port)) {
        problems.add('nothing is listening on 127.0.0.1:$port');
      } else if (healthPath != null) {
        final (answered, how) = await _httpProbe('127.0.0.1', port, healthPath);
        if (!answered) {
          problems.add('GET http://127.0.0.1:$port$healthPath failed ($how)');
        }
      }
    }

    final now = DateTime.now();
    if (problems.isEmpty) {
      healthySince ??= now;
      if (now.difference(healthySince) >= settle) {
        final held = <String>[
          units.length == 1
              ? '${units.first} is active'
              : 'all ${units.length} units of gisila-$user.target are active',
          if (port != null) '127.0.0.1:$port is accepting connections',
          if (healthPath != null) '$healthPath answered',
        ];
        _ok({
          'healthy': true,
          'detail': '${held.join(', ')}, and stayed that way for '
              '${settle.inSeconds}s after the restart.',
        });
        return;
      }
    } else {
      healthySince = null;
      // A unit systemd has parked in `failed` is not coming back on its own: it
      // has either exited for good or exhausted its start-rate limit. Waiting
      // out the rest of the window would only delay the bad news.
      if (parked) break;
    }

    if (!now.isBefore(deadline)) break;
    await Future<void>.delayed(const Duration(seconds: 1));
  }

  final waited = DateTime.now().difference(startedAt).inSeconds;
  _ok({
    'healthy': false,
    'detail': '${waited}s after the restart: ${problems.join('; ')}. The '
        'release is published and the unit files are written, but the service '
        'is not serving.',
    'units': [
      for (final u in readings)
        {
          'name': u.name,
          'activeState': u.activeState,
          'subState': u.subState,
          'restarts': u.restarts,
        },
    ],
    'logTail': isDocker
        ? const <String>[]
        : await _unitLogTail(
            readings.firstWhere((u) => !u.up, orElse: () => readings.first).name,
          ),
  });
}

/// The process-manager units that have to be up for [runtime] to be serving.
///
/// Celery has no single unit: apply-unit writes one service per worker plus
/// beat and flower, each bound into `gisila-<user>.target` with `PartOf=`,
/// which systemd exposes on the target as `ConsistsOf`.
Future<List<String>> _healthUnits(
  String user,
  String runtime, {
  required bool isDocker,
}) async {
  if (runtime != 'celery') {
    return [isDocker ? 'gisila-$user' : 'gisila-$user.service'];
  }
  if (isDocker) {
    final res = await Process.run('supervisorctl', ['status', 'gisila-$user:*']);
    return (res.stdout as String? ?? '')
        .split('\n')
        .map((line) => line.trim().split(RegExp(r'\s+')).first)
        .where((name) => name.startsWith('gisila-$user'))
        .toList();
  }
  final res = await Process.run('systemctl',
      ['show', 'gisila-$user.target', '--property=ConsistsOf', '--value']);
  return (res.stdout as String? ?? '')
      .trim()
      .split(RegExp(r'\s+'))
      .where((unit) => unit.isNotEmpty)
      .toList();
}

/// One reading of a single process-manager unit.
class _UnitHealth {
  const _UnitHealth({
    required this.name,
    required this.activeState,
    required this.subState,
    required this.restarts,
  });

  final String name;
  final String activeState;
  final String subState;

  /// systemd's `NRestarts`. Compared against the value read at the start of the
  /// health window rather than used absolutely — what matters is whether the
  /// unit is restarting *now*. Always 0 under supervisord, which exposes no
  /// equivalent counter, so there the unit state is the only signal.
  final int restarts;

  /// `active` alone is not enough: a `Type=simple` unit is active from the
  /// moment it forks, and one that systemd is busy restarting reads
  /// `activating/auto-restart`.
  bool get up => activeState == 'active' && subState == 'running';
}

Future<_UnitHealth> _readUnitHealth(
  String unit, {
  required bool isDocker,
}) async {
  if (isDocker) {
    // "gisila-app_x  RUNNING   pid 42, uptime 0:00:12"
    final res = await Process.run('supervisorctl', ['status', unit]);
    final fields = (res.stdout as String? ?? '').trim().split(RegExp(r'\s+'));
    final state = fields.length > 1 ? fields[1] : 'UNKNOWN';
    return _UnitHealth(
      name: unit,
      activeState: state == 'RUNNING' ? 'active' : 'inactive',
      subState: state == 'RUNNING' ? 'running' : state.toLowerCase(),
      restarts: 0,
    );
  }
  final res = await Process.run('systemctl', [
    'show',
    unit,
    '--property=ActiveState',
    '--property=SubState',
    '--property=NRestarts',
  ]);
  final map = <String, String>{};
  for (final line in (res.stdout as String? ?? '').split('\n')) {
    final i = line.indexOf('=');
    if (i > 0) map[line.substring(0, i)] = line.substring(i + 1).trim();
  }
  return _UnitHealth(
    name: unit,
    activeState: map['ActiveState'] ?? 'unknown',
    subState: map['SubState'] ?? 'unknown',
    restarts: int.tryParse(map['NRestarts'] ?? '') ?? 0,
  );
}

/// GET `http://host:port<path>` and report whether the app answered, plus a
/// short description of what came back.
///
/// Any status below 500 counts as an answer: a 404 from a mistyped health path,
/// or a 302 to a login page, still proves the application was imported and
/// routed the request. Only a 5xx — or no response at all — means it could not
/// serve. Redirects are not followed, so the verdict is always about this app.
Future<(bool, String)> _httpProbe(String host, int port, String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final request = await client
        .get(host, port, path)
        .timeout(const Duration(seconds: 5));
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 5));
    await response.drain<void>();
    return (response.statusCode < 500, 'HTTP ${response.statusCode}');
  } catch (e) {
    return (false, e.toString().split('\n').first);
  } finally {
    client.close(force: true);
  }
}

/// The tail of a unit's journal, so a failed verification tells the operator
/// *why* the app is down instead of only that it is.
Future<List<String>> _unitLogTail(String unit, {int lines = 20}) async {
  try {
    final res = await Process.run(
        'journalctl', ['-u', unit, '-n', '$lines', '--no-pager', '-o', 'cat']);
    return (res.stdout as String? ?? '')
        .split('\n')
        .map((line) => line.trimRight())
        .where((line) => line.isNotEmpty)
        .toList();
  } catch (_) {
    return const [];
  }
}

Future<void> _uninstall(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('user', mandatory: true);
    p.addOption('app-id');
    p.addOption('runtime', defaultsTo: '');
    p.addOption('work-dir');
    p.addMultiOption('hostname');
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final appId = int.tryParse((r['app-id'] as String?) ?? '');
  final runtime = r['runtime'] as String;
  final workDirRaw = (r['work-dir'] as String?)?.trim() ?? '';
  final workDir =
      workDirRaw.isEmpty ? null : AgentValidators.requireWorkDir(workDirRaw);
  final hostnames = (r['hostname'] as List<String>? ?? <String>[])
      .map(AgentValidators.requireHostname)
      .toList();
  await Applier().uninstall(
    user,
    appId,
    runtime: runtime,
    workDir: workDir,
    hostnames: hostnames,
  );
}

/// Stream an app's runtime logs to stdout (consumed by the panel WebSocket).
///
/// On a systemd host this tails `journalctl -u gisila-<user>.service`.
/// In Docker (supervisord) it tails the per-app stdout/stderr log files.
/// With `--follow` the stream stays open until the parent terminates it; we
/// then propagate SIGTERM to the child so no journalctl/tail process leaks.
Future<void> _logs(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('user', mandatory: true);
    p.addOption('work-dir');
    p.addOption('lines', defaultsTo: '200');
    p.addOption('runtime', defaultsTo: '');
    p.addFlag('follow', defaultsTo: false);
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final lines = r['lines'] as String;
  final follow = r['follow'] as bool;
  final runtime = r['runtime'] as String;
  final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';

  final String exe;
  final List<String> cmdArgs;
  if (isDocker) {
    exe = 'tail';
    cmdArgs = [
      '-n',
      lines,
      if (follow) '-F',
      '${supervisorLogDir(user)}/stdout.log',
      '${supervisorLogDir(user)}/stderr.log',
    ];
  } else if (runtime == 'celery') {
    // Celery runs as a .target with child worker/beat/flower services.
    // Use a glob so all child units are captured in one stream.
    exe = 'journalctl';
    cmdArgs = [
      '-u',
      'gisila-$user-*.service',
      '-n',
      lines,
      '--no-pager',
      '--output',
      'short-iso',
      if (follow) '-f',
    ];
  } else {
    exe = 'journalctl';
    cmdArgs = [
      '-u',
      'gisila-$user.service',
      '-n',
      lines,
      '--no-pager',
      '--output',
      'short-iso',
      if (follow) '-f',
    ];
  }

  final child = await Process.start(exe, cmdArgs);
  final outSub = child.stdout.listen(stdout.add);
  final errSub = child.stderr.listen(stderr.add);

  // Propagate termination to the child so the tail/journalctl process dies.
  final termSub = ProcessSignal.sigterm
      .watch()
      .listen((_) => child.kill(ProcessSignal.sigterm));
  final intSub = ProcessSignal.sigint
      .watch()
      .listen((_) => child.kill(ProcessSignal.sigterm));

  final code = await child.exitCode;
  await outSub.cancel();
  await errSub.cancel();
  await termSub.cancel();
  await intSub.cancel();
  await stdout.flush();
  exit(code);
}

// ── One-off command execution ────────────────────────────────────────────────

/// Run an arbitrary command as the app's Linux user, inside the app's working
/// directory. For Python apps the project virtualenv is activated first so that
/// `python`, `pip`, `manage.py`, etc. resolve against the app's interpreter.
/// For Dart apps the source tree + versioned SDK are used so
/// `dart run gisila_orm:migrate` / `dart run bin/migrate.dart` work the same
/// way they do during build.
///
/// stdout/stderr are streamed line-by-line to this process's stdout/stderr (the
/// worker forwards them to the live console). The process exit code becomes this
/// agent invocation's exit code.
Future<void> _exec(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('user', mandatory: true);
    p.addOption('work-dir', mandatory: true);
    p.addOption('runtime', defaultsTo: 'binary');
    p.addOption('source-subdir');
    p.addOption('command', mandatory: true);
    p.addOption('timeout', defaultsTo: '300'); // seconds
    // Version pins — same flags as `build`, so console commands resolve the
    // same toolchain the deploy used (`dart`, `node`, `go`, …).
    p.addOption('dart-version');
    p.addOption('go-version');
    p.addOption('node-version');
    p.addOption('bun-version');
    p.addOption('python-version');
  });
  final user = AgentValidators.requireUser(r['user'] as String?);
  final workDir = AgentValidators.requireWorkDir(r['work-dir'] as String?);
  final runtime = r['runtime'] as String;
  final sourceSubdir =
      AgentValidators.optionalSourceSubdir(r['source-subdir'] as String?);
  final command = (r['command'] as String?)?.trim() ?? '';
  if (command.isEmpty) throw ArgumentError('--command is required');
  final timeout = int.tryParse(r['timeout'] as String? ?? '300') ?? 300;

  // Celery apps share the Python venv + source-tree layout (requirements.txt,
  // manage.py, …). Without treating them as Python here, console commands like
  // `python` / `pip` fail with "command not found" because the scrubbed app-user
  // PATH has neither system python nor an activated .venv.
  final isPython = runtime == 'python' || runtime == 'celery';
  // Source trees live under the published release reached via `current/src`
  // (pubspec.yaml, package.json, manage.py, go.mod). `current/` itself only
  // holds the compiled binary for dart/go and the .venv symlink for Python —
  // running `dart run …` / `pnpm …` there fails with missing manifests. Using
  // the release rather than the staging tree also means a console session opened
  // during a deploy sees the code that is actually serving traffic.
  final isSourceTree = isPython ||
      runtime == 'node' ||
      runtime == 'bun' ||
      runtime == 'dart' ||
      runtime == 'go';
  final runDir = isSourceTree
      ? Builders.resolveRunSrc(workDir, sourceSubdir)
      : '$workDir/current';
  // The venv no longer lives in the source tree, so activate it by its stable
  // path instead of a `.venv` relative to the working directory.
  final venvActivate = '${Builders.venvLink(workDir)}/bin/activate';
  final activate =
      isPython ? '[ -f $venvActivate ] && source $venvActivate; ' : '';

  // Load the app's configured env vars (DATABASE_URL, …) so a console command
  // like `pnpm db:migrate` or `dart run bin/migrate.dart up` hits the real
  // service instead of the framework's local fallback. Sourced before the infra
  // exports below so HOME/COREPACK_* always win over anything the user set with
  // the same name.
  final loadEnv = 'set -a; [ -f "$workDir/.env" ] && . "$workDir/.env"; set +a; ';

  // The app's Linux user is created with `useradd --no-create-home`, so its
  // passwd home (/home/<user>) never exists. runuser/sudo run the command under
  // PAM, which sets HOME to that missing directory — so any tool that writes to
  // ~ aborts with `EACCES: mkdir '/home/<user>'`: corepack
  // (~/.cache/node/corepack), npm/pip caches, pnpm's global config. Point HOME —
  // and the caches derived from it — at the app's own workdir (owned by the
  // user, writable), mirroring the build environment in builders.dart so console
  // commands behave the same way the build did. corepack is also defused (strict
  // off, no auto-pin) and aimed at the provisioned $workDir/.corepack.
  final infraEnv = 'export HOME="$workDir"; '
      'export COREPACK_ENABLE_STRICT=0; '
      'export COREPACK_ENABLE_AUTO_PIN=0; '
      'export COREPACK_HOME="$workDir/.corepack"; '
      'export npm_config_cache="$workDir/.npm"; '
      'export XDG_CACHE_HOME="$workDir/.cache"; '
      'export PUB_CACHE="$workDir/.pub-cache"; '
      'export BUN_INSTALL_CACHE_DIR="$workDir/.cache/bun"; '
      'export PIP_CACHE_DIR="$workDir/.cache/pip"; '
      'export GOCACHE="$workDir/.cache/go-build"; '
      'export GOMODCACHE="$workDir/.cache/go-mod"; '
      'export CARGO_HOME="$workDir/.cargo"; ';

  // Stop pnpm from reinstalling deps before a `pnpm run <script>` (e.g.
  // `pnpm db:migrate`). pnpm 9+ runs a deps-status check before a script and,
  // because the console runs in a different environment than the build (HOME,
  // store path), it can wrongly decide node_modules is stale and kick off an
  // automatic `pnpm install`. That reinstall is both wasteful and dangerous
  // here: it re-evaluates the supply-chain policy and aborts the whole command
  // on e.g. a freshly-published lockfile entry (ERR_PNPM_MINIMUM_RELEASE_AGE_
  // VIOLATION), so a plain migrate fails for reasons unrelated to migrating.
  // Deps were already installed at build time, so skip the check entirely —
  // matching the systemd unit (see systemd_unit.dart). Keys are pnpm-specific
  // and harmlessly ignored by npm/yarn/bun; set both env prefixes (pnpm 11 reads
  // pnpm_config_*, pnpm 9/10 read npm_config_*) so it is version-agnostic.
  // CI=true mirrors the build env (builders.dart): pnpm's documented signal for
  // a non-interactive run, so any modules-purge prompt aborts cleanly instead of
  // hanging on the TTY-less exec.
  final isJit = runtime == 'node' || runtime == 'bun';
  final pnpmEnv = isJit
      ? 'export CI=true; '
          'export npm_config_verify_deps_before_run=false; '
          'export pnpm_config_verify_deps_before_run=false; '
          'export npm_config_confirm_modules_purge=false; '
          'export pnpm_config_confirm_modules_purge=false; '
      : '';

  // Put the same versioned toolchain on PATH that `build` used. Without this,
  // Dart console commands fail with `dart: command not found` (SDK lives under
  // /opt/dart-versions/<v>, never on the scrubbed app-user PATH).
  final pathPrefix = _execToolchainPathPrefix(
    runtime: runtime,
    workDir: workDir,
    dartVersion: r['dart-version'] as String?,
    goVersion: r['go-version'] as String?,
    nodeVersion: r['node-version'] as String?,
    bunVersion: r['bun-version'] as String?,
  );
  final pathEnv = pathPrefix.isEmpty
      ? ''
      : 'export PATH="$pathPrefix:\$PATH"; ';

  final script = '$loadEnv$infraEnv$pnpmEnv$pathEnv'
      'cd "$runDir" 2>/dev/null || cd "$workDir"; $activate$command';

  final invocation = _isRoot
      ? ['runuser', '-u', user, '--', 'bash', '-lc', script]
      : ['sudo', '-u', user, 'bash', '-lc', script];

  // Start from a minimal environment rather than the agent's own: whatever the
  // agent was launched with (in some setups the panel's .env — JWT_SECRET, DB
  // passwords) must never reach a tenant's shell, where `env` would print it.
  // The app's own vars come from its .env via [loadEnv] above.
  final proc = await Process.start(
    invocation.first,
    invocation.skip(1).toList(),
    environment: {
      for (final key in const ['PATH', 'LANG', 'LC_ALL', 'TERM', 'TZ'])
        if (Platform.environment[key] case final value?) key: value,
    },
    includeParentEnvironment: false,
  );

  final outSub = proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(stdout.writeln);
  final errSub = proc.stderr
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(stderr.writeln);

  var timedOut = false;
  final timer = Timer(Duration(seconds: timeout), () {
    timedOut = true;
    proc.kill(ProcessSignal.sigkill);
  });

  final code = await proc.exitCode;
  timer.cancel();
  await outSub.cancel();
  await errSub.cancel();
  if (timedOut) {
    stderr.writeln('[exec] command timed out after ${timeout}s and was killed');
  }
  await stdout.flush();
  exitCode = code;
}

/// Bin directories to prepend on PATH for console [runtime], mirroring build.
String _execToolchainPathPrefix({
  required String runtime,
  required String workDir,
  String? dartVersion,
  String? goVersion,
  String? nodeVersion,
  String? bunVersion,
}) {
  switch (runtime) {
    case 'dart':
      final bin = _dartSdkBinDir(dartVersion);
      return bin ?? '';
    case 'go':
      final v = (goVersion != null && goVersion.isNotEmpty) ? goVersion : null;
      if (v == null) return '';
      final goBin = '/opt/go-versions/$v/go/bin';
      return Directory(goBin).existsSync() ? goBin : '';
    case 'node':
      // Prefer the per-app runtime symlink written at build time.
      final linked = '$workDir/current/.runtime/bin';
      if (Directory(linked).existsSync()) return linked;
      return '';
    case 'bun':
      final linked = '$workDir/current';
      // Bun is symlinked as current/.runtime (the binary itself).
      if (File('$workDir/current/.runtime').existsSync()) {
        return linked;
      }
      return '';
    default:
      return '';
  }
}

/// Resolve `/opt/dart-versions/<v>/dart-sdk/bin` for [preferred] version, or
/// the newest installed SDK when the app has no pin.
String? _dartSdkBinDir(String? preferred) {
  const base = '/opt/dart-versions';
  if (preferred != null && preferred.isNotEmpty) {
    final bin = '$base/$preferred/dart-sdk/bin';
    if (File('$bin/dart').existsSync()) return bin;
  }
  final root = Directory(base);
  if (!root.existsSync()) return null;
  final versions = root
      .listSync()
      .whereType<Directory>()
      .map((d) => d.path.split('/').last)
      .where((v) => File('$base/$v/dart-sdk/bin/dart').existsSync())
      .toList()
    ..sort();
  if (versions.isEmpty) return null;
  return '$base/${versions.last}/dart-sdk/bin';
}

// ── Resource sampling ────────────────────────────────────────────────────────

/// Sample a running unit's resource usage and print a single JSON line:
///   {"ok":true,"memBytes":N,"rssBytes":N,"memChargeBytes":N,
///    "cpuUsageNsec":N,"tasks":N,"active":S}
///
/// On a systemd host this reads `systemctl show` (cgroup accounting — covers the
/// whole process tree, e.g. gunicorn masters + workers). In Docker (supervisord)
/// it falls back to reading `/proc/<pid>` for the program's main process.
///
/// An app may occupy more than one unit — see [_statTargets] — in which case the
/// figures are summed. Each unit is its own cgroup, so nothing is double
/// counted. A summed `cpuUsageNsec` does drop when one of the units restarts and
/// its counter resets; callers already have to tolerate that, since a single
/// unit restarting does the same thing.
///
/// `memBytes` is the *working set*: the cgroup's memory charge minus cold
/// reclaimable page cache. Reporting raw `MemoryCurrent` instead makes any
/// file-heavy service (Postgres especially) appear to consume tens of GB,
/// because the kernel charges the page cache of every file it reads to whichever
/// cgroup first faulted the page in and never uncharges until reclaim. That
/// cache is simultaneously counted as free by `MemAvailable`, so the raw number
/// contradicts the host memory figure and is useless as a quota denominator.
/// `memChargeBytes` preserves the unreduced total for callers that want it.
///
/// `cpuUsageNsec` is cumulative CPU time since the unit started; the caller
/// computes a percentage from the delta between two samples.
Future<void> _stat(List<String> args) async {
  final r = _parse(args, (p) {
    p.addOption('user'); // app linux user → unit gisila-<user>.service
    p.addOption('unit'); // explicit systemd unit (e.g. postgresql@16-main)
    p.addOption('program'); // explicit supervisord program name (Docker)
    p.addOption('runtime'); // app runtime; celery spans one unit per worker
  });
  final user = r['user'] as String?;
  final explicitUnit = r['unit'] as String?;
  final explicitProgram = r['program'] as String?;
  final runtime = (r['runtime'] as String?)?.trim();
  final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';

  var memBytes = 0;
  var memChargeBytes = 0;
  var anonBytes = 0;
  var cpuNsec = 0;
  var tasks = 0;
  final states = <String>[];

  if (isDocker) {
    final programs = explicitProgram != null
        ? [explicitProgram]
        : user != null
            ? await _statTargets(user: user, runtime: runtime, isDocker: true)
            : const <String>[];
    if (programs.isEmpty) throw ArgumentError('--user or --program required');
    for (final program in programs) {
      final stat = await _statFromProc(program);
      memBytes += stat.$1;
      memChargeBytes += stat.$1;
      anonBytes += stat.$1;
      cpuNsec += stat.$2;
      states.add(stat.$3);
    }
  } else {
    final units = explicitUnit != null
        ? [explicitUnit]
        : user != null
            ? await _statTargets(user: user, runtime: runtime, isDocker: false)
            : const <String>[];
    if (units.isEmpty) throw ArgumentError('--user or --unit required');
    for (final unit in units) {
      final res = await Process.run('systemctl', [
        'show',
        unit,
        '--property=MemoryCurrent',
        '--property=ControlGroup',
        '--property=CPUUsageNSec',
        '--property=TasksCurrent',
        '--property=ActiveState',
      ]);
      final map = <String, String>{};
      for (final line in (res.stdout as String).split('\n')) {
        final i = line.indexOf('=');
        if (i > 0) map[line.substring(0, i)] = line.substring(i + 1).trim();
      }
      final unitCharge = _statInt(map['MemoryCurrent']);
      cpuNsec += _statInt(map['CPUUsageNSec']);
      tasks += _statInt(map['TasksCurrent']);
      memChargeBytes += unitCharge;
      states.add(map['ActiveState'] ?? 'unknown');

      final breakdown = await _cgroupMemory(map['ControlGroup'] ?? '');
      if (breakdown != null) {
        // Working set, as cAdvisor/Kubernetes define it. `inactive_file` is the
        // cache the kernel would evict first under pressure, so excluding it
        // leaves what the service would actually have to keep resident.
        memBytes += (unitCharge - breakdown.inactiveFile).clamp(0, unitCharge);
        anonBytes += breakdown.anon;
      } else {
        // cgroup v1, or memory.stat unreadable. Better to over-report than to
        // silently report zero for a running unit.
        memBytes += unitCharge;
        anonBytes += unitCharge;
      }
    }
  }

  // One reading covering several units is "active" as long as something is
  // running: a Celery app with a crashed worker is degraded, not stopped, and
  // health reporting (which inspects each unit separately) is what draws that
  // distinction.
  final active = states.contains('active')
      ? 'active'
      : states.isEmpty
          ? 'unknown'
          : states.first;

  stdout.writeln(jsonEncode({
    'ok': true,
    'memBytes': memBytes,
    'rssBytes': anonBytes,
    'memChargeBytes': memChargeBytes,
    'cpuUsageNsec': cpuNsec,
    'tasks': tasks,
    'active': active,
  }));
}

/// The units (or supervisord programs) whose usage sums to one app's footprint.
///
/// Everything except Celery runs as the single `gisila-<user>` unit. Celery has
/// no such unit at all — apply-unit writes one service per worker plus flower
/// and optional beat — and `systemctl show` of a unit that does not exist still
/// exits 0, reporting every property as "[not set]". Sampling that name is
/// therefore silently indistinguishable from an idle app, which is why Celery
/// metrics read as a flat zero rather than as an error.
Future<List<String>> _statTargets({
  required String user,
  required String? runtime,
  required bool isDocker,
}) async {
  if (runtime == 'celery') {
    return _healthUnits(user, 'celery', isDocker: isDocker);
  }
  final single = isDocker ? 'gisila-$user' : 'gisila-$user.service';
  if (runtime != null && runtime.isNotEmpty) return [single];

  // Runtime unknown — an older panel calling a newer agent. `gisila-<user>.target`
  // is written only for Celery apps, so its membership doubles as the probe.
  // There is no equally cheap probe under supervisord, where asking about a
  // group that does not exist prints an error line that parses like a program
  // name, so the single program stands.
  if (isDocker) return [single];
  final members = await _healthUnits(user, 'celery', isDocker: false);
  return members.isNotEmpty ? members : [single];
}

/// The subset of cgroup v2 `memory.stat` fields needed to reduce a raw memory
/// charge to a working set.
class _CgroupMemory {
  const _CgroupMemory({required this.anon, required this.inactiveFile});

  /// Anonymous memory — shared_buffers, heaps, stacks. Closest analogue to RSS
  /// across a whole process tree, and counted once even when many processes
  /// share it.
  final int anon;

  /// Reclaimable page cache not recently touched.
  final int inactiveFile;
}

/// Read `anon` and `inactive_file` from a unit's cgroup v2 `memory.stat`.
/// Returns null when the control group is unknown or the file is unavailable
/// (notably on cgroup v1 hosts, which have no unified `memory.stat` here).
Future<_CgroupMemory?> _cgroupMemory(String controlGroup) async {
  if (controlGroup.isEmpty || !controlGroup.startsWith('/')) return null;
  try {
    final file = File('/sys/fs/cgroup$controlGroup/memory.stat');
    if (!await file.exists()) return null;
    int? anon;
    int? inactiveFile;
    for (final line in await file.readAsLines()) {
      final i = line.indexOf(' ');
      if (i <= 0) continue;
      switch (line.substring(0, i)) {
        case 'anon':
          anon = int.tryParse(line.substring(i + 1).trim());
        case 'inactive_file':
          inactiveFile = int.tryParse(line.substring(i + 1).trim());
      }
    }
    if (anon == null || inactiveFile == null) return null;
    return _CgroupMemory(anon: anon, inactiveFile: inactiveFile);
  } catch (_) {
    return null;
  }
}

/// Parse a systemd numeric property value, treating "[not set]" / non-numeric
/// (e.g. the sentinel `18446744073709551615` meaning "unset") as zero.
int _statInt(String? raw) {
  if (raw == null) return 0;
  final v = int.tryParse(raw.trim());
  if (v == null || v < 0) return 0;
  // systemd reports unset 64-bit counters as UINT64_MAX, which Dart parses as a
  // negative int; the < 0 guard above already handles that case.
  return v;
}

/// Docker fallback: resolve a supervisord program's PID and read `/proc/<pid>`.
/// Returns (memBytes, cpuNsec, activeState).
Future<(int, int, String)> _statFromProc(String program) async {
  final pidRes =
      await Process.run('supervisorctl', ['pid', program]);
  final pid = int.tryParse((pidRes.stdout as String).trim());
  if (pid == null || pid <= 0) return (0, 0, 'inactive');

  // Memory: VmRSS (kB) from /proc/<pid>/status.
  var memBytes = 0;
  try {
    final status = await File('/proc/$pid/status').readAsString();
    final m = RegExp(r'VmRSS:\s+(\d+)\s+kB').firstMatch(status);
    if (m != null) memBytes = int.parse(m.group(1)!) * 1024;
  } catch (_) {}

  // CPU: utime + stime (fields 14,15 in /proc/<pid>/stat) in clock ticks.
  // Assume the conventional 100 Hz tick (1 tick = 10 ms = 1e7 ns).
  var cpuNsec = 0;
  try {
    final stat = await File('/proc/$pid/stat').readAsString();
    // The comm field (2nd) may contain spaces/parens; split after the last ')'.
    final after = stat.substring(stat.lastIndexOf(')') + 1).trim();
    final fields = after.split(RegExp(r'\s+'));
    // fields[0] is state (field 3). utime=field14→index 11, stime=field15→12.
    final utime = int.tryParse(fields[11]) ?? 0;
    final stime = int.tryParse(fields[12]) ?? 0;
    cpuNsec = (utime + stime) * 10000000;
  } catch (_) {}

  return (memBytes, cpuNsec, 'active');
}

// ── Mail server (Postfix + Dovecot virtual mailboxes) ────────────────────────

Future<void> _mail(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
        'Usage: gisila-agent mail <status|setup|sync|health|repair> [flags]');
    exitCode = 64;
    return;
  }
  final action = args.first;
  final parser = ArgParser()
    ..addOption('domains',
        help: 'JSON array of {domain, hostname, selector, dmarc} objects')
    ..addOption('accounts',
        help: 'JSON array of {address, hash, quota} objects');
  final r = parser.parse(args.sublist(1));

  switch (action) {
    case 'status':
      // Report whether the mail tooling is installed on this host. Used by the
      // panel to decide whether to show the "Install email tools" prompt before
      // the normal domain/mailbox setup. Read-only — needs no privileges.
      stdout.writeln(jsonEncode({'installed': await _mailStackInstalled()}));
    case 'setup':
      await _mailEnsureStack();
    case 'sync':
      final domains = (jsonDecode(r['domains'] as String? ?? '[]') as List)
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      final accounts = (jsonDecode(r['accounts'] as String? ?? '[]') as List)
          .whereType<Map>()
          .toList();
      await _mailSync(domains, accounts);
    case 'health':
      // Read-only live probe — no privileges required. Polled periodically by
      // the panel's health monitor, and by `mail repair` to decide what to fix.
      stdout.writeln(jsonEncode(await _mailHealthReport()));
    case 'repair':
      stdout.writeln(jsonEncode(await _mailRepairStack()));
    default:
      throw ArgumentError('Unknown mail action: $action');
  }
}

/// The mail listeners probed by [_mailHealthReport], by service name.
const _mailPorts = <String, int>{
  'smtp': 25,
  'submission': 587,
  'smtps': 465,
  'imaps': 993,
  'milter': 8891,
};

/// Live health snapshot for the mail stack: whether each daemon's systemd
/// unit is active, plus TCP reachability on the standard mail ports. A daemon
/// can be "active" per systemd yet still refuse connections (e.g. crashed
/// listener thread), so both signals are checked.
///
/// Carries a human-readable `detail` naming exactly what is down, because
/// every consumer (the panel's health badge, the repair result, alert emails)
/// otherwise has to re-derive that sentence from the raw maps — and the two
/// that didn't simply showed "Unhealthy" with no reason at all.
Future<Map<String, Object?>> _mailHealthReport() async {
  final daemons = <String, Object?>{};
  for (final unit in const ['postfix', 'dovecot', 'opendkim']) {
    daemons[unit] = {'active': await _unitIsActive(unit)};
  }
  final ports = <String, bool>{
    for (final e in _mailPorts.entries)
      e.key: await _tcpOpen('127.0.0.1', e.value),
  };
  final daemonsHealthy =
      daemons.values.every((d) => (d as Map)['active'] == true);
  final portsHealthy = ports.values.every((v) => v);

  final problems = <String>[
    for (final e in daemons.entries)
      if ((e.value as Map)['active'] != true) '${e.key} is not running',
    for (final e in ports.entries)
      if (!e.value) 'nothing is listening on ${e.key} (port ${_mailPorts[e.key]})',
  ];

  return {
    'healthy': daemonsHealthy && portsHealthy,
    'detail': problems.isEmpty
        ? 'Postfix, Dovecot and OpenDKIM are running and accepting connections.'
        : problems.join('; '),
    'daemons': daemons,
    'ports': ports,
  };
}

/// Restart unhealthy mail daemons; if that isn't enough, force-reinstall the
/// underlying packages and re-run the full stack setup. Returns the health
/// report taken after repair, plus a `repairSteps` log of what was attempted
/// and what failed along the way.
///
/// Individual restart failures are deliberately not fatal — a broken
/// OpenDKIM shouldn't stop us trying to bring Postfix back — but they are the
/// most useful thing to show an operator when the repair doesn't work, so
/// they're recorded rather than only written to stderr where nothing read
/// them.
Future<Map<String, Object?>> _mailRepairStack() async {
  final steps = <String>[];
  final before = await _mailHealthReport();
  if (before['healthy'] == true) {
    return {
      ...before,
      'repairSteps': ['Nothing to repair — the stack was already healthy.'],
    };
  }
  steps.add('Before repair: ${before['detail']}');

  stdout.writeln('[agent] mail repair: restarting unhealthy daemons…');
  for (final unit in const ['opendkim', 'postfix', 'dovecot']) {
    try {
      await _serviceCtl(
          unit == 'postfix' ? 'restart' : 'reload-or-restart', unit);
      steps.add('Restarted $unit.');
    } catch (e) {
      stderr.writeln('[agent] mail repair: restart $unit failed: $e');
      steps.add('Restarting $unit failed: $e');
    }
  }

  var after = await _mailHealthReport();
  if (after['healthy'] != true) {
    stdout.writeln(
        '[agent] mail repair: restart insufficient, reinstalling packages…');
    steps.add('Restarts left the stack unhealthy (${after['detail']}) — '
        'reinstalling the mail packages.');
    try {
      await _aptReinstall(const [
        'postfix',
        'dovecot-core',
        'dovecot-imapd',
        'dovecot-pop3d',
        'dovecot-lmtpd',
        'opendkim',
        'opendkim-tools',
      ]);
      await _mailEnsureStack();
      steps.add('Reinstalled the mail packages and re-applied the config.');
    } catch (e) {
      // Report the reason instead of propagating: the post-repair probe below
      // is what decides success, and an operator needs to see *why* the
      // reinstall bailed (no network, held packages, dpkg lock, …).
      stderr.writeln('[agent] mail repair: reinstall failed: $e');
      steps.add('Reinstalling the mail packages failed: $e');
    }
    after = await _mailHealthReport();
  }
  return {...after, 'repairSteps': steps};
}

/// Whether the core mail daemons are present on this host. The panel calls this
/// (via `mail status`) to gate the mail UI behind an explicit install step, so
/// the tooling is no longer provisioned automatically on panel install.
Future<bool> _mailStackInstalled() async {
  Future<bool> present(String bin) async {
    // The daemons live in /usr/sbin, which isn't always on a non-root PATH, so
    // check PATH and the canonical sbin location. No sudo required.
    final res = await Process.run(
      'sh',
      ['-c', 'command -v $bin >/dev/null 2>&1 || test -x /usr/sbin/$bin'],
    );
    return res.exitCode == 0;
  }

  return await present('postfix') &&
      await present('dovecot') &&
      await present('opendkim');
}

/// Install Postfix + Dovecot + OpenDKIM (if missing) and lay down the base
/// virtual-mailbox configuration. Idempotent — safe to run before every sync.
Future<void> _mailEnsureStack() async {
  await _aptInstall([
    'postfix',
    'dovecot-core',
    'dovecot-imapd',
    'dovecot-pop3d',
    'dovecot-lmtpd',
    'opendkim',
    'opendkim-tools',
    'ssl-cert', // provides the snakeoil self-signed cert used as a TLS default
  ]);

  // Ensure a TLS certificate exists before configuring/starting the daemons so
  // STARTTLS / implicit TLS work immediately. Replaced with a SAN cert covering
  // the real mail hostnames during sync.
  await _mailEnsureCert(const []);
  // Always repair permissions on an already-existing key — this fixes servers
  // provisioned before the 644 change (where the key was 640 root:ssl-cert and
  // the postfix user wasn't in the group, causing smtpd to crash silently).
  await _sudo('chmod', ['644', _mailKeyPath], failOk: true);
  await _sudo('chown', ['root:root', _mailKeyPath], failOk: true);

  // Dedicated virtual-mail user owning every mailbox on disk.
  await _sudo('groupadd', ['-g', '5000', 'vmail'], failOk: true);
  await _sudo('useradd', [
    '-r',
    '-g',
    'vmail',
    '-u',
    '5000',
    'vmail',
    '-d',
    '/var/mail/vhosts',
    '-s',
    '/usr/sbin/nologin',
  ], failOk: true);
  await _sudo('mkdir', ['-p', '/var/mail/vhosts'], failOk: true);
  await _sudo('chown', ['-R', 'vmail:vmail', '/var/mail/vhosts'], failOk: true);

  // Postfix: route virtual domains to Dovecot LMTP, auth via Dovecot SASL,
  // TLS via the snakeoil cert (swap in a real cert in production), and sign
  // outbound mail through the OpenDKIM milter.
  const postconf = <String>[
    'virtual_mailbox_base=/var/mail/vhosts',
    'virtual_mailbox_maps=hash:/etc/postfix/vmailbox',
    'virtual_minimum_uid=5000',
    'virtual_uid_maps=static:5000',
    'virtual_gid_maps=static:5000',
    'virtual_transport=lmtp:unix:private/dovecot-lmtp',
    'smtpd_sasl_type=dovecot',
    'smtpd_sasl_path=private/auth',
    'smtpd_sasl_auth_enable=yes',
    'smtpd_recipient_restrictions='
        'permit_sasl_authenticated, permit_mynetworks, reject_unauth_destination',
    // TLS — self-signed cert by default (swap in a real cert in production).
    // postfix won't start if these files don't exist, so we write them first
    // via _mailEnsureCert above.
    'smtpd_tls_cert_file=$_mailCertPath',
    'smtpd_tls_key_file=$_mailKeyPath',
    'smtpd_tls_security_level=may',
    'smtp_tls_security_level=may',
    'smtpd_tls_auth_only=no',
    'smtpd_tls_loglevel=1',
    // IPv4 only. Postfix defaults to `all`, and prefers IPv6 whenever the
    // recipient publishes AAAA records — which Gmail and Outlook both do. The
    // SPF record this panel generates authorises the detected public *IPv4*
    // address, and a host's IPv6 PTR is usually the provider's generic name
    // (e.g. vmi123456.contaboserver.net) rather than the mail hostname. Mail
    // sent over IPv6 therefore fails both SPF and forward-confirmed reverse
    // DNS, and Gmail rejects it outright with 5.7.26. Neither the SPF record
    // nor the PTR can be fixed from here, so we keep outbound on IPv4.
    // Operators with correct IPv6 rDNS can set inet_protocols=all and add an
    // ip6: term to SPF.
    'inet_protocols=ipv4',
    // DKIM signing milter.
    'milter_default_action=accept',
    'milter_protocol=6',
    // Use explicit IPv4 loopback so there is no IPv6/localhost DNS ambiguity.
    // TCP milter connections work from both chroot'd and non-chroot'd smtpd.
    'smtpd_milters=inet:127.0.0.1:8891',
    'non_smtpd_milters=inet:127.0.0.1:8891',
  ];
  for (final kv in postconf) {
    await _sudo('postconf', ['-e', kv]);
  }

  // Enable the submission (587, STARTTLS) and smtps (465, implicit TLS) client
  // services in master.cf via postconf so mail clients can send authenticated.
  // chroot is disabled ('n') to avoid the empty-chroot pitfalls on Ubuntu.
  await _sudo('postconf',
      ['-M', 'submission/inet=submission inet n - n - - smtpd']);
  for (final p in <String>[
    'submission/inet/syslog_name=postfix/submission',
    'submission/inet/smtpd_tls_security_level=may',
    'submission/inet/smtpd_sasl_auth_enable=yes',
    'submission/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject',
  ]) {
    await _sudo('postconf', ['-P', p]);
  }
  await _sudo('postconf', ['-M', 'smtps/inet=smtps inet n - n - - smtpd']);
  for (final p in <String>[
    'smtps/inet/syslog_name=postfix/smtps',
    'smtps/inet/smtpd_tls_wrappermode=yes',
    'smtps/inet/smtpd_sasl_auth_enable=yes',
    'smtps/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject',
  ]) {
    await _sudo('postconf', ['-P', p]);
  }

  // Dovecot: virtual users from a passwd-file, static userdb mapping to vmail,
  // IMAP + POP3 over TLS.
  //
  // Ubuntu's /etc/dovecot/dovecot.conf ends with "!include_try local.conf",
  // meaning this file is sourced AFTER all conf.d/*.conf files. Settings here
  // therefore override the distribution defaults (10-ssl.conf, 10-auth.conf,
  // 10-master.conf, etc.) without file-ordering battles.
  final dovecotConf = '''
# Generated by gisila-agent — virtual mailbox hosting. Do not edit by hand.
protocols = imap pop3 lmtp
mail_location = maildir:/var/mail/vhosts/%d/%n
mail_privileged_group = vmail
disable_plaintext_auth = no
auth_mechanisms = plain login

# TLS — self-signed cert by default; point at a real cert in production.
ssl = yes
ssl_cert = <$_mailCertPath
ssl_key = <$_mailKeyPath

passdb {
  driver = passwd-file
  args = scheme=SSHA512 username_format=%u /etc/dovecot/users
}
userdb {
  driver = static
  args = uid=vmail gid=vmail home=/var/mail/vhosts/%d/%n
}

# Postfix LMTP delivery socket (accessible from chroot and non-chroot alike).
service lmtp {
  unix_listener /var/spool/postfix/private/dovecot-lmtp {
    mode = 0600
    user = postfix
    group = postfix
  }
}
# Postfix SASL auth socket.
service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0660
    user = postfix
    group = postfix
  }
}
''';
  // local.conf wins over all conf.d/* settings on Ubuntu (loaded last).
  await _writeFileSudo('/etc/dovecot/local.conf', dovecotConf);
  // Remove any old Gisila conf.d file from previous agent versions so that
  // service unix_listener blocks are not defined twice (would prevent startup).
  await _sudo(
    'rm',
    ['-f', '/etc/dovecot/conf.d/99-gisila-mail.conf'],
    failOk: true,
  );

  // OpenDKIM base config + runtime dir. Per-domain key tables are written on
  // sync; this lays down the daemon configuration once.
  //
  // Socket: bind on 127.0.0.1:8891 (explicit IPv4 loopback, not "localhost"
  // which can resolve to ::1 on dual-stack hosts).  TCP milter connections
  // work from chroot'd smtpd (port 25) and from non-chroot'd submission/smtps.
  //
  // Do NOT set "UserID opendkim" here.  Ubuntu 22.04's opendkim.service sets
  // User=opendkim via systemd, so the process is already non-root when it
  // starts.  A second setuid() attempt causes "Operation not permitted" and
  // the daemon refuses to start.
  const opendkimConf = '''
# Generated by gisila-agent — do not edit by hand.
Syslog                  yes
SyslogSuccess           yes
LogWhy                  yes
UMask                   002
Mode                    sv
Canonicalization        relaxed/simple
Socket                  inet:8891@127.0.0.1
PidFile                 /run/opendkim/opendkim.pid
OversignHeaders         From
ExternalIgnoreList      refile:/etc/opendkim/TrustedHosts
InternalHosts           refile:/etc/opendkim/TrustedHosts
KeyTable                /etc/opendkim/KeyTable
SigningTable            refile:/etc/opendkim/SigningTable
''';
  await _sudo('mkdir', ['-p', '/etc/opendkim/keys'], failOk: true);
  // The keys/ parent directory MUST be owned by root (not by the opendkim
  // user). OpenDKIM running as root performs a security check and refuses to
  // load keys from a directory writable/owned by any non-root uid.
  await _sudo('chown', ['root:root', '/etc/opendkim/keys'], failOk: true);
  await _sudo('chmod', ['755', '/etc/opendkim/keys'], failOk: true);
  // /run/opendkim lives on tmpfs.  The Ubuntu 22.04 opendkim.service uses
  // RuntimeDirectory=opendkim so systemd creates it before start.  Install a
  // tmpfiles.d snippet as belt-and-suspenders so it also survives on older
  // Ubuntu or when the package is upgraded.
  await _writeFileSudo(
    '/etc/tmpfiles.d/opendkim.conf',
    'd /run/opendkim 0750 opendkim opendkim -\n',
  );
  await _sudo('mkdir', ['-p', '/run/opendkim'], failOk: true);
  await _sudo('chown', ['opendkim:opendkim', '/run/opendkim'], failOk: true);
  await _writeFileSudo('/etc/opendkim.conf', opendkimConf);
  await _writeFileSudo(
    '/etc/opendkim/TrustedHosts',
    '127.0.0.1\n::1\nlocalhost\n',
  );
  // Ensure the key/signing tables exist (even if empty) so the daemon can
  // start before any domain has been added.
  for (final f in <String>['/etc/opendkim/KeyTable', '/etc/opendkim/SigningTable']) {
    if (!await _privFileExists(f)) await _writeFileSudo(f, '');
  }

  // Validate Postfix config before touching running services.
  final checkCmd = _postfixCheckCmd();
  final cfgCheck = await Process.run(checkCmd.first, checkCmd.sublist(1));
  if (cfgCheck.exitCode != 0) {
    stderr.writeln(
        'mail_ensure_stack: postfix check:\n${cfgCheck.stderr}');
    // Log but continue — a misconfigured Postfix is still better than one
    // that was never started. The error surfaces in the worker log.
  }

  // Make sure every daemon is enabled (survives reboot) and running. opendkim
  // first so Postfix can reach the milter as soon as it (re)starts.
  for (final svc in <String>['opendkim', 'postfix', 'dovecot']) {
    await _serviceCtl('enable', svc);
    // Postfix gets a genuine restart rather than a reload: `postfix reload`
    // re-reads main.cf but keeps the running master process, and settings that
    // choose listeners — inet_protocols above chief among them — only take
    // effect when master itself is replaced. A reload here would silently leave
    // an already-running Postfix delivering over IPv6.
    await _serviceCtl(svc == 'postfix' ? 'restart' : 'reload-or-restart', svc);
  }

  // Open the standard mail ports on the host firewall (no-op when ufw absent).
  await _mailOpenFirewall();
}

/// Self-signed TLS certificate paths used by Postfix + Dovecot. Operators can
/// point these at a real (Let's Encrypt) certificate for full client trust.
const _mailCertPath = '/etc/gisila/mail/mail.crt';
const _mailKeyPath = '/etc/gisila/mail/mail.key';
const _mailCertDir = '/etc/gisila/mail';

/// Generate a self-signed certificate for the mail daemons. When [hostnames]
/// are supplied the cert's CN + SANs cover them so clients don't see a
/// name-mismatch error; otherwise a generic cert is created so daemons can
/// start before any domain exists. Existing certs are only regenerated when
/// the hostname set changes.
///
/// Uses a temp openssl.cnf file for SANs — compatible with all Ubuntu LTS
/// versions including 20.04 which does not have `openssl req -addext`.
Future<void> _mailEnsureCert(List<String> hostnames) async {
  await _sudo('mkdir', ['-p', _mailCertDir], failOk: true);
  await _sudo('chmod', ['755', _mailCertDir], failOk: true);

  final names = hostnames.where((h) => h.trim().isNotEmpty).toSet().toList();

  // Prefer a real, publicly-trusted Let's Encrypt certificate so mail clients
  // (iOS/Android/Outlook) connect without any "untrusted certificate" prompt.
  // Only attempted when we have real hostnames; falls back to the self-signed
  // cert below when issuance isn't possible (no DNS, port 80 blocked, etc.).
  if (names.isNotEmpty && await _mailEnsureLetsEncrypt(names)) {
    return;
  }

  final primary = names.isNotEmpty ? names.first : _systemMailname();
  final desired = names.isEmpty ? primary : names.join(',');

  // Skip regeneration when a cert already exists for the same hostname set.
  final stamp = '$_mailCertDir/.cn';
  final existing = await _readPrivFile(stamp);
  final certExists = await _privFileExists(_mailCertPath);
  if (certExists && existing?.trim() == desired) return;

  // Build a temporary openssl.cnf that includes a SAN extension, so this
  // works on Ubuntu 20.04 (OpenSSL 1.1.1) which lacks `req -addext`.
  final sanEntries = (names.isEmpty ? [primary] : names)
      .map((h) => 'DNS:$h')
      .join(', ');
  final opensslCnf = '''
[req]
distinguished_name = dn
x509_extensions    = v3_req
prompt             = no

[dn]
CN = $primary

[v3_req]
subjectAltName = $sanEntries
keyUsage       = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
''';

  const tmpConf = '/tmp/gisila-mail-openssl.cnf';
  await _writeFileSudo(tmpConf, opensslCnf);

  final cmd = _priv('sh', [
    '-c',
    'openssl req -new -x509 -nodes -days 3650 -newkey rsa:2048 '
        '-config $tmpConf '
        "-keyout '$_mailKeyPath' -out '$_mailCertPath' 2>/dev/null",
  ]);
  await _run(cmd.first, cmd.skip(1).toList(), failOk: true);

  // If openssl failed (e.g. not installed), fall back to snakeoil so the
  // daemons can still start — better than refusing to configure at all.
  if (!await _privFileExists(_mailCertPath)) {
    await _sudo('cp', ['/etc/ssl/certs/ssl-cert-snakeoil.pem', _mailCertPath],
        failOk: true);
    await _sudo('cp', ['/etc/ssl/private/ssl-cert-snakeoil.key', _mailKeyPath],
        failOk: true);
  }

  // Make both files world-readable so postfix + dovecot can always read them
  // without depending on group membership (which requires a process restart to
  // take effect and creates a fragile ordering dependency).
  await _sudo('chmod', ['644', _mailCertPath], failOk: true);
  await _sudo('chmod', ['644', _mailKeyPath], failOk: true);
  await _sudo('chown', ['root:root', _mailCertPath], failOk: true);
  await _sudo('chown', ['root:root', _mailKeyPath], failOk: true);
  await _writeFileSudo(stamp, desired);
  await _sudo('rm', ['-f', tmpConf], failOk: true);
}

/// Stable certbot lineage name + live directory for the mail certificate.
/// Using a fixed `--cert-name` keeps the path constant regardless of how the
/// set of mail hostnames changes over time.
const _mailLeCertName = 'gisila-mail';
const _mailLeLiveDir = '/etc/letsencrypt/live/gisila-mail';

/// Obtain (or reuse) a Let's Encrypt certificate covering every mail
/// [hostnames] entry and point the daemons' stable cert paths at it. Returns
/// true when a real cert is in place; false when issuance isn't possible so the
/// caller can fall back to a self-signed cert.
///
/// Requirements for issuance: each hostname must resolve to this host's public
/// IP and the ACME HTTP-01 challenge must reach port 80 (served by the panel's
/// nginx when present, otherwise certbot's standalone listener).
Future<bool> _mailEnsureLetsEncrypt(List<String> hostnames) async {
  if (hostnames.isEmpty) return false;

  // certbot must be available; install it (plus the nginx plugin) if missing.
  if (!await _hasCommand('certbot')) {
    await _aptInstall(['certbot', 'python3-certbot-nginx']);
  }
  if (!await _hasCommand('certbot')) {
    stderr.writeln('mail_le: certbot unavailable — using self-signed cert.');
    return false;
  }

  final fullchain = '$_mailLeLiveDir/fullchain.pem';
  final privkey = '$_mailLeLiveDir/privkey.pem';
  final desired = (hostnames.toSet().toList()..sort()).join(',');
  final stamp = '$_mailCertDir/.le-hosts';
  final stamped = (await _readPrivFile(stamp))?.trim();

  // (Re)issue when no cert exists yet or the covered hostname set changed.
  if (!await _privFileExists(fullchain) || stamped != desired) {
    final issued = await _mailRunCertbot(hostnames);
    if (issued && await _privFileExists(fullchain)) {
      await _writeFileSudo(stamp, desired);
    }
  }

  // If issuance failed and no prior cert exists, signal fallback.
  if (!await _privFileExists(fullchain)) {
    stderr.writeln('mail_le: no Let\'s Encrypt cert — using self-signed.');
    return false;
  }

  // Mirror the LE material into the stable paths the daemons are configured to
  // read, and keep them fresh on future renewals via a deploy hook.
  await _mailCopyCert(fullchain, privkey);
  await _mailInstallRenewalHook();
  return true;
}

/// Run certbot to obtain/expand the mail certificate. Uses the nginx plugin
/// when nginx is running (the panel serves port 80/443), otherwise the
/// standalone HTTP-01 listener. Returns true on success.
Future<bool> _mailRunCertbot(List<String> hostnames) async {
  final nginxActive =
      (await Process.run('systemctl', ['is-active', 'nginx'])).exitCode == 0;

  final args = <String>[
    'certonly',
    '--non-interactive',
    '--agree-tos',
    '-m', 'admin@${hostnames.first}',
    '--cert-name', _mailLeCertName,
    '--keep-until-expiring',
    '--expand',
    if (nginxActive)
      '--nginx'
    else ...['--standalone', '--preferred-challenges', 'http'],
    for (final h in hostnames) ...['-d', h],
  ];

  final cmd = _priv('certbot', args);
  final res = await Process.run(cmd.first, cmd.skip(1).toList());
  if (res.exitCode != 0) {
    stderr.writeln('mail_le: certbot failed (exit ${res.exitCode}):\n'
        '${res.stdout}\n${res.stderr}');
    return false;
  }
  return true;
}

/// Copy the LE fullchain/privkey into the stable mail cert paths. Kept
/// world-readable (644) so postfix/dovecot read them without depending on
/// group membership — consistent with the self-signed path.
Future<void> _mailCopyCert(String fullchain, String privkey) async {
  await _sudo('cp', [fullchain, _mailCertPath], failOk: true);
  await _sudo('cp', [privkey, _mailKeyPath], failOk: true);
  await _sudo('chmod', ['644', _mailCertPath], failOk: true);
  await _sudo('chmod', ['644', _mailKeyPath], failOk: true);
  await _sudo('chown', ['root:root', _mailCertPath], failOk: true);
  await _sudo('chown', ['root:root', _mailKeyPath], failOk: true);
}

/// Install a certbot deploy hook so renewed mail certs are copied into the
/// stable paths and the mail daemons reload automatically (~every 60 days).
Future<void> _mailInstallRenewalHook() async {
  const hookDir = '/etc/letsencrypt/renewal-hooks/deploy';
  await _sudo('mkdir', ['-p', hookDir], failOk: true);
  const hook = '$hookDir/gisila-mail.sh';
  final script = '''#!/bin/sh
# Installed by gisila-agent — refreshes the mail TLS cert and reloads the mail
# daemons whenever certbot renews the "$_mailLeCertName" certificate.
# Only act when this renewal touched our lineage (or was a bulk renewal).
case "\$RENEWED_LINEAGE" in
  */$_mailLeCertName) ;;
  "") ;;
  *) exit 0 ;;
esac
LIVE="$_mailLeLiveDir"
[ -f "\$LIVE/fullchain.pem" ] || exit 0
cp "\$LIVE/fullchain.pem" "$_mailCertPath"
cp "\$LIVE/privkey.pem" "$_mailKeyPath"
chmod 644 "$_mailCertPath" "$_mailKeyPath"
chown root:root "$_mailCertPath" "$_mailKeyPath"
systemctl reload postfix 2>/dev/null || systemctl restart postfix 2>/dev/null || true
systemctl restart dovecot 2>/dev/null || true
''';
  await _writeFileSudo(hook, script);
  await _sudo('chmod', ['755', hook], failOk: true);
}

/// Whether an executable is on PATH.
Future<bool> _hasCommand(String name) async =>
    (await Process.run('sh', ['-c', 'command -v $name'])).exitCode == 0;

/// Open the standard SMTP/IMAP/POP3 ports when `ufw` is present. Harmless
/// (failOk) when ufw is not installed or not active.
Future<void> _mailOpenFirewall() async {
  // Port 80 is included so the Let's Encrypt HTTP-01 challenge can reach the
  // host for certificate issuance and renewal.
  for (final port in [80, 25, 465, 587, 143, 993, 110, 995]) {
    await Priv.ufwAllow(port);
  }
}

/// Read a (possibly root-owned) file's contents with privileges, or null.
Future<String?> _readPrivFile(String path) async {
  final cmd = _priv('cat', [path]);
  final res = await Process.run(cmd.first, cmd.skip(1).toList());
  if (res.exitCode != 0) return null;
  return res.stdout as String?;
}

/// Write the per-domain/per-account virtual maps, provision DKIM keys, and
/// reload Postfix + Dovecot + OpenDKIM. Emits a single JSON line on stdout with
/// each domain's DKIM public key and the host's detected public IP, which the
/// backend persists onto the domain rows.
Future<void> _mailSync(
  List<Map<String, dynamic>> domains,
  List<Map> accounts,
) async {
  await _mailEnsureStack();

  final domainNames =
      domains.map((d) => d['domain']?.toString() ?? '').where((d) => d.isNotEmpty).toList();

  // Public mail hostname (e.g. mail.bita.et). Postfix announces this as its
  // HELO/EHLO name and uses it as the envelope origin. It MUST match the
  // server's reverse DNS (PTR) or receivers (Gmail etc.) will reject or spam
  // outbound mail. A "localhost" myhostname is the classic cause of "my mail
  // never arrives". Falls back to the first domain's mail.<domain> host.
  final mailHostnames = domains
      .map((d) => d['hostname']?.toString().trim() ?? '')
      .where((h) => h.isNotEmpty)
      .toList();
  final myHostname = mailHostnames.isNotEmpty
      ? mailHostnames.first
      : (domainNames.isNotEmpty ? 'mail.${domainNames.first}' : _systemMailname());

  // Which domains we are authoritative for (handled by the virtual transport).
  await _sudo(
      'postconf', ['-e', 'virtual_mailbox_domains=${domainNames.join(' ')}']);
  await _sudo('postconf', ['-e', 'mydestination=localhost']);
  // Identity used for outbound SMTP (HELO + envelope). Critical for delivery.
  await _sudo('postconf', ['-e', 'myhostname=$myHostname']);
  await _sudo('postconf', ['-e', 'myorigin=\$myhostname']);

  for (final d in domainNames) {
    await _sudo('mkdir', ['-p', '/var/mail/vhosts/$d'], failOk: true);
  }
  await _sudo('chown', ['-R', 'vmail:vmail', '/var/mail/vhosts'], failOk: true);

  final vmailbox = StringBuffer();
  final users = StringBuffer();
  for (final a in accounts) {
    final address = a['address']?.toString() ?? '';
    final hash = a['hash']?.toString() ?? '';
    final at = address.indexOf('@');
    if (at <= 0 || hash.isEmpty) continue;
    final local = address.substring(0, at);
    final domain = address.substring(at + 1);
    vmailbox.writeln('$address $domain/$local/');
    users.writeln('$address:$hash::::::');
  }

  await _writeFileSudo('/etc/postfix/vmailbox', vmailbox.toString());
  await _sudo('postmap', ['/etc/postfix/vmailbox']);

  await _writeFileSudo('/etc/dovecot/users', users.toString());
  await _sudo('chown', ['root:dovecot', '/etc/dovecot/users'], failOk: true);
  await _sudo('chmod', ['640', '/etc/dovecot/users'], failOk: true);

  // Provision DKIM signing keys per domain and rebuild the OpenDKIM tables.
  final dkimResults = await _mailEnsureDkim(domains);

  // Report DKIM public keys + the detected public IP back to the backend *now*,
  // before the cert/postfix-check/restart steps below. Those steps can fail
  // (invalid postfix config makes `postfix check` throw, systemd/apt hiccups,
  // etc.) and used to abort the sync before this line ever ran — stranding the
  // freshly generated keys on disk and leaving the panel stuck on "Waiting for
  // DKIM key…" forever. Emitting here means a later failure can never hide a
  // successful keygen. Nothing below writes to stdout (all routed via _sudo),
  // so this stays the trailing JSON line the backend parses; keep it last.
  final publicIp = await _detectPublicIp();
  stdout.writeln(jsonEncode({
    'domains': dkimResults,
    if (publicIp != null) 'publicIp': publicIp,
  }));

  // Issue a self-signed cert whose CN/SANs cover the real mail hostnames so
  // clients connecting to them don't hit a certificate name mismatch.
  final hostnames = domains
      .map((d) => d['hostname']?.toString() ?? '')
      .where((h) => h.isNotEmpty)
      .toList();
  await _mailEnsureCert(hostnames);

  // Validate Postfix config before restarting — a broken config causes smtpd
  // to accept TCP connections then immediately drop them with no banner.
  final checkCmd = _postfixCheckCmd();
  final checkResult = await Process.run(checkCmd.first, checkCmd.sublist(1));
  if (checkResult.exitCode != 0) {
    stderr.writeln(
        'mail_sync: postfix check failed:\n${checkResult.stderr}');
    throw Exception('Postfix configuration check failed; aborting restart.');
  }

  await _serviceCtl('restart', 'opendkim');
  await _serviceCtl('reload-or-restart', 'postfix');
  await _serviceCtl('restart', 'dovecot');
}

/// Generate (if missing) a DKIM keypair per domain, rebuild the OpenDKIM
/// KeyTable / SigningTable, and return `{domain: {selector, publicKey}}`.
Future<Map<String, Map<String, String>>> _mailEnsureDkim(
  List<Map<String, dynamic>> domains,
) async {
  final keyTable = StringBuffer();
  final signingTable = StringBuffer();
  final results = <String, Map<String, String>>{};

  for (final d in domains) {
    final domain = d['domain']?.toString() ?? '';
    if (domain.isEmpty) continue;
    final selector = (d['selector']?.toString().trim().isNotEmpty ?? false)
        ? d['selector'].toString().trim()
        : 'gisila';

    final keyDir = '/etc/opendkim/keys/$domain';
    final privatePath = '$keyDir/$selector.private';
    final txtPath = '$keyDir/$selector.txt';

    await _sudo('mkdir', ['-p', keyDir], failOk: true);
    // OpenDKIM (running as root) checks that every directory in the key path
    // is owned by root and not writable by any other uid. If any directory is
    // owned by e.g. the opendkim user (uid 115) it refuses to load the key
    // with "key data is not secure". Keep the domain key directory owned by
    // root with standard 755 permissions.
    await _sudo('chown', ['root:root', keyDir], failOk: true);
    await _sudo('chmod', ['755', keyDir], failOk: true);

    // Generate the keypair only when it does not already exist.
    if (!await _privFileExists(privatePath)) {
      await _sudo('opendkim-genkey', [
        '-b', '2048',
        '-d', domain,
        '-s', selector,
        '-D', keyDir,
      ]);
      await _sudo('chown', ['root:root', privatePath], failOk: true);
      await _sudo('chown', ['root:root', '$keyDir/$selector.txt'], failOk: true);
      await _sudo('chmod', ['600', privatePath], failOk: true);
    }

    keyTable.writeln(
        '$selector._domainkey.$domain $domain:$selector:$privatePath');
    signingTable.writeln('*@$domain $selector._domainkey.$domain');

    final publicKey = await _readDkimPublicKey(txtPath);
    results[domain] = {
      'selector': selector,
      if (publicKey != null) 'publicKey': publicKey,
    };
  }

  await _writeFileSudo('/etc/opendkim/KeyTable', keyTable.toString());
  await _writeFileSudo('/etc/opendkim/SigningTable', signingTable.toString());

  return results;
}

/// Read the generated `.txt` DKIM record and extract the base64 `p=` value,
/// stripping the quoting/whitespace that `opendkim-genkey` wraps it in.
Future<String?> _readDkimPublicKey(String txtPath) async {
  final cmd = _priv('cat', [txtPath]);
  final res = await Process.run(cmd.first, cmd.skip(1).toList());
  if (res.exitCode != 0) return null;
  final raw = res.stdout as String? ?? '';
  // Collapse all quoted segments into the raw record text.
  final unquoted =
      RegExp(r'"([^"]*)"').allMatches(raw).map((m) => m.group(1)).join();
  final body = unquoted.isNotEmpty ? unquoted : raw;
  final match = RegExp(r'p=([A-Za-z0-9+/=]+)').firstMatch(body);
  return match?.group(1);
}

/// Whether a (possibly root-owned) file exists, checked with privileges.
Future<bool> _privFileExists(String path) async {
  final cmd = _priv('test', ['-f', path]);
  final res = await Process.run(cmd.first, cmd.skip(1).toList());
  return res.exitCode == 0;
}

/// Best-effort public IP detection: ask an external echo service, then fall
/// back to the primary outbound interface address.
Future<String?> _detectPublicIp() async {
  try {
    final res = await Process.run('curl', ['-s', '--max-time', '5', 'https://api.ipify.org']);
    final ip = (res.stdout as String? ?? '').trim();
    if (res.exitCode == 0 && _looksLikeIp(ip)) return ip;
  } catch (_) {}
  try {
    final res = await Process.run('sh', ['-c', "hostname -I | awk '{print \$1}'"]);
    final ip = (res.stdout as String? ?? '').trim();
    if (res.exitCode == 0 && _looksLikeIp(ip)) return ip;
  } catch (_) {}
  return null;
}

bool _looksLikeIp(String s) =>
    RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(s) || s.contains(':');

// ── Service management ───────────────────────────────────────────────────────

Future<void> _service(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('Usage: gisila-agent service <action> [flags]');
    exitCode = 64;
    return;
  }

  final action = args.first;
  final rest = args.sublist(1);

  final parser = ArgParser()
    ..addOption('type',
        help: 'Service type (redis|memcached|smtp|mailpit|postfix|dovecot)')
    ..addOption('config', help: 'JSON config string');
  final r = parser.parse(rest);

  final type = r['type'] as String?;
  if (type == null) throw ArgumentError('--type is required');

  final rawConfig = r['config'] as String?;
  final config = rawConfig != null
      ? (jsonDecode(rawConfig) as Map<String, dynamic>)
      : <String, dynamic>{};

  switch (action) {
    case 'install':
      await _serviceInstall(type, config);
    case 'configure':
      await _serviceConfigure(type, config);
    case 'start':
      await _serviceCtl('start', type);
    case 'stop':
      await _serviceCtl('stop', type);
    case 'uninstall':
      await _serviceUninstall(type);
    case 'health':
      // Read-only live probe — no privileges required.
      stdout.writeln(jsonEncode(await _serviceHealthReport(type, config)));
    case 'repair':
      stdout.writeln(jsonEncode(await _serviceRepair(type, config)));
    default:
      throw ArgumentError('Unknown service action: $action');
  }
}

/// Live health snapshot for a managed service: whether its systemd unit is
/// active, plus a TCP reachability check on whatever port(s) it's configured
/// to listen on. Config-only services (e.g. smtp relay) have no host process
/// to probe and are always reported healthy.
Future<Map<String, Object?>> _serviceHealthReport(
  String type,
  Map<String, dynamic> config,
) async {
  if (type == 'smtp') {
    return {'healthy': true, 'active': true, 'unit': null, 'ports': <String, bool>{}};
  }

  final unit = _unitName(type);
  final active = await _unitIsActive(unit);

  final ports = <String, bool>{};
  switch (type) {
    case 'redis':
      ports['port'] =
          await _tcpOpen('127.0.0.1', int.tryParse('${config['port']}') ?? 6380);
    case 'memcached':
      ports['port'] = await _tcpOpen(
          '127.0.0.1', int.tryParse('${config['port']}') ?? 11211);
    case 'mailpit':
      ports['smtp_port'] = await _tcpOpen(
          '127.0.0.1', int.tryParse('${config['smtp_port']}') ?? 1025);
      ports['ui_port'] = await _tcpOpen(
          '127.0.0.1', int.tryParse('${config['ui_port']}') ?? 8025);
    case 'pgbouncer':
      final bindAddr = _redisVal(config['listen_addr'], '127.0.0.1');
      ports['listen_port'] = await _tcpOpen(
        bindAddr == '0.0.0.0' ? '127.0.0.1' : bindAddr,
        int.tryParse('${config['listen_port']}') ?? 6432,
      );
    case 'pgadmin':
      ports['port'] =
          await _tcpOpen('127.0.0.1', int.tryParse('${config['port']}') ?? 5050);
    case 'mongo-express':
      ports['port'] =
          await _tcpOpen('127.0.0.1', int.tryParse('${config['port']}') ?? 8081);
    default:
      // Handler-managed or unknown types — active-state alone is the signal.
      break;
  }

  final portsHealthy = ports.values.every((v) => v);
  return {
    'healthy': active && portsHealthy,
    'active': active,
    'unit': unit,
    'ports': ports,
  };
}

/// Restart an unhealthy service; if that isn't enough, re-run its install
/// routine (idempotent — apt install + configure + enable + start) to repair
/// a corrupted config or missing package. Returns the health report taken
/// after repair.
Future<Map<String, Object?>> _serviceRepair(
  String type,
  Map<String, dynamic> config,
) async {
  final before = await _serviceHealthReport(type, config);
  if (before['healthy'] == true) return before;

  stdout.writeln('[agent] service repair: restarting $type…');
  try {
    await _serviceCtl('restart', type);
  } catch (e) {
    stderr.writeln('[agent] service repair: restart $type failed: $e');
  }

  var after = await _serviceHealthReport(type, config);
  if (after['healthy'] != true) {
    stdout.writeln(
        '[agent] service repair: restart insufficient, reinstalling $type…');
    await _serviceInstall(type, config);
    after = await _serviceHealthReport(type, config);
  }
  return after;
}

Future<void> _serviceInstall(String type, Map<String, dynamic> config) async {
  // Modular handlers take precedence; legacy inline services fall through.
  final handler = findServiceHandler(type);
  if (handler != null) {
    await handler.install(config);
    return;
  }

  // Map service type to apt package name (or download URL for binary services).
  final packages = {
    'pgbouncer': 'pgbouncer',
  };
  final pkg = packages[type];
  const handledTypes = {
    'mailpit',
    'postfix',
    'dovecot',
    'redis',
    'memcached',
    'pgadmin'
  };
  if (pkg == null && !handledTypes.contains(type)) {
    // smtp and other config-only services — nothing to install on the host.
    stdout.writeln('Service $type is config-only — nothing to install.');
    return;
  }

  // Redis and Memcached run as *dedicated* gisila-managed systemd instances so
  // they never reconfigure or remove the panel's own system services (the panel
  // runs its job queue on the distro redis-server.service at :6379).
  if (type == 'redis') {
    await _installRedisInstance(config);
    return;
  }
  if (type == 'memcached') {
    await _installMemcachedInstance(config);
    return;
  }

  if (type == 'mailpit') {
    await _installMailpit(config);
    return;
  }

  if (type == 'pgadmin') {
    await _installPgadmin(config);
    return;
  }

  if (type == 'postfix') {
    await _aptInstall(['postfix', 'libsasl2-modules']);
    await _serviceConfigure(type, config);
    await _serviceCtl('enable', 'postfix');
    await _serviceCtl('start', 'postfix');
    return;
  }

  if (type == 'dovecot') {
    final protos = (config['protocols'] as String? ?? 'imap').trim();
    final pkgs = ['dovecot-core'];
    if (protos.contains('imap')) pkgs.add('dovecot-imapd');
    if (protos.contains('pop3')) pkgs.add('dovecot-pop3d');
    await _aptInstall(pkgs);
    await _serviceConfigure(type, config);
    await _serviceCtl('enable', 'dovecot');
    await _serviceCtl('start', 'dovecot');
    return;
  }

  // apt install (pgbouncer — its own dedicated service, safe to manage directly).
  await _aptInstall([pkg!]);
  await _serviceConfigure(type, config);
  await _serviceCtl('enable', type);
  await _serviceCtl('start', type);
}

// ── Dedicated managed instances (Redis / Memcached) ──────────────────────────
//
// The panel's own queue runs on a Redis it does not manage — configured via
// REDIS_HOST/REDIS_PORT in /etc/gisila/.env, commonly the distro
// `redis-server.service` on port 6379 but just as often a remote or managed
// instance. A managed Redis/Memcached service must therefore be a *separate*
// systemd unit + config + data dir so that configuring — or uninstalling — it
// can never disturb the panel's own queue on a host where both live.

const String _kRedisConf = '/etc/redis/gisila-redis.conf';
const String _kRedisDataDir = '/var/lib/gisila-redis';
const String _kRedisUnitFile = '/etc/systemd/system/gisila-redis.service';
const String _kMemcachedUnitFile =
    '/etc/systemd/system/gisila-memcached.service';

/// Return [v] as a bare integer string, or [fallback] when it is not a clean
/// integer. Used for values injected into a systemd ExecStart line.
String _intField(Object? v, String fallback) {
  final s = (v ?? '').toString().trim();
  return RegExp(r'^\d+$').hasMatch(s) ? s : fallback;
}

/// Strip CR/LF from a value destined for a single redis.conf line so it cannot
/// inject extra directives.
String _redisVal(Object? v, String fallback) {
  final s = (v ?? '').toString().replaceAll(RegExp(r'[\r\n]'), '').trim();
  return s.isEmpty ? fallback : s;
}

Future<void> _installRedisInstance(Map<String, dynamic> config) async {
  // We only need the redis-server *binary*; apt install is idempotent and does
  // not disturb the panel's own running instance.
  await _aptInstall(['redis-server']);
  // Dedicated data dir owned by the redis user (AOF / RDB land here).
  await _sudo('install',
      ['-d', '-o', 'redis', '-g', 'redis', '-m', '0750', _kRedisDataDir]);
  await _writeFileSudo(_kRedisUnitFile, _redisUnit());
  await _serviceCtl('daemon-reload', 'redis');
  await _serviceCtl('enable', 'redis'); // → gisila-redis
  // Writes gisila-redis.conf and (re)starts the unit.
  await _serviceConfigure('redis', config);
}

String _redisUnit() => '''
[Unit]
Description=Gisila managed Redis instance
After=network.target

[Service]
Type=notify
ExecStart=/usr/bin/redis-server $_kRedisConf
User=redis
Group=redis
RuntimeDirectory=gisila-redis
RuntimeDirectoryMode=0750
Restart=on-failure
UMask=007

[Install]
WantedBy=multi-user.target
''';

Future<void> _installMemcachedInstance(Map<String, dynamic> config) async {
  await _aptInstall(['memcached']);
  // The packaged memcached.service would otherwise hold the default port; the
  // panel manages its own gisila-memcached unit instead.
  await _sudo('systemctl', ['disable', '--now', 'memcached'], failOk: true);
  await _writeMemcachedUnit(config);
  await _serviceCtl('daemon-reload', 'memcached');
  await _serviceCtl('enable', 'memcached'); // → gisila-memcached
  await _serviceCtl('restart', 'memcached');
}

Future<void> _writeMemcachedUnit(Map<String, dynamic> config) async {
  final port = _intField(config['port'], '11211');
  final mem = _intField(config['memory_mb'], '64');
  final conn = _intField(config['connections'], '1024');
  final unit = '''
[Unit]
Description=Gisila managed Memcached instance
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/memcached -l 127.0.0.1 -p $port -m $mem -c $conn -u memcache
User=memcache
Group=memcache
Restart=on-failure

[Install]
WantedBy=multi-user.target
''';
  await _writeFileSudo(_kMemcachedUnitFile, unit);
}

Future<void> _serviceConfigure(String type, Map<String, dynamic> config) async {
  final handler = findServiceHandler(type);
  if (handler != null) {
    await handler.configure(config);
    return;
  }
  switch (type) {
    case 'pgadmin':
      await _configurePgadmin(config);
      return;
    case 'redis':
      // Writes the *managed* instance config — NOT /etc/redis/redis.conf, which
      // belongs to the panel's own queue. `supervised systemd` + an explicit
      // data dir are required for the gisila-redis unit (Type=notify) to start.
      final lines = [
        'bind ${_redisVal(config['bind'], '127.0.0.1')}',
        'port ${_intField(config['port'], '6380')}',
        'dir $_kRedisDataDir',
        'supervised systemd',
        'daemonize no',
        if ((config['maxmemory'] as String?)?.isNotEmpty ?? false)
          'maxmemory ${_redisVal(config['maxmemory'], '')}',
        'maxmemory-policy ${_redisVal(config['maxmemory_policy'], 'allkeys-lru')}',
        if ((config['password'] as String?)?.isNotEmpty ?? false)
          'requirepass ${_redisVal(config['password'], '')}',
        'appendonly ${config['appendonly'] == 'false' ? 'no' : 'yes'}',
      ];
      await _writeFileSudo(_kRedisConf, lines.join('\n') + '\n');
      await _serviceCtl('restart', 'redis'); // → gisila-redis (see _unitName)

    case 'memcached':
      // Regenerate the dedicated gisila-memcached unit (config lives on the
      // ExecStart line) and restart it. The distro memcached.service is left
      // disabled so it never contends for the port.
      await _writeMemcachedUnit(config);
      await _serviceCtl('daemon-reload', 'memcached');
      await _serviceCtl('restart', 'memcached'); // → gisila-memcached

    case 'pgbouncer':
      await _configurePgbouncer(config);

    case 'smtp':
      // SMTP is config-only — no host config files, just stored credentials.
      stdout
          .writeln('SMTP relay configuration saved (no host changes needed).');

    case 'postfix':
      await _configurePostfix(config);

    case 'dovecot':
      await _configureDovecot(config);

    case 'mailpit':
      final smtpPort = config['smtp_port'] ?? '1025';
      final uiPort = config['ui_port'] ?? '8025';
      final maxMsg = config['max_messages'] ?? '500';
      final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';
      if (isDocker) {
        // In Docker, use supervisord instead of systemd.
        const supervisorConf = '/etc/supervisor/conf.d/mailpit.conf';
        const supervisorDir = '/etc/supervisor/conf.d';
        await _sudo('mkdir', ['-p', supervisorDir]);
        await _writeFileSudo(supervisorConf, '''
[program:mailpit]
command=/usr/local/bin/mailpit --smtp 0.0.0.0:$smtpPort --listen 0.0.0.0:$uiPort --max $maxMsg
autostart=true
autorestart=true
stdout_logfile=/var/log/mailpit.log
stderr_logfile=/var/log/mailpit.err
''');
        await _sudo('supervisorctl', ['update'], failOk: true);
        await _sudo('supervisorctl', ['restart', 'mailpit'], failOk: true);
      } else {
        const unitContent = r'''
[Unit]
Description=Mailpit — local email capture
After=network.target

[Service]
ExecStart=/usr/local/bin/mailpit \
  --smtp 0.0.0.0:SMTP_PORT \
  --listen 0.0.0.0:UI_PORT \
  --max MESSAGES
Restart=on-failure

[Install]
WantedBy=multi-user.target
''';
        final unit = unitContent
            .replaceAll('SMTP_PORT', smtpPort)
            .replaceAll('UI_PORT', uiPort)
            .replaceAll('MESSAGES', maxMsg);
        await _writeFileSudo('/etc/systemd/system/mailpit.service', unit);
        await _serviceCtl('daemon-reload', 'mailpit');
        await _serviceCtl('restart', 'mailpit');
      }
  }
}

/// Write `/etc/pgbouncer/pgbouncer.ini` + `userlist.txt` from the panel config
/// and restart the pooler. `databases` and `users` arrive as JSON strings inside
/// the flat config blob (edited by the dedicated PgBouncer panel).
Future<void> _configurePgbouncer(Map<String, dynamic> config) async {
  List<dynamic> decodeList(String key) {
    final raw = config[key];
    if (raw == null) return const [];
    try {
      final decoded = jsonDecode(raw is String ? raw : jsonEncode(raw));
      return decoded is List ? decoded : const [];
    } catch (_) {
      return const [];
    }
  }

  // Reject characters that would break out of an ini line / userlist entry.
  String tokenField(String label, String? v, {bool allowEmpty = false}) {
    final s = (v ?? '').trim();
    if (s.isEmpty) {
      if (allowEmpty) return '';
      throw ArgumentError('pgbouncer: $label is required');
    }
    if (RegExp('[\n\r" ]').hasMatch(s)) {
      throw ArgumentError('pgbouncer: invalid characters in $label');
    }
    return s;
  }

  String numField(String label, String? v, String dflt) {
    final s = (v ?? '').trim();
    if (s.isEmpty) return dflt;
    if (!RegExp(r'^\d+$').hasMatch(s)) {
      throw ArgumentError('pgbouncer: $label must be a number');
    }
    return s;
  }

  // [databases] — one connection-string line per upstream pool.
  final dbLines = <String>[];
  for (final d in decodeList('databases')) {
    if (d is! Map) continue;
    final name = tokenField('database name', d['name']?.toString());
    final host = tokenField('host', d['host']?.toString());
    final port = numField('port', d['port']?.toString(), '5432');
    final dbname = tokenField('dbname', d['dbname']?.toString());
    final parts = <String>['host=$host', 'port=$port', 'dbname=$dbname'];
    final user = (d['user']?.toString() ?? '').trim();
    if (user.isNotEmpty) parts.add('user=${tokenField('user', user)}');
    final pass = (d['password']?.toString() ?? '').trim();
    if (pass.isNotEmpty) {
      if (RegExp('[\\s" ]').hasMatch(pass)) {
        throw ArgumentError('pgbouncer: invalid characters in db password');
      }
      parts.add('password=$pass');
    }
    final poolSize =
        (d['pool_size']?.toString() ?? d['poolSize']?.toString() ?? '').trim();
    if (poolSize.isNotEmpty) {
      parts.add('pool_size=${numField('pool_size', poolSize, '0')}');
    }
    dbLines.add('$name = ${parts.join(' ')}');
  }

  // userlist.txt — `"user" "password"` with embedded quotes doubled.
  final userLines = <String>[];
  final userNames = <String>[];
  for (final u in decodeList('users')) {
    if (u is! Map) continue;
    final name = tokenField('username', u['username']?.toString());
    final pass = u['password']?.toString() ?? '';
    userNames.add(name);
    userLines.add('"${name.replaceAll('"', '""')}" '
        '"${pass.replaceAll('"', '""')}"');
  }

  final listenAddr =
      tokenField('listen_addr', config['listen_addr']?.toString(), allowEmpty: true);
  final iniLines = <String>[
    '# Generated by gisila-agent — do not edit by hand.',
    '[databases]',
    ...dbLines,
    '',
    '[pgbouncer]',
    'listen_addr = ${listenAddr.isEmpty ? '127.0.0.1' : listenAddr}',
    'listen_port = ${numField('listen_port', config['listen_port']?.toString(), '6432')}',
    'auth_type = ${_pgbAuthType(config['auth_type']?.toString())}',
    'auth_file = /etc/pgbouncer/userlist.txt',
    'pool_mode = ${_pgbPoolMode(config['pool_mode']?.toString())}',
    'max_client_conn = ${numField('max_client_conn', config['max_client_conn']?.toString(), '1000')}',
    'default_pool_size = ${numField('default_pool_size', config['default_pool_size']?.toString(), '25')}',
    'min_pool_size = ${numField('min_pool_size', config['min_pool_size']?.toString(), '0')}',
    'reserve_pool_size = ${numField('reserve_pool_size', config['reserve_pool_size']?.toString(), '5')}',
    'max_db_connections = ${numField('max_db_connections', config['max_db_connections']?.toString(), '50')}',
    'max_user_connections = ${numField('max_user_connections', config['max_user_connections']?.toString(), '0')}',
    if (userNames.isNotEmpty) 'admin_users = ${userNames.join(', ')}',
    if (userNames.isNotEmpty) 'stats_users = ${userNames.join(', ')}',
    'unix_socket_dir = /var/run/postgresql',
    'logfile = /var/log/postgresql/pgbouncer.log',
    'pidfile = /var/run/postgresql/pgbouncer.pid',
    'ignore_startup_parameters = extra_float_digits',
  ];

  await _sudo('mkdir', ['-p', '/etc/pgbouncer'], failOk: true);
  await _writeFileSudo(
      '/etc/pgbouncer/pgbouncer.ini', '${iniLines.join('\n')}\n');
  await _writeFileSudo('/etc/pgbouncer/userlist.txt',
      userLines.isEmpty ? '' : '${userLines.join('\n')}\n');

  // pgbouncer runs as the `postgres` user on Debian and must read both files.
  for (final f in const [
    '/etc/pgbouncer/pgbouncer.ini',
    '/etc/pgbouncer/userlist.txt',
  ]) {
    await _sudo('chown', ['postgres:postgres', f], failOk: true);
    await _sudo('chmod', ['640', f], failOk: true);
  }

  await _serviceCtl('restart', 'pgbouncer');
}

String _pgbAuthType(String? v) {
  const allowed = {'scram-sha-256', 'md5', 'trust'};
  final s = (v ?? '').trim();
  return allowed.contains(s) ? s : 'scram-sha-256';
}

String _pgbPoolMode(String? v) {
  const allowed = {'transaction', 'session', 'statement'};
  final s = (v ?? '').trim();
  return allowed.contains(s) ? s : 'transaction';
}

Future<void> _configurePostfix(Map<String, dynamic> config) async {
  final mode = config['mode'] as String? ?? 'relay';
  final maxSizeMb =
      int.tryParse(config['max_message_size_mb']?.toString() ?? '25') ?? 25;
  final maxSizeBytes = maxSizeMb * 1024 * 1024;

  // Build the main.cf content.
  final lines = <String>[
    '# Generated by gisila-agent — do not edit manually.',
    'smtpd_banner = \$myhostname ESMTP',
    'biff = no',
    'append_dot_mydomain = no',
    'readme_directory = no',
    'message_size_limit = $maxSizeBytes',
    'compatibility_level = 3.6',
    '',
    '# TLS.',
    if ((config['tls_cert'] as String?)?.isNotEmpty ?? false) ...[
      'smtpd_tls_cert_file = ${config['tls_cert']}',
      'smtpd_tls_key_file = ${config['tls_key'] ?? ''}',
      'smtpd_tls_security_level = may',
      'smtp_tls_security_level = may',
      'smtpd_tls_session_cache_database = btree:\${data_directory}/smtpd_scache',
      'smtp_tls_session_cache_database  = btree:\${data_directory}/smtp_scache',
    ],
  ];

  if (mode == 'relay') {
    final relayHost = config['relay_host'] as String? ?? '';
    final relayUser = config['relay_username'] as String? ?? '';
    final relayPass = config['relay_password'] as String? ?? '';
    lines.addAll([
      '',
      '# Relay mode.',
      'myhostname = localhost',
      'myorigin = \$myhostname',
      'relayhost = $relayHost',
      'mynetworks = 127.0.0.0/8 [::ffff:127.0.0.0]/104 [::1]/128',
      'smtp_sasl_auth_enable = yes',
      'smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd',
      'smtp_sasl_security_options = noanonymous',
    ]);
    if (relayHost.isNotEmpty && relayUser.isNotEmpty) {
      await _writeFileSudo(
          '/etc/postfix/sasl_passwd', '$relayHost $relayUser:$relayPass\n');
      await _sudo('postmap', ['/etc/postfix/sasl_passwd']);
      await _sudo('chmod', ['600', '/etc/postfix/sasl_passwd']);
    }
  } else {
    // Standalone mode.
    lines.addAll([
      '',
      '# Standalone mode.',
      'myhostname = ${config['myhostname'] ?? 'mail.example.com'}',
      'mydomain = ${config['mydomain'] ?? 'example.com'}',
      'myorigin = \$mydomain',
      'mydestination = \$myhostname, localhost.\$mydomain, \$mydomain',
      'relayhost =',
      'mynetworks = ${config['mynetworks'] ?? '127.0.0.0/8 [::ffff:127.0.0.0]/104 [::1]/128'}',
      'home_mailbox = Maildir/',
      'smtpd_sasl_type = dovecot',
      'smtpd_sasl_path = private/auth',
      'smtpd_sasl_auth_enable = yes',
      'smtpd_recipient_restrictions = '
          'permit_sasl_authenticated, permit_mynetworks, reject_unauth_destination',
    ]);
  }

  await _writeFileSudo('/etc/postfix/main.cf', lines.join('\n') + '\n');
  await _serviceCtl('reload-or-restart', 'postfix');
}

Future<void> _configureDovecot(Map<String, dynamic> config) async {
  final protocols = config['protocols'] as String? ?? 'imap';
  final mailLocation =
      config['mail_location'] as String? ?? 'maildir:~/Maildir';
  final authMechanisms = config['auth_mechanisms'] as String? ?? 'plain login';
  final disablePlaintext = config['disable_plaintext_auth'] != 'false';
  final imapPort = config['imap_port'] as String? ?? '143';
  final imapsPort = config['imaps_port'] as String? ?? '993';
  final pop3Port = config['pop3_port'] as String? ?? '110';
  final pop3sPort = config['pop3s_port'] as String? ?? '995';
  final cert = config['tls_cert'] as String? ?? '';
  final key = config['tls_key'] as String? ?? '';

  final conf = '''
# Generated by gisila-agent — do not edit manually.
protocols = $protocols
mail_location = $mailLocation
disable_plaintext_auth = ${disablePlaintext ? 'yes' : 'no'}
auth_mechanisms = $authMechanisms

ssl = ${cert.isNotEmpty ? 'required' : 'no'}
${cert.isNotEmpty ? 'ssl_cert = <$cert' : '# ssl_cert ='}
${key.isNotEmpty ? 'ssl_key  = <$key' : '# ssl_key  ='}

# Listeners.
service imap-login {
  inet_listener imap  { port = $imapPort; }
  inet_listener imaps { port = $imapsPort; ssl = yes; }
}
service pop3-login {
  inet_listener pop3  { port = $pop3Port; }
  inet_listener pop3s { port = $pop3sPort; ssl = yes; }
}

# Postfix SASL socket (needed when postfix mode=standalone).
service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0660
    user = postfix
    group = postfix
  }
}
''';

  await _writeFileSudo('/etc/dovecot/local.conf', conf);
  // local.conf is included automatically when it exists in newer dovecot.
  // Ensure the include is in dovecot.conf.
  final dovecotConfPath = '/etc/dovecot/dovecot.conf';
  final catCmd = _priv('cat', [dovecotConfPath]);
  final catResult = await Process.run(catCmd.first, catCmd.skip(1).toList());
  final existing = catResult.stdout.toString();
  if (!existing.contains('!include local.conf')) {
    await _writeFileSudo(dovecotConfPath, '$existing\n!include local.conf\n');
  }
  await _serviceCtl('reload-or-restart', 'dovecot');
}

/// Manage a system service, routing to the right init system.
///
/// In Docker (`DOCKER_DEPLOY=true`) systemd is not available:
///   - daemon-reload / enable / disable → no-op
///   - start / stop / restart / reload-or-restart → `service <unit> <cmd>`
///
/// On a bare-metal host the normal `systemctl` path is used.
Future<void> _serviceCtl(String action, String type) async {
  final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';
  final unitName = _unitName(type);

  if (isDocker) {
    const noOps = {'daemon-reload', 'enable', 'disable'};
    if (noOps.contains(action)) return;
    // SysV shim: `service <unit> restart` etc.
    final svcAction = action == 'reload-or-restart' ? 'restart' : action;
    await _sudo('service', [unitName, svcAction], failOk: true);
  } else {
    if (action == 'daemon-reload') {
      await _sudo('systemctl', ['daemon-reload']);
    } else {
      await _sudo('systemctl', [action, unitName]);
    }
  }
}

/// Whether [unitName] is currently active, without requiring privileges:
/// `systemctl is-active` (or `service … status` under Docker) is readable by
/// any user.
Future<bool> _unitIsActive(String unitName) async {
  final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';
  if (isDocker) {
    final r = await Process.run('service', [unitName, 'status']);
    return r.exitCode == 0;
  }
  final r = await Process.run('systemctl', ['is-active', unitName]);
  return (r.stdout as String? ?? '').trim() == 'active';
}

/// Whether a TCP connection to `host:port` succeeds within [timeout] — used
/// to tell "systemd says active" apart from "actually accepting connections".
Future<bool> _tcpOpen(
  String host,
  int port, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  try {
    final socket = await Socket.connect(host, port, timeout: timeout);
    socket.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

/// Force-reinstall already-installed apt packages — repairs a daemon that's
/// enabled and "installed" but whose binary or config is corrupted in a way a
/// plain restart can't fix.
Future<void> _aptReinstall(List<String> packages) async {
  final cmd = _priv('sh', [
    '-c',
    'DEBIAN_FRONTEND=noninteractive apt-get -qq -y '
        '-o Dpkg::Options::=--force-confdef '
        '-o Dpkg::Options::=--force-confold '
        'install --reinstall ${packages.join(' ')}',
  ]);
  await _run(cmd.first, cmd.skip(1).toList());
}

Future<void> _serviceUninstall(String type) async {
  try {
    await _serviceCtl('stop', type);
  } catch (_) {}
  try {
    await _serviceCtl('disable', type);
  } catch (_) {}

  final handler = findServiceHandler(type);
  if (handler != null) {
    await handler.uninstall();
    return;
  }

  switch (type) {
    case 'redis':
      // Remove ONLY the managed instance — never the redis-server package,
      // which the panel's own queue depends on.
      await _sudo('rm', ['-f', _kRedisUnitFile], failOk: true);
      await _sudo('rm', ['-f', _kRedisConf], failOk: true);
      await _sudo('rm', ['-rf', _kRedisDataDir], failOk: true);
      await _serviceCtl('daemon-reload', 'redis');
    case 'memcached':
      // Drop the dedicated unit; leave the memcached package in place.
      await _sudo('rm', ['-f', _kMemcachedUnitFile], failOk: true);
      await _serviceCtl('daemon-reload', 'memcached');
    case 'pgbouncer':
      await _sudo('sh', [
        '-c',
        'DEBIAN_FRONTEND=noninteractive apt-get -qq -y remove --purge pgbouncer',
      ]);
      await _sudo('rm', ['-rf', '/etc/pgbouncer'], failOk: true);
    case 'mailpit':
      await _sudo('rm', ['-f', '/usr/local/bin/mailpit'], failOk: true);
      final isDocker = Platform.environment['DOCKER_DEPLOY'] == 'true';
      if (isDocker) {
        await _sudo('rm', ['-f', '/etc/supervisor/conf.d/mailpit.conf'],
            failOk: true);
        await _sudo('supervisorctl', ['update'], failOk: true);
      } else {
        await _sudo('rm', ['-f', '/etc/systemd/system/mailpit.service'],
            failOk: true);
        await _serviceCtl('daemon-reload', 'mailpit');
      }
    case 'pgadmin':
      await _sudo('rm', ['-f', _pgadminUnit], failOk: true);
      await _serviceCtl('daemon-reload', 'pgadmin');
      await _sudo('rm', ['-rf', '/opt/gisila/pgadmin'], failOk: true);
      await _sudo('rm', ['-rf', _pgadminData], failOk: true);
      await _sudo('rm', ['-f', '${_nginxSitesDir()}/gisila-pgadmin.conf'],
          failOk: true);
      await _nginxReload();
      await _sudo('userdel', ['pgadmin'], failOk: true);
    case 'smtp':
      // Nothing to remove for config-only services.
      break;
  }
}

/// Pinned Mailpit release and the SHA-256 of its linux tarballs (GitHub's
/// asset digests, checked by download on 2026-10-28).
const _mailpitVersion = '1.32.0';
const _mailpitSha256 = {
  'amd64': '4b5993c978e8604c70d43927e2ad103b311bba3b1822fa0cf1d4ee4ec890a93c',
  'arm64': 'e1e45d1dc72bd497fb262a1e4100178eee057c42c5fc36d143eb8621769e1137',
  'arm': 'fa4cf9769eebe9718ac695c0eb428fdf6bc4c26c5b037081c69c4e94723e3ed5',
};

Future<void> _installMailpit(Map<String, dynamic> config) async {
  // A pinned, checksummed release instead of piping the install script from
  // the develop branch into bash as root.
  await Priv.ensureCmds(['curl', 'ca-certificates', 'tar']);
  final arch = _minioArch(); // amd64 / arm64 / arm, same names as mailpit's
  final sha = _mailpitSha256[arch]!;
  final tmp = Directory.systemTemp.createTempSync('gisila_mailpit_');
  try {
    final tgz = '${tmp.path}/mailpit.tar.gz';
    await Builders.downloadVerified(
        'https://github.com/axllent/mailpit/releases/download/'
        'v$_mailpitVersion/mailpit-linux-$arch.tar.gz',
        tgz,
        sha);
    await _run('tar', ['-xzf', tgz, '-C', tmp.path, 'mailpit']);
    await _sudo('install',
        ['-m', '0755', '${tmp.path}/mailpit', '/usr/local/bin/mailpit']);
  } finally {
    tmp.deleteSync(recursive: true);
  }
  await _serviceConfigure('mailpit', config);
  await _serviceCtl('enable', 'mailpit');
  await _serviceCtl('start', 'mailpit');
}

// ── pgAdmin 4 (web Postgres admin UI) ────────────────────────────────────────

const _pgadminVenv = '/opt/gisila/pgadmin/venv';
const _pgadminData = '/var/lib/gisila/pgadmin';
const _pgadminPkgFile = '/opt/gisila/pgadmin/pkgdir';
const _pgadminUnit = '/etc/systemd/system/gisila-pgadmin.service';

void _pgadminValidate(String email, String password) {
  if (email.isEmpty || !email.contains('@')) {
    throw ArgumentError('A valid admin email is required.');
  }
  if (password.length < 6) {
    throw ArgumentError('Admin password must be at least 6 characters.');
  }
  // These chars would break the single-quoted shell env assignments below.
  if (RegExp("['\"\\\\\\r\\n]").hasMatch(email) ||
      RegExp("['\"\\\\\\r\\n]").hasMatch(password)) {
    throw ArgumentError(
        'Email/password must not contain quotes, backslashes or newlines.');
  }
}

String _nginxSitesDir() => Platform.environment['DOCKER_DEPLOY'] == 'true'
    ? '/etc/nginx/conf.d'
    : '/etc/nginx/sites-enabled';

Future<void> _nginxReload() async {
  if (Platform.environment['DOCKER_DEPLOY'] == 'true') {
    await _sudo('nginx', ['-s', 'reload'], failOk: true);
  } else {
    await _sudo('systemctl', ['reload', 'nginx'], failOk: true);
  }
}

/// Install pgAdmin 4 into a Python venv and run it under gunicorn as the
/// `gisila-pgadmin` systemd service on 127.0.0.1:<port>. Optionally exposes it
/// at a domain via nginx (+ Let's Encrypt).
Future<void> _installPgadmin(Map<String, dynamic> config) async {
  if (Platform.environment['DOCKER_DEPLOY'] == 'true') {
    throw Exception('pgAdmin install is only supported on systemd hosts.');
  }
  final email = (config['email'] as String? ?? '').trim();
  final password = (config['password'] ?? '').toString();
  final port = _intField(config['port'], '5050');
  _pgadminValidate(email, password);

  // Build deps for the venv (psycopg/cffi may compile if no wheel is available).
  await _aptInstall([
    'python3-venv',
    'python3-dev',
    'libpq-dev',
    'libffi-dev',
    'build-essential',
  ]);

  // One privileged script: create the venv, install pgAdmin + gunicorn, write
  // config_local.py, create the admin account, and record the install path
  // (which embeds the python version, so it is resolved at runtime).
  final script = '''
set -e
VENV=$_pgadminVenv
DATA=$_pgadminData
mkdir -p "\$DATA/sessions" "\$DATA/storage"
python3 -m venv "\$VENV"
"\$VENV/bin/pip" install --upgrade pip wheel >/dev/null
"\$VENV/bin/pip" install --prefer-binary pgadmin4 gunicorn
PKG=\$(ls -d "\$VENV"/lib/python*/site-packages/pgadmin4 | head -1)
cat > "\$PKG/config_local.py" <<'PYEOF'
import os
DATA_DIR = '$_pgadminData'
LOG_FILE = os.path.join(DATA_DIR, 'pgadmin4.log')
SQLITE_PATH = os.path.join(DATA_DIR, 'pgadmin4.db')
SESSION_DB_PATH = os.path.join(DATA_DIR, 'sessions')
STORAGE_DIR = os.path.join(DATA_DIR, 'storage')
SERVER_MODE = True
DEFAULT_SERVER = '127.0.0.1'
PYEOF
id pgadmin >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin pgadmin
export PGADMIN_SETUP_EMAIL='$email'
export PGADMIN_SETUP_PASSWORD='$password'
"\$VENV/bin/python" "\$PKG/setup.py" setup-db || "\$VENV/bin/python" "\$PKG/setup.py"
chown -R pgadmin:pgadmin "\$DATA"
printf '%s' "\$PKG" > $_pgadminPkgFile
''';
  await _sudo('bash', ['-c', script]);

  final pkgDir = (await _readPrivFile(_pgadminPkgFile))?.trim() ?? '';
  await _pgadminWriteUnit(port, pkgDir);
  await _serviceCtl('daemon-reload', 'pgadmin');
  await _serviceCtl('enable', 'pgadmin');
  await _serviceCtl('restart', 'pgadmin');

  await _pgadminExpose(config, port);
}

/// Reconfigure an installed pgAdmin: rewrite the unit (port) and re-apply the
/// nginx exposure. Credential changes are not re-applied (pgAdmin manages its
/// own users after install).
Future<void> _configurePgadmin(Map<String, dynamic> config) async {
  final port = _intField(config['port'], '5050');
  final pkgDir = (await _readPrivFile(_pgadminPkgFile))?.trim() ?? '';
  if (pkgDir.isEmpty) {
    throw Exception('pgAdmin is not installed (package dir unknown).');
  }
  await _pgadminWriteUnit(port, pkgDir);
  await _serviceCtl('daemon-reload', 'pgadmin');
  await _serviceCtl('restart', 'pgadmin');
  await _pgadminExpose(config, port);
}

Future<void> _pgadminWriteUnit(String port, String pkgDir) async {
  if (pkgDir.isEmpty) {
    throw Exception('Could not resolve the pgAdmin package directory.');
  }
  final unit = '''
[Unit]
Description=Gisila pgAdmin 4
After=network.target

[Service]
Type=simple
User=pgadmin
Group=pgadmin
WorkingDirectory=$pkgDir
ExecStart=$_pgadminVenv/bin/gunicorn --bind 127.0.0.1:$port --workers 1 --threads 25 --chdir $pkgDir pgAdmin4:app
Restart=always
RestartSec=5

NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=$_pgadminData
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

MemoryMax=512M
TasksMax=128
LimitNOFILE=4096

[Install]
WantedBy=multi-user.target
''';
  await _writeFileSudo(_pgadminUnit, unit);
}

/// Reverse-proxy pgAdmin at config['domain'] (when set), optionally with TLS.
Future<void> _pgadminExpose(Map<String, dynamic> config, String port) async {
  final domain = (config['domain'] as String? ?? '').trim();
  final confPath = '${_nginxSitesDir()}/gisila-pgadmin.conf';
  if (domain.isEmpty) {
    // No domain → ensure no stale vhost lingers.
    if (await _privFileExists(confPath)) {
      await _sudo('rm', ['-f', confPath], failOk: true);
      await _nginxReload();
    }
    return;
  }
  final host = AgentValidators.requireHostname(domain);
  final tls = config['tls'] == true || config['tls'] == 'true';

  // nginx vars are escaped (\$) so Dart leaves them for nginx; $host/$port are
  // Dart interpolations (the domain + bind port).
  final vhost = '''
# Managed by gisila-agent (pgadmin) — do not edit by hand.
server {
    listen 80;
    listen [::]:80;
    server_name $host;

    location /.well-known/acme-challenge/ {
        root /var/www/letsencrypt;
    }

    client_max_body_size 256m;

    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300;
        proxy_send_timeout 300;
    }

    access_log /var/log/nginx/gisila-pgadmin.access.log;
    error_log  /var/log/nginx/gisila-pgadmin.error.log;
}
''';
  await _writeFileSudo(confPath, vhost);
  await _sudo('nginx', ['-t'], failOk: true);
  await _nginxReload();
  if (tls) {
    try {
      await Applier().issueCertInstaller(host);
    } catch (e) {
      stderr.writeln('[agent] WARNING: pgAdmin TLS cert for "$host" failed — '
          'the HTTP vhost is live. Fix DNS / port 80 and reconfigure to retry. '
          '($e)');
    }
  }
}

String _unitName(String type) {
  // Registry handlers declare their own unit name.
  final handler = findServiceHandler(type);
  if (handler != null) return handler.unitName;
  return switch (type) {
      // Managed Redis/Memcached run as dedicated gisila-* units, never the
      // distro redis-server.service / memcached.service.
      'redis' => 'gisila-redis',
      'memcached' => 'gisila-memcached',
      'pgadmin' => 'gisila-pgadmin',
      _ => type,
    };
}

Future<void> _run(String exe, List<String> args, {bool failOk = false}) async {
  final result = await Process.run(exe, args);
  if (result.exitCode != 0 && !failOk) {
    throw Exception(
        '$exe ${args.join(' ')}: exit ${result.exitCode}\n${result.stderr}');
  }
}

/// Whether the agent is already running as root (uid 0).
///
/// When true we must NOT use `sudo`: the worker now launches the agent directly
/// as root, and many VPS / container hosts enforce the kernel-level
/// `no_new_privileges` flag which blocks `sudo` even for root with
/// "The 'no new privileges' flag is set, which prevents sudo from running as
/// root." Running the underlying command directly avoids that entirely.
final bool _isRoot = () {
  try {
    final r = Process.runSync('id', ['-u']);
    return r.exitCode == 0 && (r.stdout as String).trim() == '0';
  } catch (_) {
    return false;
  }
}();

/// Build a command list, prepending `sudo` only when not already root.
List<String> _priv(String exe, List<String> args) =>
    _isRoot ? [exe, ...args] : ['sudo', exe, ...args];

/// `postfix check`, through `sudo --non-interactive` when not root.
///
/// As root this used to run `postfix postfix check`, which always fails
/// ("unknown command: 'postfix'"), so mail sync aborted before restarting
/// the mail daemons on every root (AGENT_MODE=direct) install.
List<String> _postfixCheckCmd() => _isRoot
    ? const ['postfix', 'check']
    : const ['sudo', '--non-interactive', 'postfix', 'check'];

/// Run a privileged command — directly when root, otherwise via sudo.
Future<void> _sudo(String exe, List<String> args, {bool failOk = false}) {
  final cmd = _priv(exe, args);
  return _run(cmd.first, cmd.skip(1).toList(), failOk: failOk);
}

/// Install one or more apt packages non-interactively.
///
/// `DEBIAN_FRONTEND=noninteractive` plus the dpkg conffile flags prevent any
/// package from blocking on a debconf prompt — most importantly Postfix, whose
/// "General type of mail configuration" dialog would otherwise hang the whole
/// install (and therefore the mail sync) forever on a headless host.
Future<void> _aptInstall(List<String> packages) async {
  if (packages.contains('postfix')) {
    // Preseed Postfix so its installer never opens the interactive dialog.
    await _debconfSet('postfix postfix/main_mailer_type select Internet Site');
    await _debconfSet('postfix postfix/mailname string ${_systemMailname()}');
  }
  final cmd = _priv('sh', [
    '-c',
    'DEBIAN_FRONTEND=noninteractive apt-get -qq -y '
        '-o Dpkg::Options::=--force-confdef '
        '-o Dpkg::Options::=--force-confold '
        'install ${packages.join(' ')}',
  ]);
  await _run(cmd.first, cmd.skip(1).toList());
}

/// `apt-get update` with a noninteractive frontend (no TTY on agent hosts).
Future<void> _aptUpdate({bool failOk = false}) async {
  final cmd = _priv('sh', [
    '-c',
    'DEBIAN_FRONTEND=noninteractive apt-get update -qq',
  ]);
  await _run(cmd.first, cmd.skip(1).toList(), failOk: failOk);
}

/// Feed a single debconf selection line to `debconf-set-selections`.
Future<void> _debconfSet(String selection) async {
  final escaped = selection.replaceAll("'", r"'\''");
  final cmd = _priv('sh', ['-c', "echo '$escaped' | debconf-set-selections"]);
  await _run(cmd.first, cmd.skip(1).toList(), failOk: true);
}

/// The system mail name used to preseed Postfix. Falls back to the hostname.
String _systemMailname() {
  try {
    final r = Process.runSync('hostname', ['-f']);
    final name = (r.stdout as String).trim();
    if (r.exitCode == 0 && name.isNotEmpty) return name;
  } catch (_) {}
  try {
    final r = Process.runSync('hostname', []);
    final name = (r.stdout as String).trim();
    if (name.isNotEmpty) return name;
  } catch (_) {}
  return 'localhost';
}

/// Write [content] to a privileged [path] using `tee` (via sudo when needed).
Future<void> _writeFileSudo(String path, String content) async {
  final cmd = _priv('tee', [path]);
  final proc = await Process.start(cmd.first, cmd.skip(1).toList());
  proc.stdin.write(content);
  await proc.stdin.close();
  // tee echoes to stdout — drain it so the process can finish.
  await proc.stdout.drain<void>();
  final exit = await proc.exitCode;
  if (exit != 0) throw Exception('tee $path failed with exit $exit');
}

// ── Object storage (MinIO + S3-compatible buckets) ───────────────────────────
//
// Model B. Two responsibilities:
//   1. install/uninstall a self-hosted MinIO server (kind=minio providers).
//   2. provision/remove buckets + scoped access keys on any S3-compatible
//      endpoint via the MinIO client `mc` (kind=minio mints a dedicated user +
//      bucket-scoped policy; kind=external just creates the bucket with the
//      provider's own credentials).

const _minioBin = '/usr/local/bin/minio';
const _mcBin = '/usr/local/bin/mc';
const _minioEnvFile = '/etc/gisila/minio.env';
const _minioUnit = '/etc/systemd/system/gisila-minio.service';
const _minioUser = 'gisila-minio';

Future<void> _storage(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('Usage: gisila-agent storage '
        '<install-garage|uninstall-garage|start-garage|stop-garage|'
        'expose-garage|unexpose-garage|create-bucket|delete-bucket|'
        'install-minio|uninstall-minio|start-minio|stop-minio|'
        'expose-minio|unexpose-minio> [flags]');
    exitCode = 64;
    return;
  }
  final action = args.first;
  final r = _parse(args.sublist(1), (p) {
    // MinIO server install.
    p.addOption('data-dir', defaultsTo: '/var/lib/gisila/minio');
    p.addOption('port', defaultsTo: '9000');
    p.addOption('console-port', defaultsTo: '9001');
    p.addOption('root-user');
    p.addOption('root-secret');
    p.addFlag('purge', defaultsTo: false); // uninstall: also delete data dir
    // Public exposure (reverse-proxy MinIO at a hostname).
    p.addOption('hostname');
    p.addOption('console-hostname');
    p.addFlag('tls', defaultsTo: false);
    // Bucket provisioning (any S3 endpoint).
    p.addOption('kind', defaultsTo: 'minio'); // garage | minio | external
    p.addOption('region', defaultsTo: 'us-east-1');
    p.addOption('endpoint'); // S3 API endpoint of the admin connection
    p.addOption('access-key'); // admin/root key
    p.addOption('secret-key'); // admin/root secret
    p.addOption('bucket');
    p.addOption('scoped-access-key'); // scoped key to mint (minio only)
    p.addOption('scoped-secret-key');
    p.addFlag('public', defaultsTo: false); // anonymous read policy
  });

  switch (action) {
    case 'install-minio':
      await _minioInstall(
        dataDir: r['data-dir'] as String,
        port: r['port'] as String,
        consolePort: r['console-port'] as String,
        rootUser: r['root-user'] as String?,
        rootSecret: r['root-secret'] as String?,
      );
    case 'uninstall-minio':
      await _minioUninstall(
        dataDir: r['data-dir'] as String,
        purge: r['purge'] as bool,
      );
    case 'start-minio':
      await _serviceCtl('start', 'gisila-minio');
    case 'stop-minio':
      await _serviceCtl('stop', 'gisila-minio');
    case 'expose-minio':
      await _minioExpose(
        hostname: _req(r['hostname'] as String?, 'hostname'),
        apiPort: int.tryParse(r['port'] as String? ?? '9000') ?? 9000,
        consoleHostname: r['console-hostname'] as String?,
        consolePort: int.tryParse(r['console-port'] as String? ?? '9001') ?? 9001,
        tls: r['tls'] as bool,
      );
    case 'unexpose-minio':
      await Applier().removeMinioVhost();
    case 'install-garage':
      await _garageInstall(
        dataDir: r['data-dir'] as String,
        port: int.parse(r['port'] as String),
        adminKey: _req(r['root-user'] as String?, 'root-user'),
        adminSecret: _req(r['root-secret'] as String?, 'root-secret'),
      );
    case 'uninstall-garage':
      await _garageUninstall(
        dataDir: r['data-dir'] as String,
        purge: r['purge'] as bool,
      );
    case 'start-garage':
      await _serviceCtl('start', 'gisila-garage');
    case 'stop-garage':
      await _serviceCtl('stop', 'gisila-garage');
    case 'expose-garage':
      await _garageExpose(
        hostname: _req(r['hostname'] as String?, 'hostname'),
        apiPort: int.parse(r['port'] as String),
        tls: r['tls'] as bool,
      );
    case 'unexpose-garage':
      await Applier().removeGarageVhost();
    case 'create-bucket':
      await _bucketCreate(
        kind: r['kind'] as String,
        region: r['region'] as String,
        endpoint: _req(r['endpoint'] as String?, 'endpoint'),
        accessKey: _req(r['access-key'] as String?, 'access-key'),
        secretKey: _req(r['secret-key'] as String?, 'secret-key'),
        bucket: _req(r['bucket'] as String?, 'bucket'),
        scopedAccessKey: r['scoped-access-key'] as String?,
        scopedSecretKey: r['scoped-secret-key'] as String?,
        public: r['public'] as bool,
      );
    case 'delete-bucket':
      await _bucketDelete(
        kind: r['kind'] as String,
        region: r['region'] as String,
        endpoint: _req(r['endpoint'] as String?, 'endpoint'),
        accessKey: _req(r['access-key'] as String?, 'access-key'),
        secretKey: _req(r['secret-key'] as String?, 'secret-key'),
        bucket: _req(r['bucket'] as String?, 'bucket'),
        scopedAccessKey: r['scoped-access-key'] as String?,
      );
    default:
      throw ArgumentError('Unknown storage action: $action');
  }
}

String _req(String? v, String name) {
  if (v == null || v.trim().isEmpty) {
    throw ArgumentError('--$name is required');
  }
  return v.trim();
}

/// Host CPU architecture suffix used by MinIO's download URLs.
String _minioArch() {
  try {
    final m = (Process.runSync('uname', ['-m']).stdout as String).trim();
    if (m == 'aarch64' || m == 'arm64') return 'arm64';
    if (m == 'armv7l' || m == 'arm') return 'arm';
  } catch (_) {}
  return 'amd64';
}

/// The MinIO client `mc`, needed only for existing MinIO providers (user and
/// policy minting). MinIO stopped publishing community downloads (dl.min.io
/// answers 410), so it can't be fetched any more: hosts that ran MinIO
/// already have it.
Future<void> _ensureMc() async {
  if (await File(_mcBin).exists()) return;
  throw StateError('The MinIO client ($_mcBin) is missing and MinIO no longer '
      'publishes downloads. Install a Garage provider instead.');
}

Future<void> _minioInstall({
  required String dataDir,
  required String port,
  required String consolePort,
  String? rootUser,
  String? rootSecret,
}) async {
  if (rootUser == null || rootUser.isEmpty || rootSecret == null || rootSecret.isEmpty) {
    throw ArgumentError('--root-user and --root-secret are required');
  }
  // MinIO stopped publishing community downloads; only a host that already
  // has the binaries can (re)install it.
  if (!await File(_minioBin).exists()) {
    throw StateError('MinIO is no longer distributed (dl.min.io answers 410). '
        'Install a Garage provider instead.');
  }
  await _ensureMc();

  // Dedicated system user owning the data directory.
  await _sudo('useradd', ['-r', '-s', '/usr/sbin/nologin', _minioUser],
      failOk: true);
  await _sudo('mkdir', ['-p', dataDir]);
  await _sudo('chown', ['-R', '$_minioUser:$_minioUser', dataDir]);
  await _sudo('mkdir', ['-p', '/etc/gisila'], failOk: true);

  // Root credentials + server addresses live in an env file referenced by the
  // unit (mode 0640) so the secret never lands in the world-readable unit file.
  await _writeFileSudo(_minioEnvFile, '''
# Managed by gisila-agent — do not edit by hand.
MINIO_ROOT_USER=$rootUser
MINIO_ROOT_PASSWORD=$rootSecret
MINIO_VOLUMES=$dataDir
MINIO_OPTS=--address 127.0.0.1:$port --console-address 127.0.0.1:$consolePort
''');
  await _sudo('chmod', ['0640', _minioEnvFile], failOk: true);
  await _sudo('chown', ['root:root', _minioEnvFile], failOk: true);

  await _writeFileSudo(_minioUnit, '''
[Unit]
Description=Gisila MinIO object storage
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$_minioUser
Group=$_minioUser
EnvironmentFile=$_minioEnvFile
ExecStart=$_minioBin server \$MINIO_OPTS \$MINIO_VOLUMES
Restart=always
RestartSec=5
LimitNOFILE=65536

# ── Sandboxing ─────────────────────────────────────────────────
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=$dataDir
ProtectHome=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
''');
  await _sudo('systemctl', ['daemon-reload']);
  await _serviceCtl('enable', 'gisila-minio');
  await _serviceCtl('restart', 'gisila-minio');

  // Wait until the S3 API answers so the worker only marks the provider running
  // once buckets can actually be created.
  final endpoint = 'http://127.0.0.1:$port';
  await _waitForS3(endpoint);
  // Register the admin alias up front (best effort) so subsequent bucket ops
  // and a human running `mc` on the box both work.
  await _mc(['alias', 'set', 'gx', endpoint, rootUser, rootSecret],
      failOk: true);
  stdout.writeln('[agent] MinIO is up on $endpoint (console :$consolePort)');
}

/// Poll the MinIO health endpoint until it responds or the timeout elapses.
Future<void> _waitForS3(String endpoint) async {
  final url = '$endpoint/minio/health/ready';
  for (var i = 0; i < 30; i++) {
    final res = await Process.run('curl', ['-fsS', '-o', '/dev/null', url]);
    if (res.exitCode == 0) return;
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  stderr.writeln('[agent] warning: MinIO health check did not pass in time');
}

Future<void> _minioUninstall({
  required String dataDir,
  required bool purge,
}) async {
  await _serviceCtl('stop', 'gisila-minio');
  await _serviceCtl('disable', 'gisila-minio');
  await _sudo('rm', ['-f', _minioUnit], failOk: true);
  await _sudo('rm', ['-f', _minioEnvFile], failOk: true);
  await _sudo('systemctl', ['daemon-reload'], failOk: true);
  if (purge) {
    await _sudo('rm', ['-rf', dataDir], failOk: true);
  }
  // Binaries (minio, mc) are left in place — they are shared and harmless.
  // Drop the public reverse-proxy vhost too.
  await Applier().removeMinioVhost();
}

/// Reverse-proxy MinIO at [hostname] so its S3 API is reachable at a public URL
/// (MinIO itself only binds 127.0.0.1). When [consoleHostname] is set, a second
/// vhost fronts the web console on [consolePort] and MinIO's
/// MINIO_BROWSER_REDIRECT_URL is updated so console logins/redirects use that
/// host. With [tls], certbot obtains certs (`certonly`) and the vhost is
/// re-rendered with `listen 443 ssl` — the same pattern as app vhosts, so a
/// later expose does not wipe HTTPS. Idempotent.
Future<void> _minioExpose({
  required String hostname,
  required int apiPort,
  String? consoleHostname,
  int? consolePort,
  required bool tls,
}) async {
  final host = AgentValidators.requireHostname(hostname);
  final consoleHost =
      (consoleHostname != null && consoleHostname.trim().isNotEmpty)
          ? AgentValidators.requireHostname(consoleHostname)
          : null;
  final scheme = tls ? 'https' : 'http';

  // Point the console at its public URL so its post-login redirect and asset
  // base are correct behind the proxy. Changing this requires a MinIO restart.
  if (consoleHost != null) {
    await _minioSetBrowserRedirect('$scheme://$consoleHost');
  }

  Future<void> apply() => Applier().applyMinioVhost(
        hostname: host,
        apiPort: apiPort,
        consoleHostname: consoleHost,
        consolePort: consoleHost != null ? consolePort : null,
      );

  // HTTP vhost first so ACME HTTP-01 can complete. If certs already exist,
  // this pass already includes :443 (letsEncryptReady).
  await apply();

  // TLS is best-effort: the HTTP (port 80) vhost is already serving, so a failed
  // certificate (almost always a missing DNS A record or a blocked port 80)
  // must NOT undo the exposure. Report it clearly and let the operator fix DNS
  // and re-run expose to upgrade to HTTPS.
  final tlsFailures = <String>[];
  if (tls) {
    for (final h in [host, if (consoleHost != null) consoleHost]) {
      try {
        await Applier().issueCert(h);
      } catch (e) {
        tlsFailures.add(h);
        stderr.writeln('[agent] WARNING: could not obtain a TLS certificate for '
            '"$h". The HTTP vhost is live, but HTTPS is not. This is almost '
            'always because "$h" has no DNS A record pointing at this server, '
            'or port 80 is not reachable from the internet. Fix DNS, then save '
            'the Public URL again to retry. (certbot: $e)');
      }
    }
    // Re-render so newly issued certs get dedicated listen 443 ssl blocks.
    // Unlike certbot --nginx installer mode, this keeps the vhost owned by
    // gisila-agent — a later expose no longer wipes HTTPS.
    await apply();
  }

  if (tlsFailures.isEmpty) {
    stdout.writeln('[agent] MinIO exposed at $scheme://$host'
        '${consoleHost != null ? ' (console: $scheme://$consoleHost)' : ''}');
  } else {
    stdout.writeln('[agent] MinIO exposed over HTTP; TLS pending for: '
        '${tlsFailures.join(', ')} (DNS / port 80 not ready).');
  }
}

/// Set MINIO_BROWSER_REDIRECT_URL in the MinIO env file and restart the server.
/// Reads the existing file, replaces/inserts the key, writes it back.
Future<void> _minioSetBrowserRedirect(String url) async {
  final existing = await _readPrivFile(_minioEnvFile) ?? '';
  final lines = existing
      .split('\n')
      .where((l) => l.trim().isNotEmpty &&
          !l.startsWith('MINIO_BROWSER_REDIRECT_URL='))
      .toList()
    ..add('MINIO_BROWSER_REDIRECT_URL=$url');
  await _writeFileSudo(_minioEnvFile, '${lines.join('\n')}\n');
  await _sudo('chmod', ['0640', _minioEnvFile], failOk: true);
  await _serviceCtl('restart', 'gisila-minio');
}

/// Build a `MC_HOST_<alias>` URL embedding credentials, e.g.
/// `http://ACCESS:SECRET@127.0.0.1:9000`. Keys are URL-safe alphanumerics.
String _mcHostUrl(String endpoint, String accessKey, String secretKey) {
  final u = Uri.parse(endpoint);
  final creds = '${Uri.encodeComponent(accessKey)}:'
      '${Uri.encodeComponent(secretKey)}';
  return '${u.scheme}://$creds@${u.authority}';
}

/// Run an `mc` command against the admin alias `gx`. `mc` talks to the S3 API
/// over the network and needs no privileges, so it runs as the agent user with
/// credentials injected via the MC_HOST_gx environment variable.
/// Anonymous read of [bucket]'s objects by key: s3:GetObject only, no
/// s3:ListBucket (matches S3Client.setPublicRead for Garage).
String _publicReadPolicy(String bucket) => jsonEncode({
      'Version': '2012-10-17',
      'Statement': [
        {
          'Effect': 'Allow',
          'Principal': {'AWS': ['*']},
          'Action': ['s3:GetObject'],
          'Resource': ['arn:aws:s3:::$bucket/*'],
        }
      ],
    });

Future<ProcessResult> _mc(
  List<String> args, {
  String? endpoint,
  String? accessKey,
  String? secretKey,
  bool failOk = false,
}) async {
  final env = <String, String>{'MC_NO_COLOR': '1'};
  // The alias/set call carries explicit endpoint+creds as args; everything else
  // resolves `gx` via MC_HOST_gx.
  if (endpoint != null && accessKey != null && secretKey != null) {
    env['MC_HOST_gx'] = _mcHostUrl(endpoint, accessKey, secretKey);
  }
  final result = await Process.run(_mcBin, args, environment: env,
      includeParentEnvironment: true);
  if (result.exitCode != 0 && !failOk) {
    throw Exception('mc ${args.join(' ')}: exit ${result.exitCode}\n'
        '${result.stdout}\n${result.stderr}');
  }
  return result;
}

Future<void> _bucketCreate({
  required String kind,
  String region = 'us-east-1',
  required String endpoint,
  required String accessKey,
  required String secretKey,
  required String bucket,
  String? scopedAccessKey,
  String? scopedSecretKey,
  required bool public,
}) async {
  if (kind == 'garage') {
    await _garageBucketCreate(
      adminKey: accessKey,
      bucket: bucket,
      scopedAccessKey: _req(scopedAccessKey, 'scoped-access-key'),
      scopedSecretKey: _req(scopedSecretKey, 'scoped-secret-key'),
      public: public,
    );
    return;
  }
  if (kind != 'minio') {
    // External provider: plain S3 with the provider's own credentials.
    final s3 = S3Client(
        endpoint: endpoint,
        accessKey: accessKey,
        secretKey: secretKey,
        region: region);
    try {
      await s3.createBucket(bucket);
      if (public) {
        try {
          await s3.setPublicRead(bucket);
        } on S3Exception catch (e) {
          // R2 and others manage public access outside S3 policies.
          stderr.writeln('[agent] warning: could not make "$bucket" public: '
              "$e. Enable public access in the provider's dashboard.");
        }
      }
    } finally {
      s3.close();
    }
    stdout.writeln('[agent] bucket "$bucket" ready on $endpoint');
    return;
  }
  await _ensureMc();
  final c = {'endpoint': endpoint, 'accessKey': accessKey, 'secretKey': secretKey};

  // Create the bucket (idempotent).
  await _mc(['mb', '--ignore-existing', 'gx/$bucket'],
      endpoint: c['endpoint'], accessKey: c['accessKey'], secretKey: c['secretKey']);

  // Public buckets: anyone may read an object by its key, but not list the
  // bucket. mc's `download` preset also grants s3:ListBucket, which let
  // anyone enumerate every key and fetch each one.
  if (public) {
    final dir = await Directory.systemTemp.createTemp('gisila_anon_');
    try {
      final policyFile = File('${dir.path}/policy.json')
        ..writeAsStringSync(_publicReadPolicy(bucket));
      await _mc(['anonymous', 'set-json', policyFile.path, 'gx/$bucket'],
          endpoint: endpoint, accessKey: accessKey, secretKey: secretKey,
          failOk: true);
    } finally {
      await dir.delete(recursive: true);
    }
  }

  // MinIO: mint a dedicated user scoped to just this bucket. External providers
  // (R2/S3/B2) reuse the provider credentials — minting IAM users isn't
  // possible over plain S3, so the caller stores the provider creds as the
  // bucket creds.
  if (kind == 'minio' && scopedAccessKey != null && scopedSecretKey != null) {
    await _mc(['admin', 'user', 'add', 'gx', scopedAccessKey, scopedSecretKey],
        endpoint: endpoint, accessKey: accessKey, secretKey: secretKey);

    final policyName = 'gx-$bucket';
    final policyDoc = jsonEncode({
      'Version': '2012-10-17',
      'Statement': [
        {
          'Effect': 'Allow',
          'Action': ['s3:*'],
          'Resource': [
            'arn:aws:s3:::$bucket',
            'arn:aws:s3:::$bucket/*',
          ],
        }
      ],
    });
    final policyFile = '/tmp/gisila-policy-$bucket.json';
    await File(policyFile).writeAsString(policyDoc);
    await _mc(['admin', 'policy', 'create', 'gx', policyName, policyFile],
        endpoint: endpoint, accessKey: accessKey, secretKey: secretKey,
        failOk: true);
    // mc renamed `policy set` → `policy attach` across versions; try the new
    // form first, fall back to the old one so we work on either.
    final attached = await _mc(
        ['admin', 'policy', 'attach', 'gx', policyName, '--user', scopedAccessKey],
        endpoint: endpoint, accessKey: accessKey, secretKey: secretKey,
        failOk: true);
    if (attached.exitCode != 0) {
      await _mc(
          ['admin', 'policy', 'set', 'gx', policyName, 'user=$scopedAccessKey'],
          endpoint: endpoint, accessKey: accessKey, secretKey: secretKey);
    }
    try {
      await File(policyFile).delete();
    } catch (_) {}
  }
  stdout.writeln('[agent] bucket "$bucket" ready on $endpoint');
}

Future<void> _bucketDelete({
  required String kind,
  String region = 'us-east-1',
  required String endpoint,
  required String accessKey,
  required String secretKey,
  required String bucket,
  String? scopedAccessKey,
}) async {
  if (kind != 'minio') {
    final s3 = S3Client(
        endpoint: endpoint,
        accessKey: accessKey,
        secretKey: secretKey,
        region: region);
    try {
      if (kind == 'garage') {
        // Garage only deletes empty buckets, and its CLI doesn't empty them.
        // A create that failed part-way may not have granted the admin key
        // access yet; grant it so the bucket can still be emptied.
        if (await _garageOk(['bucket', 'info', bucket])) {
          await _garage(['bucket', 'allow', '--read', '--write', '--owner',
              bucket, '--key', accessKey]);
        }
        await s3.emptyBucket(bucket);
        await _garage(['bucket', 'delete', '--yes', bucket], failOk: true);
        if (scopedAccessKey != null && scopedAccessKey.isNotEmpty) {
          await _garage(['key', 'delete', '--yes', scopedAccessKey],
              failOk: true);
        }
      } else {
        await s3.deleteBucket(bucket);
      }
    } finally {
      s3.close();
    }
    stdout.writeln('[agent] bucket "$bucket" removed from $endpoint');
    return;
  }
  await _ensureMc();
  // Remove the bucket and all its objects.
  await _mc(['rb', '--force', 'gx/$bucket'],
      endpoint: endpoint, accessKey: accessKey, secretKey: secretKey,
      failOk: true);
  if (kind == 'minio') {
    final policyName = 'gx-$bucket';
    if (scopedAccessKey != null && scopedAccessKey.isNotEmpty) {
      await _mc(['admin', 'user', 'remove', 'gx', scopedAccessKey],
          endpoint: endpoint, accessKey: accessKey, secretKey: secretKey,
          failOk: true);
    }
    await _mc(['admin', 'policy', 'remove', 'gx', policyName],
        endpoint: endpoint, accessKey: accessKey, secretKey: secretKey,
        failOk: true);
  }
  stdout.writeln('[agent] bucket "$bucket" removed from $endpoint');
}

// ── Garage (self-hosted S3, replaces MinIO) ──────────────────────────────────
//
// A single-node Garage cluster: S3 API on --port, RPC on port+1 and the
// website endpoint (anonymous reads of public buckets) on port+2, all bound
// to 127.0.0.1. nginx publishes it (GarageNginxVhost). The panel's provider
// credentials become Garage's admin key (allowed to create buckets); each
// bucket gets its own imported key with access to that bucket only.

const _garageVersion = 'v2.5.0';
// Pinned: Garage publishes no checksums. Both match the binaries in the
// official dxflrs/garage:v2.5.0 images (amd64, arm64).
const _garageSha256 = {
  'x86_64':
      '2ff667286217cd73ebcb1c03af993822365000441dfe31a80cb64c5189a9dea8',
  'aarch64':
      '69b6040cef428b993500c17dd0d0c1240acf2f3f667b9b05ceba4b9660db4e8c',
};
const _garageBin = '/usr/local/bin/gisila-garage-$_garageVersion';
// Its own directory: the installer makes /etc/gisila 0750 gisila:gisila,
// which the gisila-garage user can't enter, so a config there is unreadable
// to the server ("Permission denied") and Garage never starts.
const _garageConfDir = '/etc/gisila-garage';
const _garageConf = '$_garageConfDir/garage.toml';
// Where releases up to 0.1.6 wrote it; read once for the RPC secret.
const _garageLegacyConf = '/etc/gisila/garage.toml';
const _garageUnit = '/etc/systemd/system/gisila-garage.service';
const _garageUser = 'gisila-garage';

/// Run the Garage CLI against the local node (root reads garage.toml for the
/// RPC secret). Returns stdout.
Future<String> _garage(List<String> args, {bool failOk = false}) async {
  final cmd = _priv(_garageBin, ['-c', _garageConf, ...args]);
  final r = await Process.run(cmd.first, cmd.skip(1).toList());
  if (r.exitCode != 0 && !failOk) {
    throw Exception('garage ${args.join(' ')}: exit ${r.exitCode}\n'
        '${r.stdout}\n${r.stderr}');
  }
  return r.exitCode == 0 ? r.stdout as String : '';
}

Future<bool> _garageOk(List<String> args) async {
  final cmd = _priv(_garageBin, ['-c', _garageConf, ...args]);
  final r = await Process.run(cmd.first, cmd.skip(1).toList());
  return r.exitCode == 0;
}

Future<void> _garageInstall({
  required String dataDir,
  required int port,
  required String adminKey,
  required String adminSecret,
}) async {
  final arch = (Process.runSync('uname', ['-m']).stdout as String).trim();
  final sha = _garageSha256[arch];
  if (sha == null) {
    throw StateError('Garage is not available for $arch (x86_64 and aarch64 '
        'are supported).');
  }
  if (!await File(_garageBin).exists()) {
    await Priv.ensureCmds(['curl', 'ca-certificates']);
    final tmp = '$_garageBin.download';
    await Builders.downloadVerified(
        'https://garagehq.deuxfleurs.fr/_releases/$_garageVersion/'
        '$arch-unknown-linux-musl/garage',
        tmp,
        sha);
    await _sudo('chmod', ['0755', tmp]);
    await _sudo('mv', [tmp, _garageBin]);
  }

  await _sudo('useradd', ['-r', '-s', '/usr/sbin/nologin', _garageUser],
      failOk: true);
  await _sudo('mkdir', ['-p', '$dataDir/meta', '$dataDir/data']);
  await _sudo('chown', ['-R', '$_garageUser:$_garageUser', dataDir]);
  await _sudo('chmod', ['0750', dataDir]);
  await _sudo('install', ['-d', '-o', 'root', '-g', _garageUser, '-m', '0750',
      _garageConfDir]);

  // Keep the RPC secret across reinstalls: the node's identity and data are
  // tied to it.
  final existing = await _readPrivFile(_garageConf) ??
      await _readPrivFile(_garageLegacyConf) ??
      '';
  final rpcSecret =
      RegExp(r'rpc_secret = "([0-9a-f]{64})"').firstMatch(existing)?.group(1) ??
          _randomHex(32);
  await _writeFileSudo(_garageConf, '''
# Managed by gisila-agent — do not edit by hand.
metadata_dir = "$dataDir/meta"
data_dir = "$dataDir/data"
db_engine = "lmdb"
replication_factor = 1

rpc_bind_addr = "127.0.0.1:${port + 1}"
rpc_public_addr = "127.0.0.1:${port + 1}"
rpc_secret = "$rpcSecret"

[s3_api]
s3_region = "us-east-1"
api_bind_addr = "127.0.0.1:$port"

[s3_web]
bind_addr = "127.0.0.1:${port + 2}"
root_domain = ".${GarageNginxVhost.webRootDomain}"
index = "index.html"
''');
  await _sudo('chown', ['root:$_garageUser', _garageConf]);
  await _sudo('chmod', ['0640', _garageConf]);
  await _sudo('rm', ['-f', _garageLegacyConf], failOk: true);

  await _writeFileSudo(_garageUnit, '''
[Unit]
Description=Gisila Garage object storage
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$_garageUser
Group=$_garageUser
ExecStart=$_garageBin -c $_garageConf server
Environment=RUST_LOG=garage=info
Restart=always
RestartSec=5
LimitNOFILE=65536

# ── Sandboxing ─────────────────────────────────────────────────
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=$dataDir
ProtectHome=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
''');
  await _sudo('systemctl', ['daemon-reload']);
  await _serviceCtl('enable', 'gisila-garage');
  await _serviceCtl('restart', 'gisila-garage');
  await _garageSetup(
      dataDir: dataDir, adminKey: adminKey, adminSecret: adminSecret);
  stdout.writeln('[agent] Garage $_garageVersion is up on 127.0.0.1:$port');
}

/// Once the server runs: give the single node a role (first start only) and
/// import the admin key. Idempotent.
Future<void> _garageSetup({
  required String dataDir,
  required String adminKey,
  required String adminSecret,
}) async {
  // Up when the CLI can reach the node over RPC.
  var up = false;
  for (var i = 0; i < 30 && !up; i++) {
    up = await _garageOk(['status']);
    if (!up) await Future<void>.delayed(const Duration(seconds: 1));
  }
  if (!up) throw StateError('Garage did not come up within 30s.');

  final status = await _garage(['status']);
  if (status.contains('NO ROLE ASSIGNED')) {
    final nodeId =
        (await _garage(['node', 'id', '-q'])).trim().split('@').first;
    await _garage([
      'layout', 'assign', '-z', 'dc1', '-c', _garageCapacity(dataDir), nodeId,
    ]);
    final layout = await _garage(['layout', 'show']);
    final current = int.tryParse(
            RegExp(r'[Cc]urrent cluster layout version:\s*(\d+)')
                    .firstMatch(layout)
                    ?.group(1) ??
                '') ??
        0;
    await _garage(['layout', 'apply', '--version', '${current + 1}']);
  }

  if (!await _garageOk(['key', 'info', adminKey])) {
    await _garage(
        ['key', 'import', '--yes', '-n', 'gisila-admin', adminKey, adminSecret]);
  }
  await _garage(['key', 'allow', '--create-bucket', adminKey]);
}

/// The node's capacity for the layout: the data filesystem's size. Garage
/// uses it to place data, not as a quota; with one node any value works.
String _garageCapacity(String dataDir) {
  try {
    final r = Process.runSync('df', ['-B1G', '--output=size', dataDir]);
    final gb = int.tryParse((r.stdout as String).split('\n')[1].trim());
    if (gb != null && gb > 0) return '${gb}G';
  } catch (_) {}
  return '100G';
}

String _randomHex(int bytes) {
  final rng = Random.secure();
  return [
    for (var i = 0; i < bytes; i++)
      rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

Future<void> _garageUninstall({
  required String dataDir,
  required bool purge,
}) async {
  await _serviceCtl('stop', 'gisila-garage');
  await _serviceCtl('disable', 'gisila-garage');
  await _sudo('rm', ['-f', _garageUnit], failOk: true);
  await _sudo('systemctl', ['daemon-reload'], failOk: true);
  if (purge) {
    await _sudo('rm', ['-rf', dataDir], failOk: true);
    await _sudo('rm', ['-rf', _garageConfDir], failOk: true);
    await _sudo('rm', ['-f', _garageLegacyConf], failOk: true);
  }
  await Applier().removeGarageVhost();
}

/// Publish Garage at [hostname] through nginx. TLS as for MinIO: best
/// effort, the HTTP vhost stays up if certbot fails.
Future<void> _garageExpose({
  required String hostname,
  required int apiPort,
  required bool tls,
}) async {
  final host = AgentValidators.requireHostname(hostname);
  Future<void> apply() => Applier()
      .applyGarageVhost(hostname: host, apiPort: apiPort, webPort: apiPort + 2);
  await apply();
  if (tls) {
    try {
      await Applier().issueCert(host);
      await apply();
    } catch (e) {
      stderr.writeln('[agent] WARNING: could not obtain a TLS certificate for '
          '"$host"; the HTTP vhost is live. Check its DNS A record and that '
          'port 80 is reachable, then save the Public URL again. ($e)');
      stdout.writeln('[agent] Garage exposed over HTTP; TLS pending for $host');
      return;
    }
  }
  stdout.writeln('[agent] Garage exposed at ${tls ? 'https' : 'http'}://$host');
}

/// Create [bucket] with a key that can use only it. Idempotent.
Future<void> _garageBucketCreate({
  required String adminKey,
  required String bucket,
  required String scopedAccessKey,
  required String scopedSecretKey,
  required bool public,
}) async {
  if (!await _garageOk(['bucket', 'info', bucket])) {
    await _garage(['bucket', 'create', bucket]);
  }
  // Garage never accepts a key ID twice, even after deleting it; the panel
  // mints a fresh one per bucket.
  if (!await _garageOk(['key', 'info', scopedAccessKey])) {
    await _garage(['key', 'import', '--yes', '-n', 'gisila-$bucket',
        scopedAccessKey, scopedSecretKey]);
  }
  // The admin key too, so the panel can empty the bucket before deleting it.
  for (final key in [scopedAccessKey, adminKey]) {
    await _garage(['bucket', 'allow', '--read', '--write', '--owner', bucket,
        '--key', key]);
  }
  // Website access = anonymous reads through the nginx vhost.
  await _garage(['bucket', 'website', public ? '--allow' : '--deny', bucket]);
  stdout.writeln('[agent] bucket "$bucket" ready on Garage');
}

// =============================================================================
// postgres subcommand
// =============================================================================

Future<void> _postgres(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('Usage: gisila-agent postgres <subcommand> [options]\n'
        'Subcommands: install-instance | uninstall-instance | '
        'start-instance | stop-instance | create-db | alter-role | drop-db | '
        'backup | restore');
    exitCode = 64;
    return;
  }

  final sub = args.first;
  final parser = ArgParser()
    ..addOption('version', abbr: 'v', help: 'Postgres major version (e.g. 16)')
    ..addOption('port', help: 'Port to run this instance on')
    ..addOption('db', help: 'Database name')
    ..addOption('role', help: 'Role / user name')
    ..addOption('password', help: 'Role password')
    ..addOption('extensions',
        help: 'Comma-separated extension names to CREATE EXTENSION')
    ..addOption('role-attrs',
        help: 'Comma-separated role attributes to grant (CREATEDB, '
            'CREATEROLE, REPLICATION, SUPERUSER, BYPASSRLS)')
    ..addOption('settings',
        help: 'JSON object of postgresql.conf settings to ALTER SYSTEM SET')
    ..addOption('output', help: 'Backup destination path (.sql.gz)')
    ..addOption('input', help: 'Backup source path to restore (.sql or .sql.gz)')
    ..addOption('scope', help: 'Backup scope: full | schema | data')
    ..addOption('domain', help: 'Public domain for TLS exposure')
    ..addOption('host',
        help: 'Export over TCP from a cluster on another host instead of the '
            'local socket. Requires --pguser and --password.')
    ..addOption('pguser', help: 'Login role to connect as when --host is set')
    ..addOption('sslmode', help: 'libpq sslmode for --host (default: prefer)');

  final opts = parser.parse(args.sublist(1));
  final version = int.tryParse(opts['version'] as String? ?? '');

  switch (sub) {
    case 'install-instance':
      if (version == null) throw ArgumentError('--version required');
      final port =
          int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgInstallInstance(version, port);

    case 'uninstall-instance':
      if (version == null) throw ArgumentError('--version required');
      await _pgUninstallInstance(version);

    case 'start-instance':
      if (version == null) throw ArgumentError('--version required');
      await _sudo('systemctl', ['start', 'postgresql@$version-main']);

    case 'stop-instance':
      if (version == null) throw ArgumentError('--version required');
      await _sudo('systemctl', ['stop', 'postgresql@$version-main']);

    case 'create-db':
      if (version == null) throw ArgumentError('--version required');
      final db = opts['db'] as String? ?? '';
      final role = opts['role'] as String? ?? '';
      final pass = opts['password'] as String? ?? '';
      if (db.isEmpty || role.isEmpty || pass.isEmpty) {
        throw ArgumentError('--db, --role and --password required');
      }
      final exts = (opts['extensions'] as String? ?? '')
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final attrs = (opts['role-attrs'] as String? ?? '')
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgCreateDatabase(version, port, db, role, pass, exts, attrs);

    case 'alter-role':
      if (version == null) throw ArgumentError('--version required');
      final role = opts['role'] as String? ?? '';
      if (role.isEmpty) throw ArgumentError('--role required');
      final attrs = (opts['role-attrs'] as String? ?? '')
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgAlterRole(version, port, role, attrs);

    case 'drop-db':
      if (version == null) throw ArgumentError('--version required');
      final db = opts['db'] as String? ?? '';
      final role = opts['role'] as String? ?? '';
      if (db.isEmpty || role.isEmpty) {
        throw ArgumentError('--db and --role required');
      }
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgDropDatabase(version, port, db, role);

    case 'ensure-monitor':
      if (version == null) throw ArgumentError('--version required');
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      final pass = opts['password'] as String? ?? '';
      if (pass.isEmpty) throw ArgumentError('--password required');
      await _pgEnsureMonitor(version, port, pass);

    case 'configure':
      if (version == null) throw ArgumentError('--version required');
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgConfigure(version, port, opts['settings'] as String? ?? '{}');

    case 'expose':
      if (version == null) throw ArgumentError('--version required');
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      final domain = opts['domain'] as String? ?? '';
      if (domain.isEmpty) throw ArgumentError('--domain required');
      await _pgExpose(version, port, domain);

    case 'unexpose':
      if (version == null) throw ArgumentError('--version required');
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgUnexpose(version, port);

    case 'backup':
      if (version == null) throw ArgumentError('--version required');
      final db = opts['db'] as String? ?? '';
      final output = opts['output'] as String? ?? '';
      if (db.isEmpty || output.isEmpty) {
        throw ArgumentError('--db and --output required');
      }
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgBackup(
        version,
        port,
        db,
        output,
        opts['scope'] as String? ?? 'full',
        host: opts['host'] as String?,
        pgUser: opts['pguser'] as String?,
        password: opts['password'] as String?,
        sslMode: opts['sslmode'] as String?,
      );

    case 'restore':
      if (version == null) throw ArgumentError('--version required');
      final db = opts['db'] as String? ?? '';
      final input = opts['input'] as String? ?? '';
      if (db.isEmpty || input.isEmpty) {
        throw ArgumentError('--db and --input required');
      }
      final port = int.tryParse(opts['port'] as String? ?? '') ?? (5400 + version);
      await _pgRestore(version, port, db, input);

    default:
      throw ArgumentError('Unknown postgres subcommand: $sub');
  }
}

/// Install PostgreSQL from the official pgdg apt repository.
Future<void> _pgInstallInstance(int version, int port) async {
  // 1. Add pgdg repo if the signing key is missing.
  await Priv.ensureCmds(['curl', 'gpg', 'ca-certificates']);
  final keyFile = File('/etc/apt/keyrings/pgdg.gpg');
  if (!keyFile.existsSync()) {
    await _sudo('mkdir', ['-p', '/etc/apt/keyrings']);
    // Download and de-armour the pgdg signing key.
    final keyResult = await Process.run('curl', [
      '-fsSL',
      'https://www.postgresql.org/media/keys/ACCC4CF8.asc',
    ]);
    if (keyResult.exitCode != 0) {
      throw Exception('Failed to download pgdg key: ${keyResult.stderr}');
    }
    // gpg --dearmor writes binary to stdout; pipe into the keyring file.
    final gpgCmd =
        _priv('gpg', ['--dearmor', '-o', '/etc/apt/keyrings/pgdg.gpg']);
    final gpgProc =
        await Process.start(gpgCmd.first, gpgCmd.skip(1).toList());
    gpgProc.stdin.write(keyResult.stdout);
    await gpgProc.stdin.close();
    await gpgProc.stdout.drain<void>();
    final gpgExit = await gpgProc.exitCode;
    if (gpgExit != 0) throw Exception('gpg --dearmor failed');
  }

  // 2. Add pgdg source list.
  final sourceFile = File('/etc/apt/sources.list.d/pgdg.list');
  if (!sourceFile.existsSync()) {
    // Prefer /etc/os-release over lsb_release (often missing on minimal images).
    final os = await Priv.aptOsTarget();
    await _writeFileSudo(
        '/etc/apt/sources.list.d/pgdg.list',
        'deb [signed-by=/etc/apt/keyrings/pgdg.gpg] '
            'https://apt.postgresql.org/pub/repos/apt ${os.codename}-pgdg main\n');
  }

  await _aptUpdate();
  await _aptInstall(['postgresql-$version']);

  // 3. Ensure the "$version/main" cluster exists.
  //
  // Installing the apt package does NOT reliably auto-create a cluster (e.g.
  // when other PostgreSQL versions are already present on the host — only the
  // first-installed version gets a "main" cluster). The systemd unit
  // `postgresql@$version-main.service` carries
  // `AssertPathExists=/etc/postgresql/$version/main/postgresql.conf`, so it
  // aborts with "Assertion failed on job" when the cluster is missing.
  // Create it explicitly on the requested port. Without `--start`,
  // pg_createcluster only lays down the config; the systemctl restart below
  // brings it online.
  final confPath = '/etc/postgresql/$version/main/postgresql.conf';
  if (!File(confPath).existsSync()) {
    await _sudo('pg_createcluster', ['$version', 'main', '-p', '$port']);
  }

  // 4. Configure port in postgresql.conf (enforce it even if the cluster
  // already existed on a different port).
  final conf = File(confPath);
  if (conf.existsSync()) {
    var content = await conf.readAsString();
    // Replace or append the port line.
    if (content.contains(RegExp(r'^port\s*=', multiLine: true))) {
      content = content.replaceAll(
          RegExp(r'^port\s*=.*$', multiLine: true), 'port = $port');
    } else {
      content += '\nport = $port\n';
    }
    await _writeFileSudo(confPath, content);
  }

  // 5. Enable + start the versioned service unit.
  await _sudo('systemctl', ['enable', 'postgresql@$version-main']);
  await _sudo('systemctl', ['restart', 'postgresql@$version-main']);
}

Future<void> _pgUninstallInstance(int version) async {
  await _sudo('systemctl', ['stop', 'postgresql@$version-main'], failOk: true);
  await _sudo('systemctl', ['disable', 'postgresql@$version-main'],
      failOk: true);
  await _sudo('sh', [
    '-c',
    'DEBIAN_FRONTEND=noninteractive apt-get -qq -y remove --purge postgresql-$version',
  ], failOk: true);
  await _sudo(
      'rm', ['-rf', '/etc/postgresql/$version', '/var/lib/postgresql/$version'],
      failOk: true);
}

/// Create a Postgres role + database and optionally install extensions.
/// The role attributes the panel allows an operator to toggle on a database
/// user. LOGIN is always granted separately (these roles must be able to
/// connect). Order is fixed so the generated clause is deterministic.
const _pgRoleAttributes = <String>[
  'CREATEDB',
  'CREATEROLE',
  'REPLICATION',
  'SUPERUSER',
  'BYPASSRLS',
];

/// Build a fully-explicit role-attribute clause from [requested]. Every
/// whitelisted attribute is emitted as either its positive (`CREATEDB`) or
/// negative (`NOCREATEDB`) form, so applying the clause via `ALTER ROLE` also
/// REVOKES anything no longer requested — letting the panel toggle attributes
/// freely. Unknown attributes are rejected (these names are interpolated into
/// SQL, so the whitelist is also the injection guard).
String _pgRoleAttrClause(Iterable<String> requested) {
  final want = requested.map((e) => e.trim().toUpperCase()).toSet();
  final unknown = want.difference(_pgRoleAttributes.toSet());
  if (unknown.isNotEmpty) {
    throw ArgumentError('Unknown role attribute(s): ${unknown.join(', ')}. '
        'Allowed: ${_pgRoleAttributes.join(', ')}');
  }
  return _pgRoleAttributes
      .map((a) => want.contains(a) ? a : 'NO$a')
      .join(' ');
}

Future<void> _pgCreateDatabase(
  int version,
  int port,
  String dbName,
  String role,
  String password,
  List<String> extensions,
  List<String> roleAttributes,
) async {
  // Use `psql -p <port>` for the correct instance.
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';

  Future<void> sql(String statement) =>
      _runAs('postgres', [pgBin, '-p', '$port', '-c', statement]);

  // Idempotent role creation. Apply the requested attributes on both branches
  // so a pre-existing role is reconciled to the desired permissions too.
  final attrClause = _pgRoleAttrClause(roleAttributes);
  await sql("DO \$\$ BEGIN "
      "IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$role') THEN "
      "CREATE ROLE $role WITH LOGIN $attrClause PASSWORD '$password'; "
      "ELSE "
      "ALTER ROLE $role WITH LOGIN $attrClause; "
      "END IF; END \$\$;");
  // Idempotent database creation. CREATE DATABASE can't run inside a DO block,
  // and `\gexec` is a psql meta-command that psql only honors from a script or
  // stdin — not via `-c` (which parses its argument as pure SQL) — so check for
  // the database first, then create it only if absent.
  final exists = await _runAsCapture('postgres', [
    pgBin,
    '-p',
    '$port',
    '-tAc',
    "SELECT 1 FROM pg_database WHERE datname = '$dbName'",
  ]);
  if (exists != '1') {
    await sql('CREATE DATABASE $dbName OWNER $role;');
  }

  // Grant all privileges.
  await sql("GRANT ALL PRIVILEGES ON DATABASE $dbName TO $role;");

  // Install extensions (must connect to the target db).
  for (final ext in extensions) {
    await _runAs('postgres', [
      pgBin,
      '-p',
      '$port',
      '-d',
      dbName,
      '-c',
      'CREATE EXTENSION IF NOT EXISTS "$ext";',
    ]);
  }
}

/// Apply role attributes to an existing database role via `ALTER ROLE`.
/// [_pgRoleAttrClause] emits every whitelisted attribute explicitly, so this
/// both grants newly-requested attributes and revokes ones that were dropped.
/// LOGIN is re-asserted so the app user always keeps the ability to connect.
Future<void> _pgAlterRole(
  int version,
  int port,
  String role,
  List<String> roleAttributes,
) async {
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';
  final attrClause = _pgRoleAttrClause(roleAttributes);
  await _runAs('postgres',
      [pgBin, '-p', '$port', '-c', 'ALTER ROLE $role WITH LOGIN $attrClause;']);
}

/// Create or update the read-only `gisila_monitor` role used by the panel to
/// read pg_stat_* metrics. Idempotent. The password is always alphanumeric
/// (panel-generated) so it is safe to embed in the SQL literal.
Future<void> _pgEnsureMonitor(int version, int port, String password) async {
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';
  Future<void> sql(String statement) =>
      _runAs('postgres', [pgBin, '-p', '$port', '-c', statement]);

  await sql("DO \$\$ BEGIN "
      "IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'gisila_monitor') THEN "
      "ALTER ROLE gisila_monitor WITH LOGIN PASSWORD '$password'; "
      "ELSE "
      "CREATE ROLE gisila_monitor WITH LOGIN PASSWORD '$password'; "
      "END IF; END \$\$;");
  // pg_monitor (PG 10+) grants read access to pg_stat_* views.
  await sql('GRANT pg_monitor TO gisila_monitor;');
}

/// Apply tunable settings via `ALTER SYSTEM SET` then restart the cluster so
/// restart-only settings (max_connections, shared_buffers, …) take effect.
Future<void> _pgConfigure(int version, int port, String settingsJson) async {
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';
  final settings = jsonDecode(settingsJson) as Map<String, dynamic>;
  final keyRe = RegExp(r'^[a-z_][a-z0-9_]*$');

  Future<void> sql(String statement) =>
      _runAs('postgres', [pgBin, '-p', '$port', '-c', statement]);

  for (final entry in settings.entries) {
    final key = entry.key;
    if (!keyRe.hasMatch(key)) {
      throw ArgumentError('Invalid setting key: $key');
    }
    final value = entry.value?.toString() ?? '';
    if (value.contains("'") || value.contains(r'\')) {
      throw ArgumentError('Invalid value for $key');
    }
    if (value.isEmpty) {
      await sql('ALTER SYSTEM RESET $key;');
    } else {
      await sql("ALTER SYSTEM SET $key = '$value';");
    }
  }

  await _sudo('systemctl', ['restart', 'postgresql@$version-main']);
}

/// Expose a Postgres cluster to the public internet over TLS.
///
/// Obtains a Let's Encrypt cert for [domain] FIRST — if that fails (DNS not
/// pointing here / port 80 blocked) nothing else changes, so we never expose an
/// unencrypted database. Then: installs the cert where postgres can read it
/// (+ a renewal deploy hook), enables `ssl` and `listen_addresses='*'` via
/// ALTER SYSTEM, adds an SSL-only `hostssl` pg_hba rule, opens the firewall, and
/// restarts the cluster.
Future<void> _pgExpose(int version, int port, String domain) async {
  final host = AgentValidators.requireHostname(domain);

  // 1. Certificate (mandatory — a public DB must be TLS-protected).
  await Applier().issueCert(host);

  // 2. Make the cert readable by the postgres user + keep it fresh on renewal.
  final dest = '/etc/gisila/pg-tls/$version';
  await _pgInstallCert(version, host, dest);

  // 3. Enable TLS + listen on all interfaces.
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';
  Future<void> sql(String s) =>
      _runAs('postgres', [pgBin, '-p', '$port', '-c', s]);
  await sql("ALTER SYSTEM SET listen_addresses = '*';");
  await sql("ALTER SYSTEM SET ssl = 'on';");
  await sql("ALTER SYSTEM SET ssl_cert_file = '$dest/fullchain.pem';");
  await sql("ALTER SYSTEM SET ssl_key_file = '$dest/privkey.pem';");

  // 4. SSL-only external access in pg_hba.
  await _pgHbaSetPublic(version, true);

  // 5. Firewall + restart (listen_addresses/ssl require a restart).
  await _ufwAllow(port);
  await _sudo('systemctl', ['restart', 'postgresql@$version-main']);
  stdout.writeln('[agent] Postgres $version exposed at $host:$port (sslmode=verify-full)');
}

/// Revert a cluster to localhost-only (private). Keeps `ssl=on` (harmless for
/// local connections) but removes the public listener, hba rule, firewall hole
/// and renewal hook.
Future<void> _pgUnexpose(int version, int port) async {
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';
  await _runAs('postgres',
      [pgBin, '-p', '$port', '-c', "ALTER SYSTEM SET listen_addresses = 'localhost';"]);
  await _pgHbaSetPublic(version, false);
  await _ufwDeny(port);
  await _sudo(
      'rm',
      ['-f', '/etc/letsencrypt/renewal-hooks/deploy/gisila-pg-$version.sh'],
      failOk: true);
  await _sudo('systemctl', ['restart', 'postgresql@$version-main']);
  stdout.writeln('[agent] Postgres $version is private again (localhost only)');
}

/// Copy the live LE cert for [domain] into [dest] (postgres-owned, key 0600)
/// and install a certbot renewal deploy hook that re-copies + reloads on renew.
Future<void> _pgInstallCert(int version, String domain, String dest) async {
  await _sudo('mkdir', ['-p', dest]);
  final live = '/etc/letsencrypt/live/$domain';
  await _sudo('cp', ['$live/fullchain.pem', '$dest/fullchain.pem']);
  await _sudo('cp', ['$live/privkey.pem', '$dest/privkey.pem']);
  await _sudo('chown', ['-R', 'postgres:postgres', dest]);
  await _sudo('chmod', ['600', '$dest/privkey.pem']);
  await _sudo('chmod', ['644', '$dest/fullchain.pem']);

  await _sudo('mkdir', ['-p', '/etc/letsencrypt/renewal-hooks/deploy']);
  final hook = '/etc/letsencrypt/renewal-hooks/deploy/gisila-pg-$version.sh';
  // Dart interpolates $domain/$version/$dest; \$ stays literal for the shell.
  await _writeFileSudo(hook, '''#!/bin/sh
set -e
D="$domain"
DEST="$dest"
mkdir -p "\$DEST"
cp "/etc/letsencrypt/live/\$D/fullchain.pem" "\$DEST/fullchain.pem"
cp "/etc/letsencrypt/live/\$D/privkey.pem" "\$DEST/privkey.pem"
chown -R postgres:postgres "\$DEST"
chmod 600 "\$DEST/privkey.pem"
chmod 644 "\$DEST/fullchain.pem"
systemctl reload postgresql@$version-main || true
''');
  await _sudo('chmod', ['755', hook]);
}

/// Add or remove the gisila-managed SSL-only access block in pg_hba.conf.
Future<void> _pgHbaSetPublic(int version, bool enable) async {
  final path = '/etc/postgresql/$version/main/pg_hba.conf';
  final content = await _readPrivFile(path) ?? '';
  const begin = '# BEGIN gisila-public';
  const end = '# END gisila-public';

  // Strip any existing managed block first (idempotent).
  final out = <String>[];
  var skip = false;
  for (final l in content.split('\n')) {
    if (l.trim() == begin) {
      skip = true;
      continue;
    }
    if (l.trim() == end) {
      skip = false;
      continue;
    }
    if (!skip) out.add(l);
  }
  var newContent = out.join('\n');
  if (enable) {
    if (!newContent.endsWith('\n')) newContent += '\n';
    newContent += '$begin\n'
        '# Managed by gisila-agent — public, SSL-only (do not edit by hand).\n'
        'hostssl all all 0.0.0.0/0 scram-sha-256\n'
        'hostssl all all ::/0 scram-sha-256\n'
        '$end\n';
  }
  await _writeFileSudo(path, newContent);
  await _sudo('chown', ['postgres:postgres', path], failOk: true);
  await _sudo('chmod', ['640', path], failOk: true);
}

/// Open a TCP port on the host firewall (no-op when ufw is absent).
///
/// Delegates to `Priv.ufwAllow`/`Priv.ufwDeny` — the single implementation
/// shared with MongoDB and App `tcp` exposure — rather than keeping a second
/// copy here, so the SSH-port safety net in [Priv.ufwDeny] (see its doc
/// comment) always applies regardless of which caller triggers a firewall
/// change.
Future<void> _ufwAllow(int port) => Priv.ufwAllow(port);

/// Close a previously-opened TCP port on the host firewall.
Future<void> _ufwDeny(int port) => Priv.ufwDeny(port);

Future<void> _pgDropDatabase(
    int version, int port, String dbName, String role) async {
  final pgBin = '/usr/lib/postgresql/$version/bin/psql';

  Future<void> sql(String statement) =>
      _runAs('postgres', [pgBin, '-p', '$port', '-c', statement]);

  // Terminate active connections then drop.
  await sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
      "WHERE datname = '$dbName' AND pid <> pg_backend_pid();");
  await sql("DROP DATABASE IF EXISTS $dbName;");
  await sql("DROP ROLE IF EXISTS $role;");
}

/// Base directory for database backup artifacts. Owned by the unprivileged
/// `gisila` user so the API process can stream files for download and write
/// uploaded files for restore, while the root agent writes the dumps.
const _pgBackupBaseDir = '/var/lib/gisila/backups';
const _gisilaUser = 'gisila';

/// Single-quote a string for safe embedding in a `bash -c` command line.
String _shq(String s) => "'${s.replaceAll("'", r"'\''")}'";

/// Run [db]'s `pg_dump` (scoped by [scope]) through gzip into [output].
///
/// Two connection modes. Without [host] the dump goes over this host's local
/// socket: the redirect runs in the root shell (so it can write into the
/// gisila-owned backups tree) while only `pg_dump` drops to the `postgres` user
/// for peer auth. With [host] it connects over TCP as [pgUser] instead, which is
/// the only way to export a cluster that lives on another machine — there is no
/// socket and no local `postgres` role to be here. TCP mode needs no privilege
/// drop, since authentication is by password rather than by uid.
///
/// `set -o pipefail` ensures a pg_dump failure isn't masked by gzip's success.
/// Prints `{"sizeBytes": N}` on success.
Future<void> _pgBackup(
  int version,
  int port,
  String dbName,
  String output,
  String scope, {
  String? host,
  String? pgUser,
  String? password,
  String? sslMode,
}) async {
  final dir = File(output).parent.path;
  await _sudo('mkdir', ['-p', dir]);

  final scopeFlag = switch (scope) {
    'schema' => '--schema-only ',
    'data' => '--data-only ',
    _ => '',
  };
  final remote = (host ?? '').trim();

  String inner;
  Directory? passDir;
  if (remote.isEmpty) {
    final pgDump = '/usr/lib/postgresql/$version/bin/pg_dump';
    final dropTo = _isRoot ? 'runuser -u postgres -- ' : 'sudo -u postgres ';
    inner = 'set -o pipefail; '
        '$dropTo$pgDump -p $port ${scopeFlag}-d ${_shq(dbName)} '
        '| gzip -c > ${_shq(output)}';
  } else {
    final user = (pgUser ?? '').trim();
    if (user.isEmpty) {
      throw ArgumentError('--pguser is required with --host');
    }
    final pgDump = await _pgDumpBinary(version);
    // Authenticate through a 0600 password file rather than PGPASSWORD: the
    // env of a sudo'd child is not preserved, and anything on the command line
    // is world-readable in `ps` for the life of the dump.
    passDir = await Directory.systemTemp.createTemp('gisila-pgpass-');
    final passFile = File('${passDir.path}/pgpass');
    await passFile.writeAsString(
      '${_pgPassEscape(remote)}:$port:*:${_pgPassEscape(user)}:'
      '${_pgPassEscape(password ?? '')}\n',
    );
    await _run('chmod', ['600', passFile.path], failOk: true);
    inner = 'set -o pipefail; '
        'PGPASSFILE=${_shq(passFile.path)} '
        'PGSSLMODE=${_shq((sslMode ?? '').trim().isEmpty ? 'prefer' : sslMode!.trim())} '
        '$pgDump -h ${_shq(remote)} -p $port -U ${_shq(user)} '
        '--no-password ${scopeFlag}-d ${_shq(dbName)} '
        '| gzip -c > ${_shq(output)}';
  }

  try {
    final cmd = _priv('bash', ['-c', inner]);
    final res = await Process.run(cmd.first, cmd.skip(1).toList());
    if (res.exitCode != 0) {
      throw Exception('pg_dump failed (${res.exitCode}): ${res.stderr}'.trim());
    }
  } finally {
    if (passDir != null) {
      try {
        await passDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  // Hand the whole tree to gisila so the API can read it for downloads.
  await _sudo('chown', ['-R', '$_gisilaUser:$_gisilaUser', _pgBackupBaseDir],
      failOk: true);
  await _sudo('chmod', ['640', output], failOk: true);

  final size = await File(output).length();
  stdout.writeln(jsonEncode({'sizeBytes': size}));
}

/// Escape a field for a libpq password file, where `:` and `\` are special.
String _pgPassEscape(String s) =>
    s.replaceAll(r'\', r'\\').replaceAll(':', r'\:');

/// Pick a `pg_dump` able to dump a server of major [version].
///
/// pg_dump refuses to read a server newer than itself, so an exact match is
/// preferred and the newest installed build is the fallback — never an older
/// one just because its version number matches something. A cluster on another
/// host can be any version, including one with no local package at all, in
/// which case we defer to whatever `pg_dump` is on PATH and let its own error
/// explain the mismatch.
Future<String> _pgDumpBinary(int version) async {
  final exact = '/usr/lib/postgresql/$version/bin/pg_dump';
  if (await File(exact).exists()) return exact;

  final root = Directory('/usr/lib/postgresql');
  final installed = <int>[];
  if (await root.exists()) {
    await for (final entry in root.list(followLinks: false)) {
      final major = int.tryParse(entry.path.split('/').last);
      if (major == null) continue;
      if (await File('/usr/lib/postgresql/$major/bin/pg_dump').exists()) {
        installed.add(major);
      }
    }
  }
  if (installed.isEmpty) return 'pg_dump';
  installed.sort();
  return '/usr/lib/postgresql/${installed.last}/bin/pg_dump';
}

/// Restore [db] from a plain-SQL dump at [input] (`.sql` or `.sql.gz`).
///
/// Best-effort (ON_ERROR_STOP=0) so a full dump applied over an existing schema
/// still loads what it can; corruption is caught by pipefail on the decompressor.
Future<void> _pgRestore(
    int version, int port, String dbName, String input) async {
  if (!await File(input).exists()) {
    throw Exception('Restore source not found: $input');
  }
  // Root reads the file into the database, so only a backup the panel made
  // (under the backup dir, symlinks resolved) may be restored, never an
  // arbitrary path.
  final real = File(input).resolveSymbolicLinksSync();
  final allowed = {
    _pgBackupBaseDir,
    if (Platform.environment['GISILA_BACKUP_DIR'] case final dir?
        when dir.startsWith('/'))
      dir,
  };
  if (!allowed.any((dir) => real.startsWith('$dir/'))) {
    throw ArgumentError('Restore source must be a backup under '
        '${allowed.join(' or ')}: $input');
  }
  final psql = '/usr/lib/postgresql/$version/bin/psql';
  final dropTo = _isRoot ? 'runuser -u postgres -- ' : 'sudo -u postgres ';
  final decompress = input.endsWith('.gz') ? 'gunzip -c' : 'cat';

  final inner = 'set -o pipefail; '
      '$decompress ${_shq(real)} '
      '| $dropTo$psql -p $port -v ON_ERROR_STOP=0 -d ${_shq(dbName)}';
  final cmd = _priv('bash', ['-c', inner]);
  final res = await Process.run(cmd.first, cmd.skip(1).toList());
  if (res.exitCode != 0) {
    throw Exception('restore failed (${res.exitCode}): ${res.stderr}'.trim());
  }
}

/// Run a command as a different system user.
///
/// When already root we use `runuser -u <user> --` (util-linux) instead of
/// `sudo -u`: it drops privileges without invoking sudo, so it works even on
/// hosts that enforce the kernel `no_new_privileges` flag. When not root we
/// fall back to `sudo -u <user>`.
Future<void> _runAs(String user, List<String> command) async {
  final invocation = _isRoot
      ? ['runuser', '-u', user, '--', ...command]
      : ['sudo', '-u', user, ...command];
  final result =
      await Process.run(invocation.first, invocation.skip(1).toList());
  if (result.exitCode != 0) {
    throw Exception(
        '${command.first} exited ${result.exitCode}: ${result.stderr}');
  }
}

/// Like [_runAs] but returns stdout (trimmed). Throws on non-zero exit.
Future<String> _runAsCapture(String user, List<String> command) async {
  final invocation = _isRoot
      ? ['runuser', '-u', user, '--', ...command]
      : ['sudo', '-u', user, ...command];
  final result =
      await Process.run(invocation.first, invocation.skip(1).toList());
  if (result.exitCode != 0) {
    throw Exception(
        '${command.first} exited ${result.exitCode}: ${result.stderr}');
  }
  return (result.stdout as String).trim();
}

// =============================================================================
// python subcommand — pyenv version management
// =============================================================================

const _pyenvRoot = '/opt/pyenv';

Future<void> _pythonCmd(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('Usage: gisila-agent python <subcommand>\n'
        'Subcommands: install | uninstall | list | list-available');
    exitCode = 64;
    return;
  }

  final sub = args.first;

  switch (sub) {
    case 'install':
      final parser = ArgParser()
        ..addOption('version', abbr: 'v', mandatory: true);
      final opts = parser.parse(args.sublist(1));
      await _pyenvEnsureInstalled();
      await _pyenvInstallVersion(opts['version'] as String);

    case 'uninstall':
      final parser = ArgParser()
        ..addOption('version', abbr: 'v', mandatory: true);
      final opts = parser.parse(args.sublist(1));
      await _pyenvUninstallVersion(opts['version'] as String);

    case 'list':
      await _pyenvList();

    case 'list-available':
      await _pyenvListAvailable();

    default:
      throw ArgumentError('Unknown python subcommand: $sub');
  }
}

/// Bootstrap pyenv at [_pyenvRoot] if not present.
Future<void> _pyenvEnsureInstalled() async {
  if (Directory('$_pyenvRoot/bin').existsSync()) return;
  stdout.writeln('Installing pyenv at $_pyenvRoot…');
  await Priv.ensureCmds(['git', 'ca-certificates', 'make', 'curl']);
  await _run('git', [
    'clone',
    '--depth',
    '1',
    '--branch',
    Builders.pyenvTag,
    'https://github.com/pyenv/pyenv.git',
    _pyenvRoot,
  ]);
  final head =
      await Process.run('git', ['-C', _pyenvRoot, 'rev-parse', 'HEAD']);
  if ((head.stdout as String).trim() != Builders.pyenvCommit) {
    await _run('rm', ['-rf', _pyenvRoot], failOk: true);
    throw StateError('pyenv ${Builders.pyenvTag} is not at the expected '
        'commit; not installing it.');
  }
  // Compile the bash extension for speed (optional, failures are OK).
  await _run('bash', ['-c', 'cd $_pyenvRoot && src/configure && make -C src'],
      failOk: true);
  stdout.writeln('pyenv installed.');
}

/// Install a specific Python version.
Future<void> _pyenvInstallVersion(String version) async {
  final versionDir = '$_pyenvRoot/versions/$version';
  if (Directory(versionDir).existsSync()) {
    stdout.writeln('Python $version already installed at $versionDir.');
    return;
  }
  stdout.writeln('Installing Python $version via pyenv…');
  final env = {
    ...Platform.environment,
    'PYENV_ROOT': _pyenvRoot,
    'PATH':
        '$_pyenvRoot/bin:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}',
  };
  // pyenv needs build deps + git/curl on minimal Debian/Ubuntu images.
  await _aptUpdate(failOk: true);
  await _aptInstall([
    'git',
    'build-essential',
    'libssl-dev',
    'zlib1g-dev',
    'libbz2-dev',
    'libreadline-dev',
    'libsqlite3-dev',
    'libncursesw5-dev',
    'xz-utils',
    'tk-dev',
    'libxml2-dev',
    'libxmlsec1-dev',
    'libffi-dev',
    'liblzma-dev',
    'curl',
    'ca-certificates',
  ]);
  final result = await Process.run(
    '$_pyenvRoot/bin/pyenv',
    ['install', version],
    environment: env,
  );
  stdout.write(result.stdout);
  if (result.exitCode != 0) {
    throw Exception('pyenv install $version failed: ${result.stderr}');
  }
  stdout.writeln('Python $version installed.');
}

Future<void> _pyenvUninstallVersion(String version) async {
  final env = {
    ...Platform.environment,
    'PYENV_ROOT': _pyenvRoot,
    'PATH':
        '$_pyenvRoot/bin:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}',
  };
  final result = await Process.run(
    '$_pyenvRoot/bin/pyenv',
    ['uninstall', '-f', version],
    environment: env,
  );
  if (result.exitCode != 0) {
    throw Exception('pyenv uninstall $version failed: ${result.stderr}');
  }
  stdout.writeln('Python $version removed.');
}

/// Print JSON array of installed versions.
Future<void> _pyenvList() async {
  final versionsDir = Directory('$_pyenvRoot/versions');
  final versions = versionsDir.existsSync()
      ? versionsDir
          .listSync()
          .whereType<Directory>()
          .map((d) => d.uri.pathSegments.lastWhere((s) => s.isNotEmpty))
          .toList()
      : <String>[];
  stdout.writeln(jsonEncode({'versions': versions}));
}

/// Print JSON array of installable versions (pyenv install --list).
Future<void> _pyenvListAvailable() async {
  if (!Directory('$_pyenvRoot/bin').existsSync()) {
    stdout.writeln(jsonEncode({'versions': []}));
    return;
  }
  final env = {
    ...Platform.environment,
    'PYENV_ROOT': _pyenvRoot,
    'PATH':
        '$_pyenvRoot/bin:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}',
  };
  final result = await Process.run(
    '$_pyenvRoot/bin/pyenv',
    ['install', '--list'],
    environment: env,
  );
  // Filter to CPython versions only (e.g. 3.10.14, 3.12.4).
  final re = RegExp(r'^\s*(3\.\d+\.\d+)\s*$', multiLine: true);
  final versions =
      re.allMatches(result.stdout.toString()).map((m) => m.group(1)!).toList();
  stdout.writeln(jsonEncode({'versions': versions}));
}

void _ok(Map<String, Object?> data) =>
    stdout.writeln(jsonEncode({'ok': true, ...data}));
void _err(Map<String, Object?> data) =>
    stdout.writeln(jsonEncode({'ok': false, ...data}));

void _usage() {
  stdout.writeln('''
gisila-agent — privileged host-side deployment agent.

Subcommands:
  provision     --app-id ID --user app_xxx --work-dir PATH --port N
  build         --app-id ID --user app_xxx --work-dir PATH \\
                --runtime RT --source-type SRC \\
                [--git-url URL] [--git-branch B] \\
                [--build-command CMD] [--artifact-path PATH] \\
                [--deploy-mode build_execute|direct_run|static_publish]
  runtime       install|remove|status --key RT [--version V]
                  (installs/removes a runtime's toolchain independently of
                   any specific app — the Application Management lifecycle)
  apply-unit    --app-id ID --user app_xxx --work-dir PATH --port N \\
                [--start-command CMD] [--env-json JSON] \\
                [--memory-mb MB] [--cpu-quota PCT] [--tasks-max N] \\
                [--expose-mode web|tcp|internal]
                  (tcp/internal raise the unit's LimitNOFILE — no nginx
                   multiplexing in front, so the app holds one fd per
                   client connection itself)
  apply-vhost   --app-id ID --port N [--hostname host …]
  version       (prints {"version","commit","builtAt"} as JSON)
  activate-release --work-dir PATH --user app_xxx --runtime RT --release-id ID
                  (rollback: re-point the app at an already-built release
                   and restore its executable/toolchain/venv — no rebuild)
  expose-port   --port N     (tcp apps: open the port on the host firewall)
  unexpose-port --port N     (tcp apps: close the port on the host firewall)
  firewall status | apply --change-id N --op add|delete|enable|disable
                [--rule JSON] [--keep-ip IP]... [--protect-port N]...
                [--confirm-within SECONDS] | confirm --change-id N
                | rollback --change-id N
                             (host firewall; changes roll back unless confirmed)
  issue-cert    --hostname HOSTNAME
  start|stop|restart  --user app_xxx
  app-health    --user app_xxx --runtime RT [--port N] [--health-path PATH] \\
                [--expose-mode web|tcp|internal] [--timeout-sec N] \\
                [--settle-sec N]
                  (post-restart readiness probe — prints
                   {"healthy":bool,"detail":…}; `Type=simple` units read
                   `active` the moment they fork, so this polls unit state
                   plus NRestarts, a TCP connect and, where one is
                   configured, the app's health check path)
  uninstall     --user app_xxx [--app-id ID]
  logs          --user app_xxx [--work-dir PATH] [--lines N] [--follow]
  stat          --user app_xxx [--runtime RT] | --unit UNIT
                (prints resource-usage JSON; --runtime celery sums every
                 worker/flower/beat unit of the app)
  exec          --user app_xxx --work-dir PATH --command CMD \\
                [--runtime RT] [--timeout SECONDS]
  service       install|configure|start|stop|uninstall \\
                --type redis|memcached|smtp|mailpit|postfix|dovecot [--config JSON]
  mail          setup
                sync --domains JSON --accounts JSON
                  (--domains: [{domain, hostname, selector, dmarc}],
                   emits {domains:{d:{selector,publicKey}}, publicIp} on stdout)
  postgres      install-instance --version VER [--port PORT]
                uninstall-instance --version VER
                start-instance|stop-instance --version VER
                create-db --version VER --db DB --role ROLE --password PASS
                          [--extensions ext1,ext2,…] [--role-attrs CREATEDB,…]
                alter-role --version VER --port PORT --role ROLE
                          [--role-attrs CREATEDB,CREATEROLE,…]
                drop-db   --version VER --db DB --role ROLE
                ensure-monitor --version VER --port PORT --password PASS
                configure --version VER --port PORT --settings JSON
''');
}
