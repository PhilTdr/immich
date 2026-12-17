import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/util/datetime_clamp_type.dart';
import 'package:immich_mobile/data/db/util/defaults_mixin.dart';

class LocalDeletionEntity extends Table with DriftDefaultsMixin {
  const LocalDeletionEntity();

  TextColumn get remoteId => text().nullable()();

  TextColumn get checksum => text()();

  TextColumn get ownerId => text()();

  DateTimeColumn get createdAt => customType(clampedDateTime).withDefault(currentDateAndTime)();

  // Marks the row as trashed. The row is kept for a restore, once the local asset is back
  DateTimeColumn get trashedAt => customType(clampedDateTime).nullable()();

  TextColumn get albumId => text().nullable()();

  TextColumn get albumName => text().nullable()();

  BoolColumn get awaitingConfirmation => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {ownerId, checksum};
}
