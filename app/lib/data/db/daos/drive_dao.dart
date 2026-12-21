import '../app_database.dart';

/// Cache of the daemon's drive listings, keyed by path.
class DriveDao {
  DriveDao(this._db);

  final AppDatabase _db;

  Future<void> upsertListing(
    String path,
    String entriesJson,
    DateTime fetchedAt,
  ) async {
    await _db
        .into(_db.driveListings)
        .insertOnConflictUpdate(
          DriveListingsCompanion.insert(
            path: path,
            entriesJson: entriesJson,
            fetchedAt: fetchedAt,
          ),
        );
  }

  Future<DriveListingRow?> listing(String path) {
    return (_db.select(
      _db.driveListings,
    )..where((t) => t.path.equals(path))).getSingleOrNull();
  }
}
