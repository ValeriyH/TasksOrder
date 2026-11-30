import 'package:tasks_order/domain/model/day_override.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/plan.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/planner/planner.dart';
import 'package:tasks_order/domain/planner/waiting_rollover.dart';

/// Today's list of each of the coming days as the app will show it on that
/// day if nothing more is done: for what is seen outside the app, the
/// home-screen widget and the morning notification (D2, D24).
///
/// The Plan screen is a forecast that takes every task placed on a day as
/// done. Outside the app nothing can be done, so a task left on today's list
/// is still there tomorrow, and turns by waiting move the order on. Each day
/// is computed as the app computes it when it is opened then: the day
/// rollover pass replays the days before ([WaitingRollover.replay]), then the
/// planner plans that day. The cache is rewritten on every change, so at the
/// day start it holds the outcome of the last state of the day.
///
/// [plan] is the plan of today (its first day is kept as it is); [tasks] are
/// the stored tasks outside the Trash, done ones included.
List<PlannedDay> daysIfUntouched({
  required Plan plan,
  required List<Task> tasks,
  required Settings settings,
  required Map<LocalDate, DayOverride> overrides,
  int days = 7,
}) {
  if (plan.days.isEmpty) return const [];
  final result = <PlannedDay>[plan.days.first];
  var current = tasks;
  for (var offset = 1; offset < days; offset++) {
    final day = plan.today.addDays(offset);
    final changes = const WaitingRollover().replay(
      tasks: current,
      settings: settings,
      overrides: overrides,
      agingAsOf: day.addDays(-1),
      today: day,
    );
    if (changes.isNotEmpty) {
      current = [
        for (final task in current)
          if (changes[task.id] case final since?)
            task.copyWith(waitingSince: since)
          else
            task,
      ];
    }
    final next = const Planner().plan(
      activeTasks: [
        for (final task in current)
          if (!task.isDone) task,
      ],
      settings: settings,
      overrides: overrides,
      today: day,
      completedTodayWeight: Planner.completedTodayWeightOf(
        current,
        today: day,
        settings: settings,
      ),
    );
    if (next.days.isEmpty) break;
    result.add(next.days.first);
  }
  return result;
}
