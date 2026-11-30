import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tasks_order/data/db/database.dart';
import 'package:tasks_order/data/repository/drift_waiting_repository.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart' show TaskStatus;

import 'generated_migrations/schema.dart';
import 'generated_migrations/schema_v1.dart' as v1;
import 'generated_migrations/schema_v2.dart' as v2;
import 'generated_migrations/schema_v3.dart' as v3;
import 'generated_migrations/schema_v4.dart' as v4;
import 'generated_migrations/schema_v5.dart' as v5;
import 'generated_migrations/schema_v6.dart' as v6;
import 'test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = newTestDatabase());
  tearDown(() => db.close());

  /// Column name → `TYPE`, `TYPE NOT NULL` as SQLite reports it.
  Future<Map<String, String>> columnsOf(String table) async {
    final rows = await db.customSelect('PRAGMA table_info($table)').get();
    return {
      for (final row in rows)
        row.read<String>('name'):
            row.read<String>('type') +
            (row.read<int>('notnull') == 1 ? ' NOT NULL' : ''),
    };
  }

  TasksCompanion taskRow({String id = 'a'}) => TasksCompanion.insert(
    id: id,
    title: 'Pay the bill',
    priority: 2,
    status: TaskStatus.active,
    createdAt: DateTime.utc(2026, 11, 13, 8),
    updatedAt: DateTime.utc(2026, 11, 13, 8),
  );

  test('schema version is 7', () {
    expect(db.schemaVersion, 7);
  });

  group('migration 1 -> 2: priorities become levels (ADR-17)', () {
    late Directory dir;

    // Two instances on one file, one after the other, on purpose.
    setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
    tearDownAll(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false,
    );

    setUp(() => dir = Directory.systemTemp.createTempSync('tasks_order_'));
    tearDown(() => dir.deleteSync(recursive: true));

    /// A schema 1 database file with the given scale and task priorities,
    /// opened again with the current schema.
    Future<List<int>> migrate(int scale, List<int> priorities) async {
      final file = File('${dir.path}/db.sqlite');
      // The tables of schema 1, from drift_schemas/drift_schema_v1.json.
      final old = v1.DatabaseAtV1(NativeDatabase(file));
      final created = DateTime.utc(2026, 11, 13, 8).millisecondsSinceEpoch;
      await old.customStatement(
        'INSERT INTO settings (id, priority_scale, updated_at) '
        'VALUES (1, $scale, 0)',
      );
      for (var i = 0; i < priorities.length; i++) {
        await old.customStatement(
          'INSERT INTO tasks (id, title, priority, status, created_at, '
          "updated_at) VALUES ('$i', 'Pay the bill', ${priorities[i]}, 0, "
          '$created, $created)',
        );
      }
      await old.close();

      final migrated = AppDatabase(NativeDatabase(file));
      addTearDown(migrated.close);
      final rows = await (migrated.select(
        migrated.tasks,
      )..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
      return [for (final row in rows) row.priority];
    }

    test('scale 5: each task keeps its name', () async {
      expect(await migrate(5, [1, 2, 3, 4, 5]), [2, 3, 5, 7, 8]);
    });

    test('scale 3: Critical, Normal, Low', () async {
      expect(await migrate(3, [1, 2, 3]), [2, 5, 7]);
    });

    test('scale 10 is already the table', () async {
      expect(await migrate(10, [1, 4, 10]), [1, 4, 10]);
    });

    test('a value past either end of the scale becomes the end', () async {
      expect(await migrate(5, [0, 7]), [2, 8]);
    });

    test('the scale and updatedAt stay', () async {
      final file = File('${dir.path}/db.sqlite');
      await migrate(3, [2]);
      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      expect((await db.select(db.settingsTable).getSingle()).priorityScale, 3);
      expect(
        (await db.select(db.tasks).getSingle()).updatedAt,
        DateTime.utc(2026, 11, 13, 8),
      );
    });
  });

  group('migration 2 -> 3: repeat rules (D20, T-705)', () {
    final verifier = SchemaVerifier(GeneratedHelper());

    test('a schema 2 database with data opens as 5, tasks unchanged', () async {
      final schema = await verifier.schemaAt(2);
      final old = v2.DatabaseAtV2(schema.newConnection());
      final created = DateTime.utc(2026, 11, 13, 8).millisecondsSinceEpoch;
      await old.customStatement(
        'INSERT INTO tasks (id, title, notes, priority, due_date, status, '
        'created_at, updated_at) VALUES '
        "('a', 'Pay the bill', 'bank', 3, '2026-11-20', 0, $created, "
        '$created)',
      );
      await old.close();

      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);
      await verifier.migrateAndValidate(db, 7);

      final row = await db.select(db.tasks).getSingle();
      expect(row.title, 'Pay the bill');
      expect(row.notes, 'bank');
      expect(row.priority, 3);
      expect(row.dueDate, LocalDate(2026, 11, 20));
      expect(row.updatedAt, DateTime.utc(2026, 11, 13, 8));
      expect(row.recurrence, isNull);
      expect(row.seriesId, isNull);
      expect(row.occurrenceDate, isNull);
    });

    test('schema 1 migrates to 5 in one go', () async {
      final schema = await verifier.schemaAt(1);
      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);

      await verifier.migrateAndValidate(db, 7);
    });
  });

  group('migration 3 -> 4: the plan day of a completion (T-907)', () {
    final verifier = SchemaVerifier(GeneratedHelper());

    test(
      'a schema 3 database with a done task opens as 5, no plan day',
      () async {
        final schema = await verifier.schemaAt(3);
        final old = v3.DatabaseAtV3(schema.newConnection());
        final created = DateTime.utc(2026, 11, 13, 8).millisecondsSinceEpoch;
        final done = DateTime.utc(2026, 11, 13, 9).millisecondsSinceEpoch;
        await old.customStatement(
          'INSERT INTO tasks (id, title, priority, status, created_at, '
          'updated_at, completed_at, completed_on_plan) VALUES '
          "('a', 'Pay the bill', 3, 1, $created, $done, $done, 1)",
        );
        await old.close();

        final db = AppDatabase(schema.newConnection());
        addTearDown(db.close);
        await verifier.migrateAndValidate(db, 7);

        final row = await db.select(db.tasks).getSingle();
        expect(row.status, TaskStatus.done);
        expect(row.completedOnPlan, isTrue);
        expect(row.completedAt, DateTime.utc(2026, 11, 13, 9));
        expect(row.updatedAt, DateTime.utc(2026, 11, 13, 9));
        expect(row.completedPlanDate, isNull);
      },
    );
  });

  group('migration 4 -> 5: task size (D21, T-804)', () {
    final verifier = SchemaVerifier(GeneratedHelper());

    test('a schema 4 database opens as 5, every task normal', () async {
      final schema = await verifier.schemaAt(4);
      final old = v4.DatabaseAtV4(schema.newConnection());
      final created = DateTime.utc(2026, 11, 13, 8).millisecondsSinceEpoch;
      await old.customStatement(
        'INSERT INTO tasks (id, title, priority, status, created_at, '
        'updated_at) VALUES '
        "('a', 'Pay the bill', 3, 0, $created, $created), "
        "('b', 'Roof', 2, 0, $created, $created)",
      );
      await old.close();

      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);
      await verifier.migrateAndValidate(db, 7);

      final rows = await db.select(db.tasks).get();
      expect([for (final row in rows) row.weight], [2, 2]);
      expect(rows.first.updatedAt, DateTime.utc(2026, 11, 13, 8));
    });

    test('schema 3 migrates to 5 in one go', () async {
      final schema = await verifier.schemaAt(3);
      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);

      await verifier.migrateAndValidate(db, 7);
    });
  });

  group('migration 5 -> 6: allowed weekdays (D23, T-1004)', () {
    final verifier = SchemaVerifier(GeneratedHelper());

    test('a schema 5 database opens as 6, no task has a set', () async {
      final schema = await verifier.schemaAt(5);
      final old = v5.DatabaseAtV5(schema.newConnection());
      final created = DateTime.utc(2026, 11, 13, 8).millisecondsSinceEpoch;
      await old.customStatement(
        'INSERT INTO tasks (id, title, priority, weight, status, created_at, '
        'updated_at) VALUES '
        "('a', 'Pay the bill', 3, 2, 0, $created, $created), "
        "('b', 'Roof', 2, 4, 0, $created, $created)",
      );
      await old.close();

      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);
      await verifier.migrateAndValidate(db, 7);

      final rows = await db.select(db.tasks).get();
      expect([for (final row in rows) row.allowedWeekdays], [null, null]);
      expect([for (final row in rows) row.weight], [2, 4]);
      expect(rows.first.updatedAt, DateTime.utc(2026, 11, 13, 8));
    });

    test('schema 1 migrates to 6 in one go', () async {
      final schema = await verifier.schemaAt(1);
      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);

      await verifier.migrateAndValidate(db, 7);
    });
  });

  group('migration 6 -> 7: turns by waiting (D24, T-1202)', () {
    final verifier = SchemaVerifier(GeneratedHelper());

    test('a schema 6 database opens as 7 with nothing set', () async {
      final schema = await verifier.schemaAt(6);
      final old = v6.DatabaseAtV6(schema.newConnection());
      final created = DateTime.utc(2026, 11, 1, 8).millisecondsSinceEpoch;
      final done = DateTime.utc(2026, 11, 10, 8).millisecondsSinceEpoch;
      await old.customStatement(
        'INSERT INTO settings (id, updated_at) VALUES (1, 0)',
      );
      await old.customStatement(
        'INSERT INTO tasks (id, title, priority, weight, status, created_at, '
        'updated_at, completed_at) VALUES '
        "('a', 'Pay the bill', 3, 2, 0, $created, $created, NULL), "
        "('b', 'Roof', 2, 2, 1, $created, $done, $done)",
      );
      await old.close();

      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);
      await verifier.migrateAndValidate(db, 7);

      final rows = await db.select(db.tasks).get();
      expect([for (final row in rows) row.waitingSince], [null, null]);
      expect((await db.select(db.settingsTable).getSingle()).agingAsOf, null);
    });

    test('75. the first pass after the upgrade: every active task waits '
        'since that day', () async {
      final schema = await verifier.schemaAt(6);
      final old = v6.DatabaseAtV6(schema.newConnection());
      final created = DateTime.utc(2026, 11, 1, 8).millisecondsSinceEpoch;
      final done = DateTime.utc(2026, 11, 10, 8).millisecondsSinceEpoch;
      await old.customStatement(
        'INSERT INTO settings (id, updated_at) VALUES (1, 0)',
      );
      await old.customStatement(
        'INSERT INTO tasks (id, title, priority, weight, status, created_at, '
        'updated_at, completed_at) VALUES '
        "('a', 'Pay the bill', 3, 2, 0, $created, $created, NULL), "
        "('b', 'Roof', 2, 2, 1, $created, $done, $done)",
      );
      await old.close();

      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);
      final upgradeDay = LocalDate(2026, 11, 20);
      await DriftWaitingRepository(db).rollover(upgradeDay);

      final rows = await (db.select(
        db.tasks,
      )..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
      // Not the creation day: the old tasks do not jump to the top.
      expect(rows[0].waitingSince, upgradeDay);
      expect(rows[0].updatedAt, DateTime.utc(2026, 11, 1, 8));
      // A done task does not wait.
      expect(rows[1].waitingSince, isNull);
      expect(
        (await db.select(db.settingsTable).getSingle()).agingAsOf,
        upgradeDay,
      );
    });

    test('schema 1 migrates to 7 in one go', () async {
      final schema = await verifier.schemaAt(1);
      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);

      await verifier.migrateAndValidate(db, 7);
    });
  });

  group('columns match docs/03 Data Model.md', () {
    test('tasks', () async {
      expect(await columnsOf('tasks'), {
        'id': 'TEXT NOT NULL',
        'title': 'TEXT NOT NULL',
        'notes': 'TEXT',
        'priority': 'INTEGER NOT NULL',
        'weight': 'INTEGER NOT NULL',
        'due_date': 'TEXT',
        'is_focused': 'INTEGER NOT NULL',
        'focused_at': 'INTEGER',
        'pinned_date': 'TEXT',
        'not_before': 'TEXT',
        'status': 'INTEGER NOT NULL',
        'created_at': 'INTEGER NOT NULL',
        'updated_at': 'INTEGER NOT NULL',
        'completed_at': 'INTEGER',
        'completed_on_plan': 'INTEGER NOT NULL',
        'completed_plan_date': 'TEXT',
        'deleted_at': 'INTEGER',
        'recurrence': 'TEXT',
        'series_id': 'TEXT',
        'occurrence_date': 'TEXT',
        'allowed_weekdays': 'TEXT',
        'waiting_since': 'TEXT',
      });
    });

    test('settings', () async {
      expect(await columnsOf('settings'), {
        'id': 'INTEGER NOT NULL',
        'priority_scale': 'INTEGER NOT NULL',
        'weekly_capacity': 'TEXT NOT NULL',
        'max_overflow_per_day': 'INTEGER NOT NULL',
        'planning_horizon_days': 'INTEGER NOT NULL',
        'urgency_soon_days': 'INTEGER NOT NULL',
        'urgency_near_days': 'INTEGER NOT NULL',
        'focus_visible_limit': 'INTEGER NOT NULL',
        'day_start_hour': 'INTEGER NOT NULL',
        'aging_as_of': 'TEXT',
        'updated_at': 'INTEGER NOT NULL',
      });
    });

    test('day_overrides', () async {
      expect(await columnsOf('day_overrides'), {
        'date': 'TEXT NOT NULL',
        'capacity': 'INTEGER NOT NULL',
        'note': 'TEXT',
        'updated_at': 'INTEGER NOT NULL',
        'deleted_at': 'INTEGER',
      });
    });

    test('indexes on tasks', () async {
      final rows = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'index' "
            "AND tbl_name = 'tasks' AND name LIKE 'idx_%' ORDER BY name",
          )
          .get();
      expect(rows.map((row) => row.read<String>('name')), [
        'idx_tasks_due',
        'idx_tasks_series',
        'idx_tasks_status',
      ]);
    });
  });

  group('settings row', () {
    test('is seeded on create with the domain defaults', () async {
      final row = await db.select(db.settingsTable).getSingle();
      final defaults = Settings();

      expect(row.id, 1);
      expect(row.priorityScale, defaults.priorityScale);
      expect(row.weeklyCapacity, defaults.weeklyCapacity);
      expect(row.maxOverflowPerDay, defaults.maxOverflowPerDay);
      expect(row.planningHorizonDays, defaults.planningHorizonDays);
      expect(row.urgencySoonDays, defaults.urgencySoonDays);
      expect(row.urgencyNearDays, defaults.urgencyNearDays);
      expect(row.focusVisibleLimit, defaults.focusVisibleLimit);
      expect(row.dayStartHour, defaults.dayStartHour);
      expect(row.agingAsOf, isNull);
      expect(row.updatedAt, AppDatabase.seedTimestamp);
    });

    test('a second row is rejected', () async {
      final second = SettingsTableCompanion.insert(
        id: const Value(2),
        updatedAt: AppDatabase.seedTimestamp,
      );
      await expectLater(
        db.into(db.settingsTable).insert(second),
        throwsA(anything),
      );
      expect(await db.select(db.settingsTable).get(), hasLength(1));
    });
  });

  group('tasks', () {
    test('a minimal row gets the defaults', () async {
      await db.into(db.tasks).insert(taskRow());
      final row = await db.select(db.tasks).getSingle();

      expect(row.isFocused, isFalse);
      expect(row.weight, 2);
      expect(row.completedOnPlan, isFalse);
      expect(row.status, TaskStatus.active);
      expect(row.notes, isNull);
      expect(row.dueDate, isNull);
      expect(row.focusedAt, isNull);
      expect(row.pinnedDate, isNull);
      expect(row.notBefore, isNull);
      expect(row.allowedWeekdays, isNull);
      expect(row.waitingSince, isNull);
      expect(row.completedAt, isNull);
      expect(row.deletedAt, isNull);
    });

    test('a full row is read back as written', () async {
      final at = DateTime.utc(2026, 11, 13, 9, 15, 30, 250);
      final written = TaskRow(
        id: 'b',
        title: 'File the report',
        notes: 'with the appendix',
        priority: 1,
        weight: 4,
        dueDate: LocalDate(2026, 11, 20),
        isFocused: true,
        focusedAt: at,
        pinnedDate: LocalDate(2026, 11, 18),
        notBefore: LocalDate(2026, 11, 14),
        status: TaskStatus.done,
        createdAt: at,
        updatedAt: at,
        completedAt: at,
        completedOnPlan: true,
        deletedAt: at,
        allowedWeekdays: const {3, 4},
        waitingSince: LocalDate(2026, 11, 12),
      );
      await db.into(db.tasks).insert(written);

      final read = await db.select(db.tasks).getSingle();
      // A row compares its set by identity, so the set is checked apart.
      expect(read.allowedWeekdays, {3, 4});
      expect(
        read.copyWith(allowedWeekdays: const Value(null)),
        written.copyWith(allowedWeekdays: const Value(null)),
      );
    });

    test('dates are ISO text and instants are epoch milliseconds', () async {
      final at = DateTime.utc(2026, 11, 13, 8);
      await db
          .into(db.tasks)
          .insert(
            taskRow().copyWith(
              dueDate: Value(LocalDate(2026, 11, 20)),
              status: const Value(TaskStatus.done),
              completedAt: Value(at),
            ),
          );
      final raw = await db
          .customSelect(
            'SELECT due_date, status, created_at, completed_at FROM tasks',
          )
          .getSingle();

      expect(raw.data, {
        'due_date': '2026-11-20',
        'status': 1,
        'created_at': at.millisecondsSinceEpoch,
        'completed_at': at.millisecondsSinceEpoch,
      });
    });

    test('the id is unique', () async {
      await db.into(db.tasks).insert(taskRow());
      await expectLater(db.into(db.tasks).insert(taskRow()), throwsA(anything));
    });
  });

  test('a day override is keyed by its date', () async {
    final date = LocalDate(2026, 12, 25);
    final at = DateTime.utc(2026, 11, 13, 8);
    await db
        .into(db.dayOverrides)
        .insert(
          DayOverridesCompanion.insert(
            date: date,
            capacity: 0,
            note: const Value('holiday'),
            updatedAt: at,
          ),
        );
    await db
        .into(db.dayOverrides)
        .insertOnConflictUpdate(
          DayOverridesCompanion.insert(date: date, capacity: 2, updatedAt: at),
        );

    final row = await db.select(db.dayOverrides).getSingle();
    expect(row.date, date);
    expect(row.capacity, 2);
    expect(row.deletedAt, isNull);
  });
}
