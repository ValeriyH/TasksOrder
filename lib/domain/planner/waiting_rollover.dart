import 'package:tasks_order/domain/model/day_override.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/planner/planner.dart';

/// The day rollover of turns by waiting (D24, ADR-26): which stored tasks
/// start waiting again because they were on the list of a day that has
/// passed. See "What is stored and the rollover" in
/// docs/04 Planner Algorithm.md.
///
/// A pure function like the planner; the repository runs it and writes the
/// result in one transaction.
class WaitingRollover {
  const WaitingRollover();

  /// The longest gap replayed: a gap longer than that replays its last days.
  static const maxReplayDays = 366;

  /// The new `Task.waitingSince` of the tasks that change, by id, when the
  /// days from [agingAsOf] to the day before [today] are processed.
  ///
  /// [tasks] are the stored tasks outside the Trash, done ones included
  /// (they keep the list of the day they were done on stable, D19).
  ///
  /// - [agingAsOf] null (a new store, an upgrade, an old backup): nothing is
  ///   replayed, every active task without a start waits since [today].
  /// - [agingAsOf] on or after [today]: nothing to do (also when the clock
  ///   was moved back).
  /// - Else each day `Y` from [agingAsOf] (at most [maxReplayDays] back) is
  ///   planned as it was, one day of horizon; the stored tasks on its list
  ///   wait again from `Y + 1`. An active task without a start waits from the
  ///   first replayed day; a task that started waiting after `Y` did not
  ///   exist on `Y`.
  Map<String, LocalDate> replay({
    required List<Task> tasks,
    required Settings settings,
    required Map<LocalDate, DayOverride> overrides,
    required LocalDate? agingAsOf,
    required LocalDate today,
  }) {
    if (agingAsOf != null && agingAsOf >= today) return const {};
    final earliest = today.addDays(-maxReplayDays);
    final from = agingAsOf == null
        ? today
        : (agingAsOf < earliest ? earliest : agingAsOf);

    final changes = <String, LocalDate>{};
    final active = <String, Task>{};
    for (final task in tasks) {
      if (task.isDone || task.isDeleted) continue;
      if (task.waitingSince == null) {
        changes[task.id] = from;
        active[task.id] = task.copyWith(waitingSince: from);
      } else {
        active[task.id] = task;
      }
    }

    final oneDay = settings.copyWith(planningHorizonDays: 1);
    for (var day = from; day < today; day = day.addDays(1)) {
      final plan = const Planner().plan(
        activeTasks: [
          for (final task in active.values)
            if (task.waitingSince! <= day) task,
        ],
        settings: oneDay,
        overrides: overrides,
        today: day,
        completedTodayWeight: Planner.completedTodayWeightOf(
          tasks,
          today: day,
          settings: settings,
        ),
      );
      final next = day.addDays(1);
      for (final entry in plan.days.first.entries) {
        // A ghost is not stored; pinned and forced entries count as shown.
        if (entry.isGhost) continue;
        final task = active[entry.taskId]!;
        active[entry.taskId] = task.copyWith(waitingSince: next);
        changes[entry.taskId] = next;
      }
    }
    return changes;
  }
}
