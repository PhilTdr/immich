import 'dart:io';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/constants/enums.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/local_deletion_flush.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/models/server_info/server_features.model.dart';
import 'package:mocktail/mocktail.dart';
import 'package:openapi/api.dart' show ApiException;

import '../../fixtures/user.stub.dart';
import '../../service.mocks.dart';
import '../mocks.dart';

void main() {
  late LocalDeletionFlushService sut;
  late RepositoryMocks mocks;
  late ServiceMocks services;
  late MockDevicePermissionService devicePermissionService;
  late Drift db;
  final ownerId = UserStub.admin.id;
  const trashEnabled = ServerFeatures(trash: true, map: false, oauthEnabled: false, passwordLogin: true);
  const trashDisabled = ServerFeatures(trash: false, map: false, oauthEnabled: false, passwordLogin: true);

  // Simulates a change from another isolate: off in database, still on in this isolates cache
  Future<void> turnOffInDatabase(SettingsKey<bool> key) async {
    addTearDown(SettingsRepository.instance.refresh);
    await (db.delete(db.settingsEntity)..where((row) => row.key.equals(key.name))).go();
  }

  setUpAll(() async {
    db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    await StoreService.init(storeRepository: StoreRepository(db));
    await SettingsRepository.ensureInitialized(db);
  });

  tearDownAll(() async {
    await Store.clear();
    await db.close();
  });

  setUp(() async {
    mocks = .new();
    services = .new();
    devicePermissionService = MockDevicePermissionService();
    sut = LocalDeletionFlushService(
      localDeletionRepository: mocks.localDeletion.repo,
      assetService: services.asset.service,
      devicePermissionService: devicePermissionService,
      serverInfoService: services.serverInfo,
    );

    await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletions, true);
    await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletionsInIosSharedAlbums, true);
    await Store.put(StoreKey.currentUser, UserStub.admin);
    when(() => devicePermissionService.galleryStatus()).thenAnswer((_) async => DevicePermissionStatus.granted);
    when(() => services.serverInfo.getServerFeatures()).thenAnswer((_) async => trashEnabled);
  });

  group('flush', () {
    const remoteIds = ['remote-1', 'remote-2'];

    test('does nothing when the setting is off', () async {
      await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletions, false);

      await sut.flush();

      verifyZeroInteractions(mocks.localDeletion.repo);
    });

    test('does nothing when photo access is limited', () async {
      when(() => devicePermissionService.galleryStatus()).thenAnswer((_) async => DevicePermissionStatus.limited);
      when(mocks.localDeletion.getToRestore).thenAnswer((_) async => ['remote-1']);
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => ['remote-2']);

      await sut.flush();

      verifyNever(services.asset.restoreTrash);
      verifyNever(services.asset.trash);
    });

    test('does not trash when the setting turned off in another isolate', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);
      await turnOffInDatabase(SettingsKey.backupSyncLocalDeletions);

      await sut.flush();

      verifyNever(services.asset.trash);
    });

    test('does not trash when the shared album option is turned off in another isolate', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);
      await turnOffInDatabase(SettingsKey.backupSyncLocalDeletionsInIosSharedAlbums);

      await sut.flush();

      verifyNever(services.asset.trash);
    });

    test('does not trash when deletions are waiting for confirmation', () async {
      when(mocks.localDeletion.hasAwaitingConfirmation).thenAnswer((_) async => true);
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);

      await sut.flush();

      verifyNever(services.asset.trash);
    });

    test('does not trash when the server trash is disabled', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);
      when(() => services.serverInfo.getServerFeatures()).thenAnswer((_) async => trashDisabled);

      await sut.flush();

      verify(() => services.serverInfo.getServerFeatures()).called(1);
      verifyNever(services.asset.trash);
      verifyNever(mocks.localDeletion.deleteByRemoteIds);
    });

    test('does not trash when the server features cannot be loaded', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);
      when(() => services.serverInfo.getServerFeatures()).thenAnswer((_) async => null);

      await sut.flush();

      verify(() => services.serverInfo.getServerFeatures()).called(1);
      verifyNever(services.asset.trash);
      verifyNever(mocks.localDeletion.deleteByRemoteIds);
    });

    test('only asks for deletions older than the settle time', () async {
      await sut.flush();

      final settledBefore = verify(
        () => mocks.localDeletion.repo.getToTrash(ownerId, settledBefore: captureAny(named: 'settledBefore')),
      ).captured.single as DateTime;
      expect(DateTime.now().difference(settledBefore).inMinutes, kLocalDeletionSettleDuration.inMinutes);
    });

    test('marks rows as trashed after the server call', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);

      await sut.flush();

      verifyInOrder([
        () => mocks.localDeletion.repo.prune(ownerId),
        () => services.asset.service.trash(remoteIds),
        () => mocks.localDeletion.repo.markTrashed(remoteIds),
      ]);
    });

    test('keeps deletions when the server can not be reached', () async {
      // inner exception -> no server rejection
      final offline = ApiException.withInner(400, 'offline', const SocketException('offline'), StackTrace.empty);
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);
      when(services.asset.trash).thenThrow(offline);

      await sut.flush();

      verify(() => services.asset.service.trash(remoteIds)).called(1);
      verifyNever(mocks.localDeletion.deleteByRemoteIds);
      verifyNever(mocks.localDeletion.markTrashed);
    });

    test('keeps deletions when the server returns an error', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);
      when(services.asset.trash).thenThrow(ApiException(500, 'Internal Server Error'));

      await sut.flush();

      verify(() => services.asset.service.trash(remoteIds)).called(1);
      verifyNever(mocks.localDeletion.deleteByRemoteIds);
      verifyNever(mocks.localDeletion.markTrashed);
    });

    test('removes a rejected asset from the queue and trashes the rest of its chunk', () async {
      const rejectedId = 'remote-3';
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => ['remote-1', 'remote-2', rejectedId]);
      // The server rejects the whole request when one id is invalid
      when(services.asset.trash).thenAnswer((invocation) async {
        final chunk = invocation.positionalArguments[0] as List<String>;
        if (chunk.contains(rejectedId)) {
          throw ApiException(400, 'Not found or no asset.delete access');
        }
      });

      await sut.flush();

      verify(() => mocks.localDeletion.repo.markTrashed(['remote-1', 'remote-2'])).called(1);
      verify(() => mocks.localDeletion.repo.deleteByRemoteIds([rejectedId])).called(1);
    });

    test('restores an asset that is back on device', () async {
      when(mocks.localDeletion.getToRestore).thenAnswer((_) async => remoteIds);

      await sut.flush();

      verify(() => services.asset.service.restoreTrash(remoteIds)).called(1);
      verify(() => mocks.localDeletion.repo.deleteByRemoteIds(remoteIds)).called(1);
    });
  });
}
