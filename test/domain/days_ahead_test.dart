import 'package:flutter_test/flutter_test.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/plan.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/planner/days_ahead.dart';
import 'package:tasks_order/domain/planner/planner.dart';
import 'package:tasks_order/domain/planner/waiting_rollover.dart';

/// What the widget and the morning notification show for the coming days
/// (D2, D24): the list the app will show on each day if nothing more is
/// done. Found on the emulator: the widget showed the forecast of the Plan
/// screen, which takes today's tasks as done, and changed when the app was
/// opened on the next day.
void main() {
  // A Monday.
  final monday = LocalDate(2026, 11, 30);
  final epoch = DateTime.utc(2026, 11, 1, 8);
  final settings = Settings(weeklyCapacity: List.filled(7, 1));

  Task task(String id, int level, {int age = 0}) => Task.create(
    id: id,
    title: id,
    priority: level,
    now: epoch.add(Duration(minutes: age)),
    waitingSince: monday,
  );

  Plan planOf(List<Task> tasks, LocalDate today) => const Planner().plan(
    activeTasks: [...tasks.where((t) => !t.isDone)],
    settings: settings,
    overrides: const {},
    today: today,
    completedTodayWeight: Planner.completedTodayWeightOf(
      tasks,
      today: today,
      settings: settings,
    ),
  );

  List<String> lists(List<PlannedDay> days) => [
    for (final day in days) [for (final e in day.entries) e.taskId].join('+'),
  ];

  final tasks = [task('k', 3), task('n', 5, age: 1), task('l', 7, age: 2)];

  test('nothing done: the lists the app will show day by day', () {
    final days = daysIfUntouched(
      plan: planOf(tasks, monday),
      tasks: tasks,
      settings: settings,
      overrides: const {},
    );

    // As seen on the emulator: K left undone gives way on Thursday, L gets
    // Saturday. The Plan screen forecast says K, N, L, K, ... instead.
    expect(lists(days), ['k', 'k', 'k', 'n', 'k', 'l', 'k']);
    expect(
      [
        for (final p in planOf(tasks, monday).days.take(3))
          p.entries.single.taskId,
      ],
      ['k', 'n', 'l'],
    );
  });

  test('each day is what the rollover pass and the plan give then', () {
    final days = daysIfUntouched(
      plan: planOf(tasks, monday),
      tasks: tasks,
      settings: settings,
      overrides: const {},
    );
    for (var offset = 1; offset < 7; offset++) {
      final day = monday.addDays(offset);
      final changes = const WaitingRollover().replay(
        tasks: tasks,
        settings: settings,
        overrides: const {},
        agingAsOf: monday,
        today: day,
      );
      final rolled = [
        for (final t in tasks)
          t.copyWith(waitingSince: changes[t.id] ?? t.waitingSince),
      ];

      expect(days[offset], planOf(rolled, day).days.first, reason: '$day');
    }
  });

  test("today's completions count: a task done today is gone", () {
    final done = [
      tasks[0].complete(DateTime(2026, 11, 30, 18), onPlan: true),
      tasks[1],
      tasks[2],
    ];

    final days = daysIfUntouched(
      plan: planOf(done, monday),
      tasks: done,
      settings: settings,
      overrides: const {},
      days: 3,
    );

    // Today keeps its slot empty (D19). Tuesday N; Wednesday N again: N
    // starts over (5) and L has waited two days (7 - 2): an equal score, so
    // the higher own level goes first.
    expect(lists(days), ['', 'n', 'n']);
  });

  test('a pinned task left undone stays on every next day, first', () {
    final pinned = [
      task('p', 7, age: 3).copyWith(pinnedDate: monday),
      ...tasks,
    ];

    final days = daysIfUntouched(
      plan: planOf(pinned, monday),
      tasks: pinned,
      settings: settings,
      overrides: const {},
    );

    // A pin in the past means today (docs/04): the pin is on each day and
    // takes its only slot, so nothing else is filled in.
    expect(lists(days), List.filled(7, 'p'));
  });
}
