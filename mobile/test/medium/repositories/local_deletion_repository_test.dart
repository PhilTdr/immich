import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/dao/local_deletion.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';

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

  Future<Set<String>> queuedRemoteIds() async {
    final rows = await ctx.db.select(ctx.db.localDeletionEntity).get();
    return rows.map((row) => row.remoteId).toSet();
  }

  group('getBackedUp', () {
    test('returns only assets that match all criteria', () async {
      final partner = await ctx.newUser();
      final backupAlbum = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
      final otherAlbum = await ctx.newLocalAlbum();
      final List<String> ids = [];

      // uploaded by the user and in a backup album -> The only asset that should be returned
      final remoteAsset = await ctx.newRemoteAsset(ownerId: userId);
      final backedUpId = await addLocalAssetToAlbum(backupAlbum.id, checksum: remoteAsset.checksum);
      ids.add(backedUpId);

      // not uploaded
      ids.add(await addLocalAssetToAlbum(backupAlbum.id));

      // album is not selected for backup
      final otherAlbumAsset = await ctx.newRemoteAsset(ownerId: userId);
      ids.add(await addLocalAssetToAlbum(otherAlbum.id, checksum: otherAlbumAsset.checksum));

      // asset is already in the server trash
      final trashedAsset = await ctx.newRemoteAsset(ownerId: userId, deletedAt: DateTime(2024));
      ids.add(await addLocalAssetToAlbum(backupAlbum.id, checksum: trashedAsset.checksum));

      // asset belongs to a Partner
      final partnerAsset = await ctx.newRemoteAsset(ownerId: partner.id);
      ids.add(await addLocalAssetToAlbum(backupAlbum.id, checksum: partnerAsset.checksum));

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
  });

  group('upsert', () {
    test('makes a trashed row pending again', () async {
      final createdAt = DateTime.utc(2024);
      await ctx.newLocalDeletion(remoteId: 'remote', ownerId: userId, createdAt: createdAt, trashedAt: createdAt);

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
  });

  group('getToTrash', () {
    test('returns only settled, confirmed and untrashed deletions of the User', () async {
      final otherUser = await ctx.newUser();
      final settledBefore = DateTime.now().subtract(const Duration(minutes: 15));
      final settled = settledBefore.subtract(const Duration(minutes: 1));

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

      final result = await sut.getToTrash(userId, settledBefore: settledBefore);
      expect(result, ['settled']);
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

      expect(await sut.getToTrash(userId, settledBefore: DateTime.now()), ['remote-1']);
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
}
