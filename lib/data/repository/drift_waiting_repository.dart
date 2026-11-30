import 'package:drift/drift.dart';
import 'package:tasks_order/data/db/database.dart';
import 'package:tasks_order/data/repository/drift_settings_repository.dart';
import 'package:tasks_order/data/repository/task_mapper.dart';
import 'package:tasks_order/domain/model/day_override.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/planner/waiting_rollover.dart';
import 'package:tasks_order/domain/repository/waiting_repository.dart';

/// [WaitingRepository] on the local drift database: `tasks.waiting_since`
/// and `settings.aging_as_of` (schema 7).
class DriftWaitingRepository implements WaitingRepository {
  DriftWaitingRepository(this._db);

  static const _rowId = 1;

  final AppDatabase _db;

  @override
  Stream<LocalDate?> watchAgingAsOf() =>
      (_db.select(_db.settingsTable)..where((t) => t.id.equals(_rowId)))
          .watchSingleOrNull()
          .map((row) => row?.agingAsOf)
          .distinct();

  @override
  Future<void> rollover(LocalDate today) => _db.transaction(() async {
    final settingsRow = await (_db.select(
      _db.settingsTable,
    )..where((t) => t.id.equals(_rowId))).getSingleOrNull();
    final agingAsOf = settingsRow?.agingAsOf;
    if (agingAsOf != null && agingAsOf >= today) return;

    final rows = await (_db.select(
      _db.tasks,
    )..where((t) => t.deletedAt.isNull())).get();
    final overrides = await (_db.select(
      _db.dayOverrides,
    )..where((t) => t.deletedAt.isNull())).get();
    final changes = const WaitingRollover().replay(
      tasks: [for (final row in rows) row.toDomain()],
      // Plain reads: a stream query inside a transaction is not needed.
      settings: settingsRow == null
          ? Settings()
          : DriftSettingsRepository.toDomain(settingsRow),
      overrides: {
        for (final row in overrides)
          row.date: DayOverride(
            date: row.date,
            capacity: row.capacity,
            note: row.note,
          ),
      },
      agingAsOf: agingAsOf,
      today: today,
    );
    for (final MapEntry(key: id, value: since) in changes.entries) {
      // `updated_at` stays: a machine step, not a change by the user (an
      // untouched successor must stay untouched for undo, T-713).
      await (_db.update(_db.tasks)..where((t) => t.id.equals(id))).write(
        TasksCompanion(waitingSince: Value(since)),
      );
    }
    await (_db.update(_db.settingsTable)..where((t) => t.id.equals(_rowId)))
        .write(SettingsTableCompanion(agingAsOf: Value(today)));
  });
}
