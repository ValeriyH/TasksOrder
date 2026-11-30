import 'package:drift/drift.dart';
import 'package:tasks_order/data/db/database.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/repository/settings_repository.dart';

/// [SettingsRepository] on the local drift database: the row with `id = 1`.
class DriftSettingsRepository implements SettingsRepository {
  DriftSettingsRepository(this._db);

  static const _rowId = 1;

  final AppDatabase _db;

  @override
  Stream<Settings> watch() =>
      (_db.select(_db.settingsTable)..where((t) => t.id.equals(_rowId)))
          .watchSingleOrNull()
          .map((row) => row == null ? Settings() : toDomain(row));

  /// Writes the planning settings only: `aging_as_of` (D24) in the same row
  /// belongs to the day rollover pass and is left as it is.
  @override
  Future<void> save(Settings settings, DateTime now) => _db
      .into(_db.settingsTable)
      .insertOnConflictUpdate(
        SettingsTableCompanion(
          id: const Value(_rowId),
          priorityScale: Value(settings.priorityScale),
          weeklyCapacity: Value(settings.weeklyCapacity),
          maxOverflowPerDay: Value(settings.maxOverflowPerDay),
          planningHorizonDays: Value(settings.planningHorizonDays),
          urgencySoonDays: Value(settings.urgencySoonDays),
          urgencyNearDays: Value(settings.urgencyNearDays),
          focusVisibleLimit: Value(settings.focusVisibleLimit),
          dayStartHour: Value(settings.dayStartHour),
          updatedAt: Value(now),
        ),
      );

  /// The planning settings of [row].
  static Settings toDomain(SettingsRow row) => Settings(
    priorityScale: row.priorityScale,
    weeklyCapacity: row.weeklyCapacity,
    maxOverflowPerDay: row.maxOverflowPerDay,
    planningHorizonDays: row.planningHorizonDays,
    urgencySoonDays: row.urgencySoonDays,
    urgencyNearDays: row.urgencyNearDays,
    focusVisibleLimit: row.focusVisibleLimit,
    dayStartHour: row.dayStartHour,
  );
}
