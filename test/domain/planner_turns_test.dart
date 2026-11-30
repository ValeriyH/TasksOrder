import 'package:flutter_test/flutter_test.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/plan.dart';
import 'package:tasks_order/domain/model/priority_labels.dart';
import 'package:tasks_order/domain/model/recurrence.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/planner/planner.dart';

/// Levels of the table (ADR-17), as scale 5 offers them.
const _catastrophic = 1;
const _critical = 2;
const _high = 3;
const _normal = PriorityLabels.normal;
const _low = 7;

/// Weekdays, Monday = 0.
const _sat = 5;

/// Turns by waiting (D24, ADR-26; T-1201). Scenario numbers refer to "Test
/// scenarios" in docs/04 Planner Algorithm.md. Scale 5, capacity 1 on every
/// day, today is Monday 2026-11-16 unless a test says otherwise.
void main() {
  final today = LocalDate(2026, 11, 16);
  final epoch = DateTime.utc(2026, 11, 1);
  final now = DateTime.utc(2026, 11, 16, 9);
  LocalDate day(int offset) => today.addDays(offset);

  final everyDayOne = Settings(
    weeklyCapacity: const [1, 1, 1, 1, 1, 1, 1],
    planningHorizonDays: 30,
  );

  /// A task that has waited [waited] days by today (0: since today).
  Task task(
    String id, {
    int level = _normal,
    int age = 0,
    int waited = 0,
    LocalDate? due,
    LocalDate? notBefore,
    Set<int>? only,
  }) => Task.create(
    id: id,
    title: id,
    priority: level,
    dueDate: due,
    now: epoch.add(Duration(minutes: age)),
    waitingSince: day(-waited),
  ).copyWith(notBefore: notBefore, allowedWeekdays: only);

  Plan plan(List<Task> tasks, {Settings? settings}) => const Planner().plan(
    activeTasks: tasks,
    settings: settings ?? everyDayOne,
    overrides: const {},
    today: today,
  );

  /// The stored tasks of each day, from today: `['a', 'b', ...]`, one per
  /// day with capacity 1; a day without a task is `-`.
  List<String> rows(Plan plan, {int days = 10}) => [
    for (final d in plan.days.take(days))
      d.entries.isEmpty
          ? '-'
          : [for (final e in d.entries) e.isGhost ? '${e.taskId}*' : e.taskId]
                .join('+'),
  ];

  group('61. waiting since today changes nothing', () {
    test('an explicit today gives the plan of null', () {
      final fresh = [
        task('k', level: _high, age: 1),
        task('n', age: 2),
        task('l', level: _low, age: 3, due: day(4)),
        task('c', level: _critical, age: 4),
        task('x', level: _catastrophic, age: 5),
      ];
      final unset = [for (final t in fresh) t.copyWith(waitingSince: null)];

      expect(plan(fresh), plan(unset));
      expect(rows(plan(unset), days: 5), ['x', 'c', 'k', 'l', 'n']);
    });

    test('a waiting start before today shifts every task alike', () {
      final fresh = [
        task('k', level: _high, age: 1),
        task('n', age: 2),
        task('l', level: _low, age: 3),
      ];
      final waitedAlike = [
        for (final t in fresh) t.copyWith(waitingSince: day(-5)),
      ];

      expect(rows(plan(waitedAlike)), rows(plan(fresh)));
    });
  });

  test('62. a Normal task waiting 4 days goes before a fresh Critical', () {
    final p = plan([
      task('critical', level: _critical, age: 1),
      task('normal', age: 2, waited: 4),
    ]);

    expect(rows(p, days: 2), ['normal', 'critical']);
  });

  test('63. at an equal score the own level decides', () {
    final p = plan([
      task('low', level: _low, age: 1, waited: 6),
      task('critical', level: _critical, age: 2, waited: 1),
    ]);

    expect(rows(p, days: 2), ['critical', 'low']);
  });

  test('64. no floor: a Low waiting 9 days beats a Critical waiting 3', () {
    final p = plan([
      task('critical', level: _critical, age: 1, waited: 3),
      task('low', level: _low, age: 2, waited: 9),
    ]);

    expect(rows(p, days: 2), ['low', 'critical']);
  });

  group('65. Catastrophic', () {
    test('a fresh level 1 beats a Low waiting 30 days', () {
      final p = plan([
        task('low', level: _low, age: 1, waited: 30),
        task('top', level: _catastrophic, age: 2),
      ]);

      expect(rows(p, days: 2), ['top', 'low']);
    });

    test('level 1 does not age: by due date, then age', () {
      final p = plan([
        task('old', level: _catastrophic, age: 1),
        task('waited', level: _catastrophic, age: 2, waited: 10),
        task('due', level: _catastrophic, age: 3, due: day(20)),
      ]);

      expect(rows(p, days: 3), ['due', 'old', 'waited']);
    });
  });

  group('66. the waiting is taken off the boosted level', () {
    test('a High due in 2 days goes before a High without a date', () {
      final p = plan([
        task('plain', level: _high, age: 1, waited: 3),
        task('due', level: _high, age: 2, waited: 3, due: day(2)),
      ]);

      expect(rows(p, days: 2), ['due', 'plain']);
    });

    test('without the boost the scores are equal: the due date decides', () {
      final p = plan(
        [
          task('plain', level: _high, age: 1, waited: 3),
          task('due', level: _high, age: 2, waited: 3, due: day(2)),
        ],
        settings: everyDayOne.copyWith(urgencySoonDays: 0, urgencyNearDays: 0),
      );

      expect(rows(p, days: 2), ['due', 'plain']);
    });
  });

  group('67. release', () {
    test('a Critical released in 3 days takes its release day', () {
      final p = plan([
        for (var i = 0; i < 6; i++) task('low$i', level: _low, age: i),
        task('critical', level: _critical, age: 9, notBefore: day(3)),
      ]);

      expect(rows(p, days: 6), [
        'low0',
        'low1',
        'low2',
        'critical',
        'low3',
        'low4',
      ]);
    });

    test('a release date counts over an earlier waiting start', () {
      // Waits since 10 days ago, but is released only in 2 days: it has
      // waited 0 days then, like the fresh Normal tasks, and is younger.
      final p = plan([
        task('released', age: 9, waited: 10, notBefore: day(2)),
        for (var i = 0; i < 5; i++) task('n$i', age: i),
      ]);

      expect(rows(p, days: 6), ['n0', 'n1', 'n2', 'n3', 'n4', 'released']);
    });

    test('a ghost waits from its own release date', () {
      final weekly = Recurrence.interval(
        every: 1,
        unit: RecurrenceUnit.week,
        anchor: today,
      );
      // The series is the oldest task: without waiting its repeat would take
      // day 7, the day it is released.
      final series = task(
        'w',
        age: 0,
      ).setRecurrence(weekly, today: today, now: now);
      final p = plan([
        series,
        for (var i = 0; i < 12; i++) task('n$i', age: i + 1),
      ]);

      expect(rows(p, days: 14), [
        'w', 'n0', 'n1', 'n2', 'n3', 'n4', 'n5', 'n6', //
        'n7', 'n8', 'n9', 'n10', 'n11', 'w*',
      ]);
    });
  });

  test('68. a Low "only Sat" waiting two weeks takes this Saturday', () {
    final p = plan([
      for (var i = 0; i < 10; i++) task('h$i', level: _high, age: i),
      task('sat', level: _low, age: 20, waited: 14, only: {_sat}),
    ]);

    final saturday = p.days.firstWhere((d) => d.date.weekday == _sat);
    expect(saturday.date, LocalDate(2026, 11, 21));
    expect([for (final e in saturday.entries) e.taskId], ['sat']);
  });

  group('69. the forecast', () {
    final low = task('low', level: _low, age: 9, waited: 6);
    final highs = [
      for (var i = 0; i < 3; i++) task('h$i', level: _high, age: i),
    ];

    test('the Low waiting 6 days first, then the High tasks', () {
      expect(rows(plan([low, ...highs]), days: 4), ['low', 'h0', 'h1', 'h2']);
    });

    test('raising the Low to Normal keeps its waiting: it stays first', () {
      final raised = low.copyWith(priority: _normal);

      expect(raised.waitingSince, low.waitingSince);
      expect(rows(plan([raised, ...highs]), days: 4), [
        'low',
        'h0',
        'h1',
        'h2',
      ]);
    });

    test('a task placed on a day counts as done; the rest keep waiting', () {
      // Two High tasks waiting 4 days (score -1) and two fresh Critical (2):
      // the High ones take days 0 and 1, the Critical ones follow.
      final p = plan([
        task('c0', level: _critical, age: 0),
        task('c1', level: _critical, age: 1),
        task('h0', level: _high, age: 2, waited: 4),
        task('h1', level: _high, age: 3, waited: 4),
      ]);

      expect(rows(p, days: 4), ['h0', 'h1', 'c0', 'c1']);
    });
  });

  group('70. determinism and performance with waiting', () {
    final daily = Recurrence.interval(
      every: 1,
      unit: RecurrenceUnit.day,
      anchor: today,
    );
    List<Task> manyTasks() => [
      for (var i = 0; i < 500; i++)
        () {
          final t = task(
            't$i',
            level: 1 + i % 10,
            age: i,
            // A spread of starts without a random source: 0..36 days.
            waited: (i * 7919) % 37,
            due: i % 3 == 0 ? day(i % 120 - 5) : null,
          );
          return i % 25 == 0
              ? t.setRecurrence(daily, today: today, now: now)
              : t;
        }(),
    ];
    final settings = Settings();

    test('the same plan twice', () {
      final tasks = manyTasks();

      expect(plan(tasks, settings: settings), plan(tasks, settings: settings));
      expect(
        plan(tasks.reversed.toList(), settings: settings),
        plan(tasks, settings: settings),
      );
    });

    test('500 tasks with 20 daily series over 90 days in under 50 ms', () {
      final tasks = manyTasks();
      plan(tasks, settings: settings);
      var best = const Duration(days: 1);
      for (var i = 0; i < 5; i++) {
        final watch = Stopwatch()..start();
        plan(tasks, settings: settings);
        watch.stop();
        if (watch.elapsed < best) best = watch.elapsed;
      }

      expect(best, lessThan(const Duration(milliseconds: 50)));
    });
  });
}
