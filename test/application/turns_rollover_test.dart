import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tasks_order/application/providers.dart';
import 'package:tasks_order/application/task_actions.dart';
import 'package:tasks_order/data/db/database.dart';
import 'package:tasks_order/data/repository/drift_settings_repository.dart';
import 'package:tasks_order/data/repository/drift_task_repository.dart';
import 'package:tasks_order/data/repository/drift_waiting_repository.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/plan.dart';
import 'package:tasks_order/domain/model/priority_labels.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/planner/planner.dart';

import '../data/test_database.dart';

/// Levels of the table (ADR-17).
const _critical = 2;
const _high = 3;
const _normal = PriorityLabels.normal;
const _low = 7;

/// The day rollover of turns by waiting (D24, ADR-26; T-1203). Scenario
/// numbers refer to "Test scenarios" in docs/04 Planner Algorithm.md.
void main() {
  // A Monday.
  final monday = LocalDate(2026, 11, 16);
  final epoch = DateTime.utc(2026, 11, 1, 8);

  late AppDatabase db;
  late DriftTaskRepository tasks;
  late DriftSettingsRepository settings;
  late DriftWaitingRepository waiting;

  setUp(() {
    db = newTestDatabase();
    tasks = DriftTaskRepository(db);
    settings = DriftSettingsRepository(db);
    waiting = DriftWaitingRepository(db);
  });
  tearDown(() => db.close());

  Settings capacity(int perDay) =>
      Settings(weeklyCapacity: List.filled(7, perDay));

  /// Stores tasks created in this order, all waiting since [since].
  Future<void> add(List<(String, int)> idsAndLevels, LocalDate since) async {
    for (final (i, (id, level)) in idsAndLevels.indexed) {
      final task = Task.create(
        id: id,
        title: id,
        priority: level,
        now: epoch.add(Duration(minutes: i)),
        waitingSince: since,
      );
      await tasks.upsert(task, task.createdAt);
    }
  }

  Future<LocalDate?> since(String id) async =>
      (await tasks.getById(id))!.waitingSince;

  /// Today's list as the app would show it on [day].
  Future<List<String>> listOn(LocalDate day) async {
    final all = await tasks.watchAll().first;
    final current = await settings.watch().first;
    final plan = const Planner().plan(
      activeTasks: [...all.where((t) => !t.isDone)],
      settings: current,
      overrides: const {},
      today: day,
      completedTodayWeight: Planner.completedTodayWeightOf(
        all,
        today: day,
        settings: current,
      ),
    );
    return [for (final e in plan.days.first.entries) e.taskId];
  }

  test('71. shown and not done waits again; done and not shown stay', () async {
    await settings.save(capacity(2), epoch);
    await add([('k', _high), ('n', _normal), ('l', _low)], monday);
    await waiting.rollover(monday);
    expect(await listOn(monday), ['k', 'n']);

    // K done from the list on Monday, N left undone, L never shown.
    await tasks.complete(
      'k',
      DateTime(2026, 11, 16, 18),
      onPlan: true,
      plannedDate: monday,
      today: monday,
    );
    final tuesday = monday.addDays(1);
    await waiting.rollover(tuesday);

    expect(await since('n'), tuesday);
    expect(await since('k'), monday);
    expect(await since('l'), monday);
    expect(await waiting.watchAgingAsOf().first, tuesday);
    // A machine step: the task looks untouched (undo of a series, T-713).
    final n = (await tasks.getById('n'))!;
    expect(n.updatedAt, n.createdAt);
  });

  test('72. days the app was not opened are replayed one by one', () async {
    await settings.save(capacity(1), epoch);
    await add([('a', _normal), ('b', _normal), ('c', _normal)], monday);
    await waiting.rollover(monday);

    await waiting.rollover(monday.addDays(3));

    // Monday A (oldest), Tuesday B (waited longer), Wednesday C.
    expect(await since('a'), monday.addDays(1));
    expect(await since('b'), monday.addDays(2));
    expect(await since('c'), monday.addDays(3));
    expect(await listOn(monday.addDays(3)), ['a']);
  });

  test('a gap longer than a year replays its last 366 days', () async {
    await settings.save(capacity(1), epoch);
    final long = monday.addDays(-1000);
    await add([('a', _normal)], long);
    await waiting.rollover(long);

    await waiting.rollover(monday);

    // Placed every day, so it waits from today; the replay started at
    // `today - 366`, not 1000 days back.
    expect(await since('a'), monday);
    expect(await waiting.watchAgingAsOf().first, monday);
  });

  test("73. the owner's rotation: L on days 12, 24 and 36", () async {
    await settings.save(capacity(1), epoch);
    await add([
      ('h1', _critical),
      ('h2', _critical),
      ('h3', _critical),
      ('l', 10),
    ], monday);

    final lists = <String>[];
    for (var day = 0; day < 36; day++) {
      final today = monday.addDays(day);
      await waiting.rollover(today);
      lists.add((await listOn(today)).single);
    }

    expect(lists.take(13), [
      'h1', 'h2', 'h3', 'h1', 'h2', 'h3', 'h1', 'h2', 'h3', 'h1', 'h2', //
      'l', 'h3',
    ]);
    expect(
      [
        for (final (i, id) in lists.indexed)
          if (id == 'l') i + 1,
      ],
      [12, 24, 36],
    );
  });

  group('74. nothing to replay', () {
    test('a second pass on the same day changes nothing', () async {
      await settings.save(capacity(1), epoch);
      await add([('a', _normal), ('b', _normal)], monday);
      await waiting.rollover(monday);
      await waiting.rollover(monday.addDays(1));
      final before = await tasks.watchAll().first;

      await waiting.rollover(monday.addDays(1));

      expect(await tasks.watchAll().first, before);
    });

    test('a processed day after today (clock moved back): nothing', () async {
      await settings.save(capacity(1), epoch);
      await add([('a', _normal)], monday);
      await waiting.rollover(monday.addDays(5));

      await waiting.rollover(monday.addDays(2));

      expect(await since('a'), monday);
      expect(await waiting.watchAgingAsOf().first, monday.addDays(5));
    });
  });

  group('in the app', () {
    late ProviderContainer container;
    late DateTime now;

    setUp(() {
      now = DateTime(2026, 11, 16, 10);
      container = ProviderContainer.test(
        overrides: [
          databaseProvider.overrideWithValue(db),
          clockProvider.overrideWithValue(() => now),
        ],
      );
      container.listen(planProvider, (_, _) {});
    });

    /// The plan once the streams and the pass have settled.
    Future<AsyncValue<Plan>> settled() async {
      for (var i = 0; i < 20; i++) {
        await pumpEventQueue();
      }
      return container.read(planProvider);
    }

    test('the pass runs at start; the plan waits for it', () async {
      await settings.save(capacity(1), epoch);
      await add([('a', _normal), ('b', _normal)], monday);
      // Before the pass the processed day is unknown: no plan yet.
      expect(container.read(planProvider).hasValue, isFalse);

      final plan = await settled();

      expect(plan.requireValue.today, monday);
      expect(await waiting.watchAgingAsOf().first, monday);
    });

    test('the pass runs when the day changes', () async {
      await settings.save(capacity(1), epoch);
      await add([('a', _normal), ('b', _normal)], monday);
      expect(
        (await settled()).requireValue.days.first.entries.single.taskId,
        'a',
      );

      // Monday passes with A not done: A waits again, B goes first.
      now = DateTime(2026, 11, 17, 10);
      container.invalidate(todayProvider);
      final plan = (await settled()).requireValue;

      expect(plan.today, monday.addDays(1));
      expect(plan.days.first.entries.single.taskId, 'b');
      expect(await since('a'), monday.addDays(1));
      expect(await waiting.watchAgingAsOf().first, monday.addDays(1));
    });

    test('quick add: a new task waits from the day it is added', () async {
      await settled();
      await container
          .read(taskActionsProvider)
          .add(title: 'x', priority: _normal);

      final added = (await tasks.watchAll().first).single;
      expect(added.waitingSince, monday);
    });
  });
}
