import 'dart:async';

import 'package:collection/collection.dart';
import 'package:immich_mobile/data/db/main/dao/local_deletion.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/asset.service.dart';
import 'package:immich_mobile/domain/services/device_permission.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/services/server_info.service.dart';
import 'package:logging/logging.dart';
import 'package:openapi/api.dart' show ApiException;

const int _kDeletionFlushChunkSize = 1000;

class LocalDeletionFlushService {
  final LocalDeletionRepository _localDeletionRepository;
  final AssetService _assetService;
  final DevicePermissionService _devicePermissionService;
  final ServerInfoService _serverInfoService;
  final Completer<void>? _cancellation;
  final Logger _log = Logger("LocalDeletionFlushService");

  LocalDeletionFlushService({
    required this._localDeletionRepository,
    required this._assetService,
    required this._devicePermissionService,
    required this._serverInfoService,
    this._cancellation,
  });

  bool get _isCancelled => _cancellation?.isCompleted ?? false;

  bool get _syncLocalDeletionsEnabled => SettingsRepository.instance.appConfig.backup.syncLocalDeletions;

  Future<void> flush() async {
    final ownerId = Store.tryGet(StoreKey.currentUser)?.id;
    if (_isCancelled || !_syncLocalDeletionsEnabled || ownerId == null) {
      return;
    }

    try {
      if (await _devicePermissionService.galleryStatus() != .granted) {
        return;
      }

      await _localDeletionRepository.resolveUploaded(ownerId);
      await _restoreReturned(ownerId);
      await _localDeletionRepository.prune(ownerId);
      if (await _localDeletionRepository.hasAwaitingConfirmation(ownerId)) {
        _log.info("Deletions waiting for confirmation: Skipping flush");
        return;
      }

      final remoteIds = await _localDeletionRepository.getToTrash(ownerId);
      if (remoteIds.isEmpty) {
        return;
      }

      final features = await _serverInfoService.getServerFeatures();
      if (features == null) {
        _log.warning("Server features unavailable: Skipping flush");
        return;
      }
      if (!features.trash) {
        _log.warning("Server trash is disabled: Skipping flush of ${remoteIds.length} deletions");
        return;
      }

      _log.fine("Trashing ${remoteIds.length} assets on server");
      await _sendChunked(
        remoteIds,
        _assetService.trash,
        onAccepted: _localDeletionRepository.markTrashed,
        onRejected: _localDeletionRepository.deleteByRemoteIds,
      );
    } catch (e, s) {
      _log.severe("Error while flushing local deletions", e, s);
    }
  }

  Future<void> _restoreReturned(String ownerId) async {
    final remoteIds = await _localDeletionRepository.getToRestore(ownerId);
    if (remoteIds.isEmpty) {
      return;
    }

    _log.info("${remoteIds.length} assets are back on the device: Restoring them on the server");
    // row is kept when the Server rejects the restore, so that the trash sync not remove the local asset again
    await _sendChunked(remoteIds, _assetService.restoreTrash, onAccepted: _localDeletionRepository.deleteByRemoteIds);
  }

  /// Sends [remoteIds] in chunks.
  /// Server rejects the whole chunk for one invalid id -> split in half and send again
  /// Returns false when not all chunks were sent.
  Future<bool> _sendChunked(
    List<String> remoteIds,
    Future<void> Function(List<String> remoteIds) send, {
    required Future<void> Function(List<String> remoteIds) onAccepted,
    Future<void> Function(List<String> remoteIds)? onRejected,
    int chunkSize = _kDeletionFlushChunkSize,
  }) async {
    for (final chunk in remoteIds.slices(chunkSize)) {
      if (_isCancelled) {
        return false;
      }
      try {
        await send(chunk);
      } catch (e, s) {
        if (!_isServerRejection(e)) {
          _log.warning("Error while sending ${chunk.length} deletions to the server", e, s);
          return false;
        }
        if (chunk.length == 1) {
          _log.warning("Server rejected deletion of asset ${chunk.single}");
          await onRejected?.call(chunk);
        } else if (!await _sendChunked(
          chunk,
          send,
          onAccepted: onAccepted,
          onRejected: onRejected,
          chunkSize: (chunk.length + 1) ~/ 2,
        )) {
          return false;
        }
        continue;
      }
      await onAccepted(chunk);
    }
    return true;
  }

  static bool _isServerRejection(Object e) => e is ApiException && e.code == 400 && e.innerException == null;
}
