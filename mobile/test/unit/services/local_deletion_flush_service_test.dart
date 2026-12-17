import 'dart:io';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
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
  const trashEnabled = ServerFeatures(trash: true, map: false, oauthEnabled: false, passwordLogin: true);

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
    await Store.put(StoreKey.currentUser, UserStub.admin);
    when(() => devicePermissionService.galleryStatus()).thenAnswer((_) async => DevicePermissionStatus.granted);
    when(() => services.serverInfo.getServerFeatures()).thenAnswer((_) async => trashEnabled);
  });

  group('flush', () {
    const remoteIds = ['remote-1', 'remote-2'];

    test('trashes the queued assets on the server and marks them as trashed', () async {
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);

      await sut.flush();

      verify(() => services.asset.service.trash(remoteIds)).called(1);
      verify(() => mocks.localDeletion.repo.markTrashed(remoteIds)).called(1);
    });

    test('does not trash when deletions are waiting for confirmation', () async {
      when(mocks.localDeletion.hasAwaitingConfirmation).thenAnswer((_) async => true);
      when(mocks.localDeletion.getToTrash).thenAnswer((_) async => remoteIds);

      await sut.flush();

      verifyNever(services.asset.trash);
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

    test('resolves deletions of new uploads', () async {
      await sut.flush();

      verify(mocks.localDeletion.resolveUploaded).called(1);
    });
  });
}
