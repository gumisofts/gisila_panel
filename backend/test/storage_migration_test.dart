import 'package:gisila_panel/services/storage_service.dart';
import 'package:test/test.dart';

// The rules that let Garage be installed next to an existing MinIO, so a
// MinIO host can move its buckets to Garage before the apps switch over.
void main() {
  group('garageInstallConflict', () {
    test('a host with nothing installed can install Garage', () {
      expect(StorageService.garageInstallConflict([], 3900), isNull);
    });

    test('a host running MinIO can install Garage next to it', () {
      final minio = (
        kind: 'minio',
        status: 'running',
        endpoint: 'http://127.0.0.1:9000',
      );
      expect(StorageService.garageInstallConflict([minio], 3900), isNull);
    });

    test('a second Garage is refused', () {
      final garage = (
        kind: 'garage',
        status: 'running',
        endpoint: 'http://127.0.0.1:3900',
      );
      expect(StorageService.garageInstallConflict([garage], 3910),
          contains('already installed'));
    });

    test('a failed Garage does not block a reinstall', () {
      final failed = (
        kind: 'garage',
        status: 'failed',
        endpoint: 'http://127.0.0.1:3900',
      );
      expect(StorageService.garageInstallConflict([failed], 3900), isNull);
    });

    test("Garage's three ports may not overlap MinIO's API or console", () {
      final minio = (
        kind: 'minio',
        status: 'running',
        endpoint: 'http://127.0.0.1:9000',
      );
      // 8998..9000 hits the API, 9001..9003 the console (API + 1).
      expect(StorageService.garageInstallConflict([minio], 8998),
          contains('overlap MinIO'));
      expect(StorageService.garageInstallConflict([minio], 9001),
          contains('overlap MinIO'));
      expect(StorageService.garageInstallConflict([minio], 8997), isNull);
      expect(StorageService.garageInstallConflict([minio], 9002), isNull);
    });
  });

  group('publicHostConflict', () {
    final minio = (
      id: 1,
      displayName: 'MinIO',
      publicUrl: 'https://mini-io.bita.et',
      consoleUrl: 'https://mini-io-console.bita.et',
    );

    test("Garage can't take MinIO's hostname while MinIO holds it", () {
      expect(
          StorageService.publicHostConflict(
              [minio], 2, ['https://Mini-IO.bita.et/']),
          contains('already used by "MinIO"'));
      expect(
          StorageService.publicHostConflict(
              [minio], 2, ['https://mini-io-console.bita.et']),
          isNotNull);
    });

    test('once MinIO clears its URL, Garage may take the hostname', () {
      final cleared = (
        id: 1,
        displayName: 'MinIO',
        publicUrl: null,
        consoleUrl: null,
      );
      expect(
          StorageService.publicHostConflict(
              [cleared], 2, ['https://mini-io.bita.et']),
          isNull);
    });

    test('a provider can keep or change its own hostname', () {
      expect(
          StorageService.publicHostConflict(
              [minio], 1, ['https://mini-io.bita.et']),
          isNull);
    });

    test('empty and missing URLs never conflict', () {
      expect(StorageService.publicHostConflict([minio], 2, ['', null]),
          isNull);
    });
  });
}
