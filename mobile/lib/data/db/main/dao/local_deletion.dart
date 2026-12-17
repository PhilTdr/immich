import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/db/main/dao/local_deletion.drift.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/data/db/main/table/local/deletion.drift.dart';
import 'package:immich_mobile/data/db/main/table/local/deletion_exclusion.drift.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/local_deletion.model.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';

typedef BackedUpAsset = ({
  String localId,
  String? remoteId,
  String checksum,
  String name,
  bool inIosSharedAlbum,
  String? albumId,
  String? albumName,
});

@DriftAccessor()
class LocalDeletionRepository extends DatabaseAccessor<Drift> with $LocalDeletionRepositoryMixin {
  LocalDeletionRepository(super.attachedDatabase);

  Drift get _db => attachedDatabase;

  Expression<bool> get _inServerTrash => existsQuery(
    _db.remoteAssetEntity.selectOnly()
      ..addColumns([_db.remoteAssetEntity.id])
      ..where(
        _db.remoteAssetEntity.id.equalsExp(_db.localDeletionEntity.remoteId) &
            _db.remoteAssetEntity.deletedAt.isNotNull(),
      ),
  );

  Expression<bool> _isTrashable(String ownerId) =>
      _db.remoteAssetEntity.ownerId.equals(ownerId) &
      _db.remoteAssetEntity.deletedAt.isNull() &
      _db.remoteAssetEntity.libraryId.isNull() &
      _db.remoteAssetEntity.visibility.isNotIn([AssetVisibility.hidden.index, AssetVisibility.locked.index]);

  BaseSelectStatement<TypedResult> _backupAssets(Expression<bool> filter) => _db.localAssetEntity.selectOnly()
    ..addColumns([_db.localAssetEntity.id])
    ..join([
      innerJoin(_db.localAlbumAssetEntity, _db.localAlbumAssetEntity.assetId.equalsExp(_db.localAssetEntity.id)),
      innerJoin(_db.localAlbumEntity, _db.localAlbumEntity.id.equalsExp(_db.localAlbumAssetEntity.albumId)),
    ])
    ..where(filter & _db.localAlbumEntity.backupSelection.equalsValue(BackupSelection.selected));

  Expression<bool> get _inBackupAlbum =>
      existsQuery(_backupAssets(_db.localAssetEntity.checksum.equalsExp(_db.localDeletionEntity.checksum)));

  Expression<bool> get _hasUnhashedBackupAsset => existsQuery(_backupAssets(_db.localAssetEntity.checksum.isNull()));

  Expression<bool> get _waitedTooLong =>
      _db.localDeletionEntity.createdAt.isSmallerThanValue(DateTime.now().subtract(kLocalDeletionMaxWaitDuration));

  Future<void> upsert(String ownerId, Iterable<BackedUpAsset> assets, {bool awaitingConfirmation = false}) async {
    if (assets.isEmpty) {
      return;
    }

    await _db.batch((batch) {
      for (final asset in assets) {
        batch.insert(
          _db.localDeletionEntity,
          LocalDeletionEntityCompanion.insert(
            remoteId: Value(asset.remoteId),
            checksum: asset.checksum,
            ownerId: ownerId,
            albumId: Value(asset.albumId),
            albumName: Value(asset.albumName),
            awaitingConfirmation: Value(awaitingConfirmation && asset.remoteId != null),
          ),
          mode: InsertMode.insertOrReplace,
        );
      }
    });
  }

