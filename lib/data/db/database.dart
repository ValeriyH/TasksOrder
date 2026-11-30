import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tasks_order/data/db/converters.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/priority_labels.dart';
import 'package:tasks_order/domain/model/recurrence.dart';
import 'package:tasks_order/domain/model/task.dart' show TaskStatus;

part 'database.g.dart';

/// Tasks, including done and soft-deleted ones. See docs/03 Data Model.md.
@DataClassName('TaskRow')
@TableIndex(name: 'idx_tasks_status', columns: {#status, #deletedAt})
@TableIndex(name: 'idx_tasks_due', columns: {#dueDate})
@TableIndex(name: 'idx_tasks_series', columns: {#seriesId})
class Tasks extends Table {
  /// UUID v4.
  TextColumn get id => text()();
  TextColumn get title => text()();
  TextColumn get notes => text().nullable()();
  IntColumn get priority => integer()();

  /// Schema 5 (D21, ADR-19): the size in half-slots; 2 = normal.
  IntColumn get weight => integer().withDefault(const Constant(2))();
  TextColumn get dueDate => text().map(const LocalDateConverter()).nullable()();
  BoolColumn get isFocused => boolean().withDefault(const Constant(false))();
  IntColumn get focusedAt =>
      integer().map(const UtcMillisConverter()).nullable()();
  TextColumn get pinnedDate =>
      text().map(const LocalDateConverter()).nullable()();
  TextColumn get notBefore =>
      text().map(const LocalDateConverter()).nullable()();

  /// 0 active, 1 done: the index of [TaskStatus], so its order must not change.
  IntColumn get status => intEnum<TaskStatus>()();
  IntColumn get createdAt => integer().map(const UtcMillisConverter())();
  IntColumn get updatedAt => integer().map(const UtcMillisConverter())();
  IntColumn get completedAt =>
      integer().map(const UtcMillisConverter()).nullable()();
  BoolColumn get completedOnPlan =>
      boolean().withDefault(const Constant(false))();

  /// Schema 4 (T-907): the plan day of the task when it was completed.
  TextColumn get completedPlanDate =>
      text().map(const LocalDateConverter()).nullable()();

  /// Soft delete: Trash (D14) and sync tombstone (D12).
  IntColumn get deletedAt =>
      integer().map(const UtcMillisConverter()).nullable()();

  /// Schema 3 (D20): the repeat rule as JSON, null for an ordinary task.
  TextColumn get recurrence =>
      text().map(const RecurrenceConverter()).nullable()();

  /// Schema 3: the id of the first task of the series.
  TextColumn get seriesId => text().nullable()();

  /// Schema 3: the date of this instance in the series' schedule.
  TextColumn get occurrenceDate =>
      text().map(const LocalDateConverter()).nullable()();

  /// Schema 6 (D23, ADR-25): the weekdays the task may be planned on as a
  /// JSON array, null for any day.
  TextColumn get allowedWeekdays =>
      text().map(const WeekdaySetConverter()).nullable()();

  /// Schema 7 (D24, ADR-26): the day the task started waiting for a place
  /// on today's list; null until the first day rollover pass fills it.
  TextColumn get waitingSince =>
      text().map(const LocalDateConverter()).nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// Planning settings: one row with `id = 1`. The column defaults repeat the
/// defaults of the domain `Settings`; the schema test keeps them equal.
@DataClassName('SettingsRow')
class SettingsTable extends Table {
  @override
  String get tableName => 'settings';

  // The self-reference is how drift spells a CHECK; drift_dev reads it from
  // the source and the getter is never called.
  IntColumn get id =>
      // ignore: recursive_getters
      integer().withDefault(const Constant(1)).check(id.equals(1))();
  IntColumn get priorityScale => integer().withDefault(const Constant(5))();

  /// JSON array, Monday first.
  TextColumn get weeklyCapacity => text()
      .map(const IntListConverter())
      .withDefault(const Constant('[1,1,1,1,1,3,0]'))();
  IntColumn get maxOverflowPerDay => integer().withDefault(const Constant(1))();
  IntColumn get planningHorizonDays =>
      integer().withDefault(const Constant(90))();
  IntColumn get urgencySoonDays => integer().withDefault(const Constant(7))();
  IntColumn get urgencyNearDays => integer().withDefault(const Constant(2))();
  IntColumn get focusVisibleLimit => integer().withDefault(const Constant(3))();
  IntColumn get dayStartHour => integer().withDefault(const Constant(0))();

  /// Schema 7 (D24, ADR-26): the day the waiting of the tasks is processed
  /// up to by the day rollover pass; null before the first pass. Not a
  /// planning setting: `SettingsRepository.save` leaves it alone.
  TextColumn get agingAsOf =>
      text().map(const LocalDateConverter()).nullable()();
  IntColumn get updatedAt => integer().map(const UtcMillisConverter())();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// Capacity for single dates; soft-deleted like tasks (D12).
@DataClassName('DayOverrideRow')
class DayOverrides extends Table {
  TextColumn get date => text().map(const LocalDateConverter())();
  IntColumn get capacity => integer()();
  TextColumn get note => text().nullable()();
  IntColumn get updatedAt => integer().map(const UtcMillisConverter())();
  IntColumn get deletedAt =>
      integer().map(const UtcMillisConverter()).nullable()();

  @override
  Set<Column<Object>> get primaryKey => {date};
}

/// The local store (drift / SQLite). Only `lib/data` talks to it; the rest of
/// the app sees repositories.
@DriftDatabase(tables: [Tasks, SettingsTable, DayOverrides])
class AppDatabase extends _$AppDatabase {
  /// Runs on the given executor. Tests pass an in-memory database.
  AppDatabase(super.e);

  /// The database of the app: a SQLite file in the application support
  /// directory on Android and Windows, SQLite wasm in the browser.
  AppDatabase.open() : super(_openConnection());

  /// File name on native platforms (`tasks_order.sqlite`) and storage name in
  /// the browser.
  static const databaseName = 'tasks_order';

  /// `updated_at` of the seeded settings row: the epoch, meaning "never
  /// changed by the user", so any real change wins a last-write-wins merge.
  static final DateTime seedTimestamp = DateTime.fromMillisecondsSinceEpoch(
    0,
    isUtc: true,
  );

  /// 7 (D24, ADR-26): `tasks.waiting_since` and `settings.aging_as_of`, null
  /// until the first day rollover pass sets them to the day of the upgrade.
  /// 6 (D23, ADR-25): `tasks.allowed_weekdays`, null for every existing task.
  /// 5 (D21, ADR-19): `tasks.weight`, 2 for every existing task.
  /// 4 (T-907, ADR-23): `tasks.completed_plan_date`. 3 (D20, ADR-18):
  /// `tasks.recurrence`, `series_id`, `occurrence_date` and
  /// the index `idx_tasks_series`. 2 (ADR-17): `tasks.priority` holds a level
  /// of the ten-level table; the tables did not change. 1: it was the
  /// position in the scale of the settings.
  @override
  int get schemaVersion => 7;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      // Seed the single settings row with the column defaults.
      await into(settingsTable)
          .insert(SettingsTableCompanion.insert(updatedAt: seedTimestamp));
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) await _prioritiesToLevels();
      if (from < 3) {
        // Every existing task is an ordinary one: no row changes.
        await m.addColumn(tasks, tasks.recurrence);
        await m.addColumn(tasks, tasks.seriesId);
        await m.addColumn(tasks, tasks.occurrenceDate);
        await m.createIndex(idxTasksSeries);
      }
      if (from < 4) {
        // Completions stored before do not know their plan day: null.
        await m.addColumn(tasks, tasks.completedPlanDate);
      }
      if (from < 5) {
        // Every existing task is a normal one (the column default), so the
        // plan does not change.
        await m.addColumn(tasks, tasks.weight);
      }
      if (from < 6) {
        // Every existing task may be planned on any day: null.
        await m.addColumn(tasks, tasks.allowedWeekdays);
      }
      if (from < 7) {
        // Null: the first day rollover pass sets every active task waiting
        // since that day and `aging_as_of` to it (D24). Not `created_at`, or
        // every old task would jump to the top.
        await m.addColumn(tasks, tasks.waitingSince);
        await m.addColumn(settingsTable, settingsTable.agingAsOf);
      }
    },
  );

  /// Schema 1 → 2: a priority was the position in the scale of the settings,
  /// now it is the level that stands at that position (ADR-17). `updated_at`
  /// stays: the meaning of a task did not change.
  Future<void> _prioritiesToLevels() async {
    final row = await customSelect(
      'SELECT priority_scale FROM settings WHERE id = 1',
    ).getSingleOrNull();
    final scale = row?.read<int>('priority_scale') ?? 5;
    if (!PriorityLabels.scales.contains(scale)) return;
    final levels = PriorityLabels.levels(scale);
    // A value past the end of the scale counts as its last level.
    final cases = [
      for (var position = 1; position <= levels.length; position++)
        'WHEN priority = $position THEN ${levels[position - 1]}',
    ].join(' ');
    await customStatement(
      'UPDATE tasks SET priority = CASE '
      'WHEN priority < 1 THEN ${levels.first} '
      '$cases ELSE ${levels.last} END',
    );
  }

  static QueryExecutor _openConnection() => driftDatabase(
    name: databaseName,
    native: const DriftNativeOptions(
      // Not the default documents directory: on Windows that is the user's
      // "Documents" folder.
      databaseDirectory: getApplicationSupportDirectory,
    ),
    // The two files are added to web/ by T-206.
    web: DriftWebOptions(
      sqlite3Wasm: Uri.parse('sqlite3.wasm'),
      driftWorker: Uri.parse('drift_worker.js'),
    ),
  );
}
