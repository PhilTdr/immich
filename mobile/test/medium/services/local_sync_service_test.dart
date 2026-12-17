import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/enums.dart';
import 'package:immich_mobile/data/db/main/dao/local_deletion.dart';
import 'package:immich_mobile/data/db/main/table/local/album.drift.dart';
import 'package:immich_mobile/data/db/main/table/local/deletion.drift.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/local_sync.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/local_album.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/native_sync_api.g.dart';
import 'package:mocktail/mocktail.dart';

import '../../fixtures/user.stub.dart';
import '../../infrastructure/repository.mock.dart';
import '../../repository.mocks.dart';
import '../../service.mocks.dart';
import '../repository_context.dart';

void main() {
  late MediumRepositoryContext ctx;
  late MockNativeSyncApi nativeSyncApi;
  late MockDevicePermissionService devicePermissionService;
  late LocalDeletionRepository localDeletionRepository;
  late LocalSyncService sut;
  final ownerId = UserStub.admin.id;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;

    ctx = MediumRepositoryContext();
    await StoreService.init(storeRepository: StoreRepository(ctx.db));
    await SettingsRepository.ensureInitialized(ctx.db);
    await ctx.newUser(id: ownerId);
    await Store.put(StoreKey.currentUser, UserStub.admin);
  });

  tearDownAll(() async {
    debugDefaultTargetPlatformOverride = null;
    await Store.clear();
    await ctx.dispose();
  });

  setUp(() async {
    await ctx.db.delete(ctx.db.localAlbumEntity).go();
    await ctx.db.delete(ctx.db.localAssetEntity).go();
    await ctx.db.delete(ctx.db.remoteAssetEntity).go();
    await ctx.db.delete(ctx.db.localDeletionEntity).go();
    await ctx.db.delete(ctx.db.localDeletionExclusionEntity).go();

    await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletions, true);
    await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletionsInIosSharedAlbums, false);

    nativeSyncApi = MockNativeSyncApi();
    when(() => nativeSyncApi.shouldFullSync()).thenAnswer((_) async => false);
    when(
      () => nativeSyncApi.getMediaChanges(),
    ).thenAnswer((_) async => SyncDelta(hasChanges: true, updates: const [], deletes: const [], assetAlbums: const {}));
    when(() => nativeSyncApi.getAssetIdsForAlbum(any())).thenAnswer((_) async => const []);
    when(() => nativeSyncApi.getCloudIdForAssetIds(any())).thenAnswer((_) async => const []);
    when(() => nativeSyncApi.checkpointSync()).thenAnswer((_) async {});
    // Every asset is gone from the device, unless a Test says otherwise
    when(() => nativeSyncApi.getMissingAssetIds(any(), any())).thenAnswer((invocation) async {
      final checked = invocation.positionalArguments.first as List<PlatformAssetFile>;
      return checked.map((file) => file.id).toList();
    });
    devicePermissionService = MockDevicePermissionService();
    when(() => devicePermissionService.galleryStatus()).thenAnswer((_) async => DevicePermissionStatus.granted);

    localDeletionRepository = LocalDeletionRepository(ctx.db);
    sut = LocalSyncService(
      localAlbumRepository: LocalAlbumRepository(ctx.db),
      trashedLocalAssetRepository: MockTrashedLocalAssetRepository(),
      assetMediaRepository: MockAssetMediaRepository(),
      permissionRepository: MockPermissionRepository(),
      devicePermissionService: devicePermissionService,
      localDeletionRepository: localDeletionRepository,
      nativeSyncApi: nativeSyncApi,
    );
  });

  Future<({String localId, String remoteId})> createBackedUpAsset(String albumId) async {
    final remote = await ctx.newRemoteAsset(ownerId: ownerId);
    final local = await ctx.newLocalAsset(checksum: remote.checksum);
    await ctx.newLocalAlbumAsset(albumId: albumId, assetId: local.id);
    return (localId: local.id, remoteId: remote.id);
  }

  Future<List<LocalDeletionEntityData>> getQueuedAssets() => ctx.db.select(ctx.db.localDeletionEntity).get();

  Future<List<String>> localAssetIds() async {
    final assets = await ctx.db.select(ctx.db.localAssetEntity).get();
    return assets.map((asset) => asset.id).toList();
  }

  // Simulates a change from another isolate: off in database, still on in this isolates cache
  Future<void> turnOffInDatabase(SettingsKey<bool> key) async {
    addTearDown(SettingsRepository.instance.refresh);
    await (ctx.db.delete(ctx.db.settingsEntity)..where((row) => row.key.equals(key.name))).go();
  }

  PlatformAlbum deviceAlbum(LocalAlbumEntityData album, {required int assetCount, bool isSmart = false}) =>
      PlatformAlbum(
        id: album.id,
        name: album.name,
        isCloud: album.isIosSharedAlbum,
        assetCount: assetCount,
        isSmart: isSmart,
      );

  PlatformAsset deviceAsset(String id) => PlatformAsset(
    id: id,
    name: '$id.jpg',
    type: AssetType.image.index,
    createdAt: 1700000000,
    updatedAt: 1700000000,
    durationMs: 0,
    orientation: 0,
    isFavorite: false,
    playbackStyle: PlatformAssetPlaybackStyle.image,
  );

  group('sync', () {
    test('queues backed up assets that lose their backup album or backup album is gone', () async {
      final camera = await ctx.newLocalAlbum(id: 'camera', name: 'Camera', backupSelection: BackupSelection.selected);
      final screenshots = await ctx.newLocalAlbum(
        id: 'screenshots',
        name: 'Screenshots',
        backupSelection: BackupSelection.selected,
      );
      final downloads = await ctx.newLocalAlbum(id: 'downloads');

      final removed = await createBackedUpAsset(camera.id);
      final kept = await createBackedUpAsset(camera.id);
      final screenshot = await createBackedUpAsset(screenshots.id);
      await createBackedUpAsset(downloads.id);

      // Now the device only has Camera album, with one of the two assets
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => [deviceAlbum(camera, assetCount: 1)]);
      when(() => nativeSyncApi.getAssetIdsForAlbum(camera.id)).thenAnswer((_) async => [kept.localId]);

      await sut.sync();

      final deletions = await getQueuedAssets();
      expect(deletions.map((deletion) => deletion.remoteId), unorderedEquals([removed.remoteId, screenshot.remoteId]));
      expect(deletions.map((deletion) => deletion.albumName), unorderedEquals(['Camera', 'Screenshots']));
      expect(await localAssetIds(), [kept.localId]);
    });

    test('does not queue assets of an ejected SD card', () async {
      final camera = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      final sdcard = await ctx.newLocalAlbum(id: 'sdcard', backupSelection: BackupSelection.selected);
      final asset = await createBackedUpAsset(camera.id);
      await createBackedUpAsset(sdcard.id);

      // Both albums gone: but skips volumes that are not mounted -> reports only camera asset as missing
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => []);
      when(() => nativeSyncApi.getMissingAssetIds(any(), any())).thenAnswer((_) async => [asset.localId]);

      await sut.sync();

      expect((await getQueuedAssets()).map((deletion) => deletion.remoteId), [asset.remoteId]);
    });

    test('does not queue an asset the app deleted itself and removes the exclusion', () async {
      final album = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      final deleted = await createBackedUpAsset(album.id);
      final kept = await createBackedUpAsset(album.id);

      // exclude both assets deleted from within the app
      await localDeletionRepository.markExcluded([deleted.localId, kept.localId]);

      // sync and app delete runs at the same time: both are marked, but only one is gone from the device atm
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => [deviceAlbum(album, assetCount: 1)]);
      when(() => nativeSyncApi.getAssetIdsForAlbum(album.id)).thenAnswer((_) async => [kept.localId]);

      await sut.sync();
      expect(await getQueuedAssets(), isEmpty);

      // The marker of the removed asset is not needed anymore
      final exclusions = await ctx.db.select(ctx.db.localDeletionExclusionEntity).get();
      expect(exclusions.map((exclusion) => exclusion.localId), [kept.localId]);
    });

    test('queues an asset that moved out of the backup albums', () async {
      final camera = await ctx.newLocalAlbum(id: 'camera', name: 'Camera', backupSelection: BackupSelection.selected);
      final other = await ctx.newLocalAlbum(id: 'other', name: 'Other');

      final asset1 = await createBackedUpAsset(camera.id);
      final asset2 = await createBackedUpAsset(camera.id);

      // move asset1 to other
      final delta = SyncDelta(
        hasChanges: true,
        updates: [deviceAsset(asset1.localId)],
        deletes: const [],
        assetAlbums: {
          asset1.localId: [other.id],
        },
      );
      when(
        () => nativeSyncApi.getAlbums(),
      ).thenAnswer((_) async => [deviceAlbum(camera, assetCount: 1), deviceAlbum(other, assetCount: 1)]);
      when(() => nativeSyncApi.getMediaChanges()).thenAnswer((_) async => delta);
      when(() => nativeSyncApi.getAssetIdsForAlbum(camera.id)).thenAnswer((_) async => [asset2.localId]);
      when(() => nativeSyncApi.getAssetIdsForAlbum(other.id)).thenAnswer((_) async => [asset1.localId]);

      await sut.sync();

      final deletion = (await getQueuedAssets()).single;
      expect(deletion.remoteId, asset1.remoteId);
      expect(deletion.albumName, 'Camera');
      expect(await localAssetIds(), unorderedEquals([asset1.localId, asset2.localId]));

      final albumIds = verify(() => nativeSyncApi.getMissingAssetIds(any(), captureAny())).captured.single;
      expect(albumIds, [camera.id]);
    });

    test('does not queue the assets of an album when the device returns no asset ids', () async {
      final album = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      final asset = await createBackedUpAsset(album.id);

      // getAlbums counts one asset, but query comes back empty
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => [deviceAlbum(album, assetCount: 1)]);
      when(() => nativeSyncApi.getAssetIdsForAlbum(album.id)).thenAnswer((_) async => []);

      await sut.sync();

      expect(await getQueuedAssets(), isEmpty);
      expect(await localAssetIds(), [asset.localId]);
    });

    test('does not queue anything when the setting is turned off during the sync', () async {
      final album = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      await createBackedUpAsset(album.id);

      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => []);
      await turnOffInDatabase(SettingsKey.backupSyncLocalDeletions);

      await sut.sync();

      expect(await getQueuedAssets(), isEmpty);
    });

    test('does not queue anything when photo access is limited', () async {
      final album = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      await createBackedUpAsset(album.id);

      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => []);
      when(() => devicePermissionService.galleryStatus()).thenAnswer((_) async => DevicePermissionStatus.limited);

      await sut.sync();

      expect(await getQueuedAssets(), isEmpty);
    });

    test('holds 50 deletions from one sync for confirmation', () async {
      final camera = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      final other = await ctx.newLocalAlbum(id: 'other', backupSelection: BackupSelection.selected);

      // The limit counts per sync and not per album
      for (int i = 0; i < 30; i++) {
        await createBackedUpAsset(camera.id);
      }
      for (int i = 0; i < 20; i++) {
        await createBackedUpAsset(other.id);
      }
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => []);

      await sut.sync();

      final deletions = await getQueuedAssets();
      expect(deletions, hasLength(50));
      expect(deletions.every((deletion) => deletion.awaitingConfirmation), isTrue);
    });

    test('holds a new deletion while an earlier one waits for confirmation', () async {
      await ctx.newLocalDeletion(remoteId: 'from-earlier-sync', ownerId: ownerId, awaitingConfirmation: true);
      final album = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      final asset = await createBackedUpAsset(album.id);
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => []);

      await sut.sync();

      final deletion = (await getQueuedAssets()).singleWhere((deletion) => deletion.remoteId == asset.remoteId);
      expect(deletion.awaitingConfirmation, isTrue);
    });
  });

  group('sync on iOS', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);

    tearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

    test('queues asset with its own Album name instead of smart album Recents', () async {
      final recents = await ctx.newLocalAlbum(
        id: 'recents',
        name: 'Recents',
        backupSelection: BackupSelection.selected,
      );
      final summer = await ctx.newLocalAlbum(id: 'summer', name: 'Summer', backupSelection: BackupSelection.selected);

      final asset = await createBackedUpAsset(summer.id);
      await ctx.newLocalAlbumAsset(albumId: recents.id, assetId: asset.localId);

      when(() => nativeSyncApi.getAlbums()).thenAnswer(
        (_) async => [deviceAlbum(recents, assetCount: 0, isSmart: true), deviceAlbum(summer, assetCount: 0)],
      );
      when(() => nativeSyncApi.getMediaChanges()).thenAnswer(
        (_) async => SyncDelta(hasChanges: true, updates: const [], deletes: [asset.localId], assetAlbums: const {}),
      );

      await sut.sync();

      final deletion = (await getQueuedAssets()).single;
      expect(deletion.remoteId, asset.remoteId);
      expect(deletion.albumName, 'Summer');
      expect(await localAssetIds(), isEmpty);
    });

    test('does not queue an asset restored from recently deleted', () async {
      final album = await ctx.newLocalAlbum(id: 'recents', backupSelection: BackupSelection.selected);
      final asset = await createBackedUpAsset(album.id);

      // deleted + restored between two syncs -> asset is in deletes + updates
      final delta = SyncDelta(
        hasChanges: true,
        updates: [deviceAsset(asset.localId)],
        deletes: [asset.localId],
        assetAlbums: const {},
      );
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => [deviceAlbum(album, assetCount: 1)]);
      when(() => nativeSyncApi.getMediaChanges()).thenAnswer((_) async => delta);
      when(() => nativeSyncApi.getMissingAssetIds(any(), any())).thenAnswer((_) async => []);

      await sut.sync();

      expect(await getQueuedAssets(), isEmpty);
      expect(await localAssetIds(), [asset.localId]);
    });

    test('queues an asset, removed from a shared album, when an older photo was added with it', () async {
      await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletionsInIosSharedAlbums, true);
      final album = await ctx.newLocalAlbum(
        id: 'shared',
        backupSelection: BackupSelection.selected,
        isIosSharedAlbum: true,
      );

      final removed = await createBackedUpAsset(album.id);
      final kept = await createBackedUpAsset(album.id);
      final older = deviceAsset('older');
      final newer = deviceAsset('newer');

      // 2 assets before. 2 were added (one with an old date) and 1 of the old ones was removed.
      // Results in 3 assets with 1 newer than the last sync -> looks like one addition.
      when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => [deviceAlbum(album, assetCount: 3)]);
      when(() => nativeSyncApi.getAssetsCountSince(album.id, any())).thenAnswer((_) async => 1);
      when(
        () => nativeSyncApi.getAssetsForAlbum(album.id, updatedTimeCond: any(named: 'updatedTimeCond')),
      ).thenAnswer((_) async => [newer]);
      when(
        () => nativeSyncApi.getAssetsForAlbum(album.id),
      ).thenAnswer((_) async => [deviceAsset(kept.localId), older, newer]);

      await sut.sync();

      expect((await getQueuedAssets()).map((deletion) => deletion.remoteId), [removed.remoteId]);
    });

    test('does not queue shared album assets when their option is turned off during the sync', () async {
      await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletionsInIosSharedAlbums, true);
      final summer = await ctx.newLocalAlbum(id: 'summer', backupSelection: BackupSelection.selected);
      final shared = await ctx.newLocalAlbum(
        id: 'shared',
        backupSelection: BackupSelection.selected,
        isIosSharedAlbum: true,
      );

      final asset = await createBackedUpAsset(summer.id);
      final sharedAsset = await createBackedUpAsset(shared.id);

      when(
        () => nativeSyncApi.getAlbums(),
      ).thenAnswer((_) async => [deviceAlbum(shared, assetCount: 0), deviceAlbum(summer, assetCount: 0)]);
      when(() => nativeSyncApi.getMediaChanges()).thenAnswer(
        (_) async => SyncDelta(
          hasChanges: true,
          updates: const [],
          deletes: [asset.localId, sharedAsset.localId],
          assetAlbums: const {},
        ),
      );
      await turnOffInDatabase(SettingsKey.backupSyncLocalDeletionsInIosSharedAlbums);

      await sut.sync();

      expect((await getQueuedAssets()).map((deletion) => deletion.remoteId), [asset.remoteId]);
    });
  });

  group('fullSync', () {
    test('queues the assets that lose their album, whose album is gone or is now empty', () async {
      final camera = await ctx.newLocalAlbum(id: 'camera', backupSelection: BackupSelection.selected);
      final summer = await ctx.newLocalAlbum(id: 'summer', backupSelection: BackupSelection.selected);
      final screenshots = await ctx.newLocalAlbum(id: 'screenshots', backupSelection: BackupSelection.selected);

      final removed = await createBackedUpAsset(camera.id);
      final kept = await createBackedUpAsset(camera.id);
      final beach = await createBackedUpAsset(summer.id);
      final screenshot = await createBackedUpAsset(screenshots.id);

      // Camera lose one assets, Summer is empty and Screenshots does not exist anymore
      when(
        () => nativeSyncApi.getAlbums(),
      ).thenAnswer((_) async => [deviceAlbum(camera, assetCount: 1), deviceAlbum(summer, assetCount: 0)]);
      when(() => nativeSyncApi.getAssetsForAlbum(camera.id)).thenAnswer((_) async => [deviceAsset(kept.localId)]);

      await sut.fullSync();

      final deletions = await getQueuedAssets();
      expect(
        deletions.map((deletion) => deletion.remoteId),
        unorderedEquals([removed.remoteId, beach.remoteId, screenshot.remoteId]),
      );
      expect(await localAssetIds(), [kept.localId]);
    });
  });
}