  Future<List<BackedUpAsset>> getBackedUp(
    String ownerId,
    Iterable<String> localIds, {
    bool includeIosSharedAlbums = false,
    Iterable<String> smartAlbumIds = const [],
  }) async {
    final local = _db.localAssetEntity;
    final remote = _db.remoteAssetEntity;
    final albumAsset = _db.localAlbumAssetEntity;
    final exclusion = _db.localDeletionExclusionEntity;

    final albums = {for (final album in await _db.localAlbumRepository.getAll()) album.id: album};
    final smartIds = smartAlbumIds.toSet();
    bool isBackupAlbum(LocalAlbum album) => album.backupSelection == BackupSelection.selected;

    // Sorted by:
    // - user albums before Smart Albums
    // - backup albums before the others
    // - then the smallest user album or the largest Smart Album
    int byPreference(LocalAlbum a, LocalAlbum b) {
      final isSmart = smartIds.contains(a.id);
      if (isSmart != smartIds.contains(b.id)) {
        return isSmart ? 1 : -1;
      }
      if (isBackupAlbum(a) != isBackupAlbum(b)) {
        return isBackupAlbum(a) ? -1 : 1;
      }
      if (a.assetCount != b.assetCount) {
        return isSmart ? b.assetCount.compareTo(a.assetCount) : a.assetCount.compareTo(b.assetCount);
      }
      return a.id.compareTo(b.id);
    }

    final remoteId = subqueryExpression<String>(
      remote.selectOnly()
        ..addColumns([remote.id])
        ..where(remote.checksum.equalsExp(local.checksum) & _isTrashable(ownerId)),
    );
    final isOnServer = existsQuery(
      remote.selectOnly()
        ..addColumns([remote.id])
        ..where(remote.checksum.equalsExp(local.checksum) & remote.ownerId.equals(ownerId)),
    );

    final backedUp = <BackedUpAsset>[];
    for (final slice in localIds.slices(kDriftMaxChunk)) {
      final query = local.selectOnly().join([innerJoin(albumAsset, albumAsset.assetId.equalsExp(local.id))])
        ..addColumns([local.id, local.checksum, local.name, remoteId, albumAsset.albumId])
        ..where(
          local.id.isIn(slice) &
              local.id.isNotInQuery(exclusion.selectOnly()..addColumns([exclusion.localId])) &
              local.checksum.isNotNull() &
              (remoteId.isNotNull() | isOnServer.not()),
        );
      final rowsByAsset = (await query.get()).groupListsBy((row) => row.read(local.id)!);

      for (final rows in rowsByAsset.values) {
        final assetAlbums = rows.map((row) => albums[row.read(albumAsset.albumId)]).nonNulls.sorted(byPreference);
        final inIosSharedAlbum = assetAlbums.any((album) => album.isIosSharedAlbum);
        if (assetAlbums.any(isBackupAlbum) && (includeIosSharedAlbums || !inIosSharedAlbum)) {
          final asset = rows.first;
          backedUp.add((
            localId: asset.read(local.id)!,
            remoteId: asset.read(remoteId),
            checksum: asset.read(local.checksum)!,
            name: asset.read(local.name)!,
            inIosSharedAlbum: inIosSharedAlbum,
            albumId: assetAlbums.first.id,
            albumName: assetAlbums.first.name,
          ));
        }
      }
    }
    return backedUp;
  }

  Future<void> resolveUploaded(String ownerId) {
    final deletion = _db.localDeletionEntity;
    final remote = _db.remoteAssetEntity;
    final uploadedId = subqueryExpression<String>(
      remote.selectOnly()
        ..addColumns([remote.id])
        ..where(remote.checksum.equalsExp(deletion.checksum) & _isTrashable(ownerId)),
    );

    return (_db.update(deletion)
          ..where((row) => row.ownerId.equals(ownerId) & row.remoteId.isNull() & uploadedId.isNotNull()))
        .write(LocalDeletionEntityCompanion.custom(remoteId: uploadedId));
  }

  Future<List<String>> getToTrash(String ownerId) {
    final query = _db.localDeletionEntity.selectOnly()
      ..addColumns([_db.localDeletionEntity.remoteId])
      ..where(
        _db.localDeletionEntity.ownerId.equals(ownerId) &
            _db.localDeletionEntity.remoteId.isNotNull() &
            _db.localDeletionEntity.trashedAt.isNull() &
            _db.localDeletionEntity.awaitingConfirmation.equals(false) &
            _inBackupAlbum.not() &
            (_hasUnhashedBackupAsset.not() | _waitedTooLong),
      );
    return query.map((row) => row.read(_db.localDeletionEntity.remoteId)!).get();
  }

  Stream<List<PendingDeletion>> watchPending(String ownerId) {
    final deletion = _db.localDeletionEntity;
    final remote = _db.remoteAssetEntity;
    final query = _db.selectOnly(deletion).join([leftOuterJoin(remote, remote.id.equalsExp(deletion.remoteId))])
      ..addColumns([
        deletion.remoteId,
        deletion.albumId,
        deletion.albumName,
        deletion.awaitingConfirmation,
        remote.name,
        remote.thumbHash,
      ])
      ..where(deletion.ownerId.equals(ownerId) & deletion.remoteId.isNotNull() & deletion.trashedAt.isNull())
      ..orderBy([OrderingTerm.asc(deletion.createdAt)]);
    return query
        .map(
          (row) => PendingDeletion(
            remoteId: row.read(deletion.remoteId)!,
            name: row.read(remote.name),
            thumbHash: row.read(remote.thumbHash),
            albumId: row.read(deletion.albumId),
            albumName: row.read(deletion.albumName),
            awaitingConfirmation: row.read(deletion.awaitingConfirmation)!,
          ),
        )
        .watch();
  }

