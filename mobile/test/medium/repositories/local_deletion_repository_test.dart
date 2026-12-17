import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/dao/local_deletion.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';

import '../repository_context.dart';

void main() {
  late MediumRepositoryContext ctx;
  late LocalDeletionRepository sut;
  late String userId;

  setUp(() async {
    ctx = MediumRepositoryContext();
    sut = LocalDeletionRepository(ctx.db);
    final user = await ctx.newUser();
    userId = user.id;
  });

  tearDown(() async {
    await ctx.dispose();
  });

  Future<String> addLocalAssetToAlbum(String albumId, {String? checksum}) async {
    final local = await ctx.newLocalAsset(checksum: checksum);
    await ctx.newLocalAlbumAsset(albumId: albumId, assetId: local.id);
    return local.id;
  }

  Future<void> queueDeletion(RemoteAssetEntityData asset, {DateTime? trashedAt, bool? awaitingConfirmation}) =>
      ctx.newLocalDeletion(
        remoteId: asset.id,
        ownerId: userId,
        checksum: asset.checksum,
        trashedAt: trashedAt,
        awaitingConfirmation: awaitingConfirmation,
      );

  Future<Set<String?>> queuedRemoteIds() async {
    final rows = await ctx.db.select(ctx.db.localDeletionEntity).get();
    return rows.map((row) => row.remoteId).toSet();
  }

  group('getBackedUp', () {
    test('returns only assets that match all criteria', () async {
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final otherAlbum = await ctx.newLocalAlbum();
      final List<String> ids = [];

      // uploaded by the user and in a backup album -> The only asset that should be returned
      final remoteAsset = await ctx.newRemoteAsset(ownerId: userId);
      final backedUpId = await addLocalAssetToAlbum(backupAlbum.id, checksum: remoteAsset.checksum);
      ids.add(backedUpId);

      // not hashed
      final notHashed = await ctx.newLocalAsset(checksumOption: const .none());
      await ctx.newLocalAlbumAsset(albumId: backupAlbum.id, assetId: notHashed.id);
      ids.add(notHashed.id);

      // album is not selected for backup
      final otherAlbumAsset = await ctx.newRemoteAsset(ownerId: userId);
      ids.add(await addLocalAssetToAlbum(otherAlbum.id, checksum: otherAlbumAsset.checksum));

      // asset is already in the server trash
      final trashedAsset = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      ids.add(await addLocalAssetToAlbum(backupAlbum.id, checksum: trashedAsset.checksum));

      // asset is part of an external library
      final libraryAsset = await ctx.newRemoteAsset(ownerId: userId, libraryId: 'library-1');
      ids.add(await addLocalAssetToAlbum(backupAlbum.id, checksum: libraryAsset.checksum));

      // asset is hidden
      final hiddenAsset = await ctx.newRemoteAsset(ownerId: userId, visibility: AssetVisibility.hidden);
      ids.add(await addLocalAssetToAlbum(backupAlbum.id, checksum: hiddenAsset.checksum));

      // asset is locked
      final lockedAsset = await ctx.newRemoteAsset(ownerId: userId, visibility: AssetVisibility.locked);
      ids.add(await addLocalAssetToAlbum(backupAlbum.id, checksum: lockedAsset.checksum));

      final result = await sut.getBackedUp(userId, ids);
      expect(result.map((asset) => asset.localId), [backedUpId]);
    });

    test('returns the backup Album when the asset is also in an album that is not backed up', () async {
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final smallerAlbum = await ctx.newLocalAlbum();
      final largerAlbum = await ctx.newLocalAlbum();

      final remoteAsset = await ctx.newRemoteAsset(ownerId: userId);
      final assetId = await addLocalAssetToAlbum(backupAlbum.id, checksum: remoteAsset.checksum);

      await ctx.newLocalAlbumAsset(albumId: smallerAlbum.id, assetId: assetId);
      await ctx.newLocalAlbumAsset(albumId: largerAlbum.id, assetId: assetId);

      // backup album not the smallest and not the largest album
      await addLocalAssetToAlbum(backupAlbum.id);
      await addLocalAssetToAlbum(largerAlbum.id);
      await addLocalAssetToAlbum(largerAlbum.id);

      final result = await sut.getBackedUp(userId, [assetId]);
      expect(result.single.albumId, backupAlbum.id);
    });

    test('returns assets without remote id only when a Partner has uploaded it', () async {
      final partner = await ctx.newUser();
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final partnerAsset = await ctx.newRemoteAsset(ownerId: partner.id);
      final assetId = await addLocalAssetToAlbum(backupAlbum.id, checksum: partnerAsset.checksum);

      final result = await sut.getBackedUp(userId, [assetId]);
      expect(result.single.remoteId, isNull);
    });
  });

  group('upsert', () {
    test('makes a trashed row pending again', () async {
      final createdAt = DateTime.utc(2024);
      await ctx.newLocalDeletion(
        remoteId: 'remote',
        ownerId: userId,
        checksum: 'checksum',
        createdAt: createdAt,
        trashedAt: createdAt,
      );

      // The asset was restored on the device and is deleted again
      const BackedUpAsset asset = (
        localId: 'local',
        remoteId: 'remote',
        checksum: 'checksum',
        name: 'a.jpg',
        inIosSharedAlbum: false,
        albumId: null,
        albumName: null,
      );
      await sut.upsert(userId, [asset]);

      final row = await ctx.db.select(ctx.db.localDeletionEntity).getSingle();
      expect(row.trashedAt, isNull);
      expect(row.createdAt.isAfter(createdAt), isTrue);
    });

    test('does not hold deletions without remote id for confirmation', () async {
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final notUploaded = await sut.getBackedUp(userId, [await addLocalAssetToAlbum(backupAlbum.id)]);

      await sut.upsert(userId, notUploaded, awaitingConfirmation: true);

      expect(await queuedRemoteIds(), {null});
      expect(await sut.hasAwaitingConfirmation(userId), isFalse);
    });
  });

  group('resolveUploaded', () {
    test('sets the remote id when the asset is uploaded', () async {
      final partner = await ctx.newUser();
      final uploaded = await ctx.newRemoteAsset(ownerId: userId);
      final uploadedByPartner = await ctx.newRemoteAsset(ownerId: partner.id);
      await ctx.newLocalDeletion(remoteId: null, ownerId: userId, checksum: uploaded.checksum);
      await ctx.newLocalDeletion(remoteId: null, ownerId: userId, checksum: uploadedByPartner.checksum);

      await sut.resolveUploaded(userId);

      expect(await queuedRemoteIds(), {uploaded.id, null});
    });
  });

  group('getToTrash', () {
    test('returns only settled, confirmed and untrashed deletions of the User', () async {
      final otherUser = await ctx.newUser();
      final settled = DateTime.now().subtract(const Duration(days: 7, minutes: 1));

      // not hashed -> a moved asset can not be recognized yet
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final notHashed = await ctx.newLocalAsset(checksumOption: const .none());
      await ctx.newLocalAlbumAsset(albumId: backupAlbum.id, assetId: notHashed.id);

      // file is back in a backup album -> prune removes the row
      await addLocalAssetToAlbum(backupAlbum.id, checksum: 'back');
      await ctx.newLocalDeletion(
        remoteId: 'back',
        ownerId: userId,
        checksum: 'back',
        createdAt: settled,
      );

      await ctx.newLocalDeletion(remoteId: 'settled', ownerId: userId, createdAt: settled);
      await ctx.newLocalDeletion(remoteId: 'not-settled', ownerId: userId, createdAt: DateTime.now());
      await ctx.newLocalDeletion(
        remoteId: 'awaiting-confirmation',
        ownerId: userId,
        createdAt: settled,
        awaitingConfirmation: true,
      );
      await ctx.newLocalDeletion(
        remoteId: 'already-trashed',
        ownerId: userId,
        createdAt: settled,
        trashedAt: DateTime.now(),
      );
      await ctx.newLocalDeletion(remoteId: 'of-another-user', ownerId: otherUser.id, createdAt: settled);
      await ctx.newLocalDeletion(remoteId: null, ownerId: userId, createdAt: settled);

      final result = await sut.getToTrash(userId);
      expect(result, ['settled']);
    });

    test('returns unsettled deletions, when all assets in the backup albums are hashed', () async {
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final otherAlbum = await ctx.newLocalAlbum();
      await addLocalAssetToAlbum(backupAlbum.id);
      final notHashed = await ctx.newLocalAsset(checksumOption: const .none());
      await ctx.newLocalAlbumAsset(albumId: otherAlbum.id, assetId: notHashed.id);

      await ctx.newLocalDeletion(remoteId: 'not-settled', ownerId: userId, createdAt: DateTime.now());

      expect(await sut.getToTrash(userId), ['not-settled']);
    });
  });

  group('watchPending', () {
    test('lists only deletions with remote id', () async {
      await ctx.newLocalDeletion(remoteId: 'remote', ownerId: userId);
      await ctx.newLocalDeletion(remoteId: null, ownerId: userId);

      final pending = await sut.watchPending(userId).first;
      expect(pending.map((deletion) => deletion.remoteId), ['remote']);
    });
  });

  group('confirm', () {
    test('only confirms the requested deletions', () async {
      final createdAt = DateTime.utc(2024);
      await ctx.newLocalDeletion(
        remoteId: 'remote-1',
        ownerId: userId,
        createdAt: createdAt,
        awaitingConfirmation: true,
      );
      await ctx.newLocalDeletion(
        remoteId: 'remote-2',
        ownerId: userId,
        createdAt: createdAt,
        awaitingConfirmation: true,
      );

      await sut.confirm(['remote-1']);

      expect(await sut.getToTrash(userId), ['remote-1']);
    });
  });

  group('markTrashed', () {
    test('hides trashed deletions from getToTrash', () async {
      await ctx.newLocalDeletion(remoteId: 'remote-1', ownerId: userId, createdAt: DateTime.utc(2024));
      await ctx.newLocalDeletion(remoteId: 'remote-2', ownerId: userId, createdAt: DateTime.utc(2024));

      await sut.markTrashed(['remote-1']);

      expect(await queuedRemoteIds(), {'remote-1', 'remote-2'});
      expect(await sut.getToTrash(userId, settledBefore: DateTime.now()), ['remote-2']);
    });
  });

  group('prune', () {
    test('removes pending rows of assets that are in the server trash or still in a backup album', () async {
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final otherAlbum = await ctx.newLocalAlbum();

      // Removed: already trashed on server
      final trashed = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      await queueDeletion(trashed);

      // Removed: file is back in backup album
      final restored = await ctx.newRemoteAsset(ownerId: userId);
      await addLocalAssetToAlbum(backupAlbum.id, checksum: restored.checksum);
      await queueDeletion(restored);

      // Removed: file is back in backup album + waiting for confirmation makes no difference
      final unconfirmed = await ctx.newRemoteAsset(ownerId: userId);
      await addLocalAssetToAlbum(backupAlbum.id, checksum: unconfirmed.checksum);
      await queueDeletion(unconfirmed, awaitingConfirmation: true);

      // Kept: file is on device, but no longer in a backup album
      final moved = await ctx.newRemoteAsset(ownerId: userId);
      await addLocalAssetToAlbum(otherAlbum.id, checksum: moved.checksum);
      await queueDeletion(moved);

      // Kept: file is gone from Device
      final deleted = await ctx.newRemoteAsset(ownerId: userId);
      await queueDeletion(deleted);

      await sut.prune(userId);
      expect(await queuedRemoteIds(), {moved.id, deleted.id});
    });

    test('removes trashed rows of assets that were restored or deleted on the server', () async {
      final trashedAt = DateTime.now();
      final trashed = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      final restored = await ctx.newRemoteAsset(ownerId: userId);

      await ctx.newLocalDeletion(remoteId: trashed.id, ownerId: userId, trashedAt: trashedAt);
      await ctx.newLocalDeletion(remoteId: restored.id, ownerId: userId, trashedAt: trashedAt);
      await ctx.newLocalDeletion(remoteId: 'remote-finallydeleted', ownerId: userId, trashedAt: trashedAt);

      await sut.prune(userId);

      expect(await queuedRemoteIds(), {trashed.id});
    });

    test('removes rows without remote id that waited too long for the upload', () async {
      final tooLongAgo = DateTime.now().subtract(const Duration(days: 7, minutes: 1));
      await ctx.newLocalDeletion(remoteId: null, ownerId: userId, checksum: 'waited-too-long', createdAt: tooLongAgo);
      await ctx.newLocalDeletion(remoteId: null, ownerId: userId, checksum: 'still-waiting');
      await ctx.newLocalDeletion(remoteId: 'remote', ownerId: userId, checksum: 'uploaded', createdAt: tooLongAgo);

      await sut.prune(userId);

      final rows = await ctx.db.select(ctx.db.localDeletionEntity).get();
      expect(rows.map((row) => row.checksum), unorderedEquals(['still-waiting', 'uploaded']));
    });
  });

  group('getToRestore', () {
    test('returns only assets were trashed and then back in a backup album', () async {
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final otherAlbum = await ctx.newLocalAlbum();
      final trashedAt = DateTime.now();

      // The only asset that should be returned
      final restored = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      await addLocalAssetToAlbum(backupAlbum.id, checksum: restored.checksum);
      await queueDeletion(restored, trashedAt: trashedAt);

      // file is still gone from the device
      final deleted = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      await queueDeletion(deleted, trashedAt: trashedAt);

      // file is back, but not in a backup album
      final moved = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      await addLocalAssetToAlbum(otherAlbum.id, checksum: moved.checksum);
      await queueDeletion(moved, trashedAt: trashedAt);

      // file is back, but Already restored on the server
      final restoredOnServer = await ctx.newRemoteAsset(ownerId: userId);
      await addLocalAssetToAlbum(backupAlbum.id, checksum: restoredOnServer.checksum);
      await queueDeletion(restoredOnServer, trashedAt: trashedAt);

      // file is in server trash, but the app did not put it there (has no trashedAt)
      final trashedByUser = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      await addLocalAssetToAlbum(backupAlbum.id, checksum: trashedByUser.checksum);
      await queueDeletion(trashedByUser);

      final result = await sut.getToRestore(userId);
      expect(result, [restored.id]);
    });
  });

  group('deleteWithExclusion', () {
    const localIds = ['local-1', 'local-2'];

    setUp(() async {
      await SettingsRepository.ensureInitialized(ctx.db);
      addTearDown(SettingsRepository.dispose);
      await SettingsRepository.instance.write(SettingsKey.backupSyncLocalDeletions, true);
    });

    Future<List<String>> excludedIds() async {
      final rows = await ctx.db.select(ctx.db.localDeletionExclusionEntity).get();
      return rows.map((row) => row.localId).toList();
    }

    test('excludes assets while deleting and keep the exclusion only for deleted ones', () async {
      final deletedIds = await sut.deleteWithExclusion(localIds, () async {
        expect(await excludedIds(), unorderedEquals(localIds));
        return [localIds.first];
      });

      expect(deletedIds, [localIds.first]);
      expect(await excludedIds(), [localIds.first]);
    });

    test('removes the exclusions when the delete fails', () async {
      await expectLater(
        sut.deleteWithExclusion(localIds, () async => throw Exception('plugin error')),
        throwsException,
      );

      expect(await excludedIds(), isEmpty);
    });
  });
}