  Future<bool> hasAwaitingConfirmation(String ownerId) {
    return _db.managers.localDeletionEntity
        .filter((e) => e.ownerId.equals(ownerId) & e.trashedAt.isNull() & e.awaitingConfirmation.equals(true))
        .exists();
  }

  Future<void> holdForConfirmation(Iterable<String> remoteIds) =>
      _setAwaitingConfirmation(remoteIds, awaitingConfirmation: true);

  Future<void> confirm(Iterable<String> remoteIds) => _setAwaitingConfirmation(remoteIds, awaitingConfirmation: false);

  Future<void> _setAwaitingConfirmation(Iterable<String> remoteIds, {required bool awaitingConfirmation}) async {
    for (final slice in remoteIds.slices(kDriftMaxChunk)) {
      await (_db.update(_db.localDeletionEntity)..where((row) => row.remoteId.isIn(slice) & row.trashedAt.isNull()))
          .write(LocalDeletionEntityCompanion(awaitingConfirmation: Value(awaitingConfirmation)));
    }
  }

  Future<void> deleteByRemoteIds(Iterable<String> remoteIds) async {
    for (final slice in remoteIds.slices(kDriftMaxChunk)) {
      await (_db.delete(_db.localDeletionEntity)..where((row) => row.remoteId.isIn(slice))).go();
    }
  }

  Future<void> prune(String ownerId) {
    return (_db.delete(_db.localDeletionEntity)..where(
          (row) =>
              row.ownerId.equals(ownerId) &
              ((row.trashedAt.isNull() & (_inServerTrash | _inBackupAlbum)) |
                  (row.trashedAt.isNotNull() & _inServerTrash.not()) |
                  (row.remoteId.isNull() & _waitedTooLong)),
        ))
        .go();
  }

  Future<void> markTrashed(Iterable<String> remoteIds) async {
    for (final slice in remoteIds.slices(kDriftMaxChunk)) {
      await (_db.update(_db.localDeletionEntity)..where((row) => row.remoteId.isIn(slice))).write(
        LocalDeletionEntityCompanion(trashedAt: Value(DateTime.now())),
      );
    }
  }

  Future<List<String>> getToRestore(String ownerId) {
    final deletion = _db.localDeletionEntity;
    final query = deletion.selectOnly()
      ..addColumns([deletion.remoteId])
      ..where(deletion.ownerId.equals(ownerId) & deletion.trashedAt.isNotNull() & _inServerTrash & _inBackupAlbum);
    return query.map((row) => row.read(deletion.remoteId)!).get();
  }

  Future<void> markExcluded(Iterable<String> localIds) async {
    if (localIds.isEmpty) {
      return;
    }

    await _db.batch((batch) {
      for (final id in localIds) {
        batch.insert(
          _db.localDeletionExclusionEntity,
          LocalDeletionExclusionEntityCompanion.insert(localId: id),
          mode: InsertMode.insertOrReplace,
        );
      }
    });
  }

  Future<List<String>> deleteWithExclusion(List<String> localIds, Future<List<String>> Function() delete) async {
    if (!SettingsRepository.instance.appConfig.backup.syncLocalDeletions) {
      return delete();
    }

    await markExcluded(localIds);
    var deletedIds = const <String>[];
    try {
      deletedIds = await delete();
    } finally {
      if (deletedIds.length != localIds.length) {
        await _unmarkExcluded(localIds.toSet().difference(deletedIds.toSet()));
      }
    }
    return deletedIds;
  }

  Future<void> _unmarkExcluded(Iterable<String> localIds) async {
    for (final slice in localIds.slices(kDriftMaxChunk)) {
      await (_db.delete(_db.localDeletionExclusionEntity)..where((row) => row.localId.isIn(slice))).go();
    }
  }

  Future<void> pruneExclusions() {
    return (_db.delete(_db.localDeletionExclusionEntity)..where(
          (row) => row.localId.isNotInQuery(_db.localAssetEntity.selectOnly()..addColumns([_db.localAssetEntity.id])),
        ))
        .go();
  }

  Future<void> clearQueue() {
    return _db.delete(_db.localDeletionEntity).go();
  }

  Future<void> clearPending() {
    return (_db.delete(_db.localDeletionEntity)..where((row) => row.trashedAt.isNull())).go();
  }
}
