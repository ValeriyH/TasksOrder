import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart'
    show ProviderListenableSelect;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:tasks_order/data/db/database.dart';
import 'package:tasks_order/data/repository/drift_day_override_repository.dart';
import 'package:tasks_order/data/repository/drift_settings_repository.dart';
import 'package:tasks_order/data/repository/drift_task_repository.dart';
import 'package:tasks_order/data/repository/drift_waiting_repository.dart';
import 'package:tasks_order/domain/model/day_override.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/plan.dart';
import 'package:tasks_order/domain/model/series.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/planner/days_ahead.dart';
import 'package:tasks_order/domain/planner/planner.dart';
import 'package:tasks_order/domain/repository/day_override_repository.dart';
import 'package:tasks_order/domain/repository/settings_repository.dart';
import 'package:tasks_order/domain/repository/task_repository.dart';
import 'package:tasks_order/domain/repository/waiting_repository.dart';

part 'providers.g.dart';

/// Gives the current instant. Tests override [clockProvider] with a fixed one.
typedef Clock = DateTime Function();

/// The clock every `now` passed to a repository comes from.
@Riverpod(keepAlive: true)
Clock clock(Ref ref) => DateTime.now;

/// The local store. Tests override it with an in-memory database.
@Riverpod(keepAlive: true)
AppDatabase database(Ref ref) {
  final db = AppDatabase.open();
  ref.onDispose(db.close);
  return db;
}

@Riverpod(keepAlive: true)
TaskRepository taskRepository(Ref ref) =>
    DriftTaskRepository(ref.watch(databaseProvider));

@Riverpod(keepAlive: true)
SettingsRepository settingsRepository(Ref ref) =>
    DriftSettingsRepository(ref.watch(databaseProvider));

@Riverpod(keepAlive: true)
DayOverrideRepository dayOverrideRepository(Ref ref) =>
    DriftDayOverrideRepository(ref.watch(databaseProvider));

@Riverpod(keepAlive: true)
WaitingRepository waitingRepository(Ref ref) =>
    DriftWaitingRepository(ref.watch(databaseProvider));

/// Active and done tasks, without the Trash.
///
/// The plan needs both kinds: the active ones to place and the done ones to
/// count today's completions. Taking them from one stream means a completion
/// arrives as one change, so the plan never sees the task gone while the
/// count is still the old one.
@Riverpod(keepAlive: true)
Stream<List<Task>> allTasks(Ref ref) =>
    ref.watch(taskRepositoryProvider).watchAll();

/// Deleted tasks, the most recently deleted first (D14).
@riverpod
Stream<List<Task>> trash(Ref ref) =>
    ref.watch(taskRepositoryProvider).watchTrash();

/// Tasks still to do, oldest first.
@Riverpod(keepAlive: true)
AsyncValue<List<Task>> activeTasks(Ref ref) => ref
    .watch(allTasksProvider)
    .whenData((tasks) => [...tasks.where((task) => !task.isDone)]);

/// The planning settings.
@Riverpod(keepAlive: true)
Stream<Settings> settings(Ref ref) =>
    ref.watch(settingsRepositoryProvider).watch();

/// Capacity overrides keyed by date.
@Riverpod(keepAlive: true)
Stream<Map<LocalDate, DayOverride>> dayOverrides(Ref ref) =>
    ref.watch(dayOverrideRepositoryProvider).watchAll();

/// The calendar day the user is in: it starts at `Settings.dayStartHour`
/// (D15).
///
/// A timer recomputes it at the next day start, so the plan rolls over while
/// the app is open; a change of `dayStartHour` recomputes it and re-arms the
/// timer. Listeners are notified only when the date really changes.
@Riverpod(keepAlive: true)
AsyncValue<LocalDate> today(Ref ref) {
  final dayStartHour = ref.watch(
    settingsProvider.select(
      (settings) => settings.whenData((value) => value.dayStartHour),
    ),
  );
  final now = ref.watch(clockProvider)().toLocal();

  final hour = dayStartHour.value;
  if (hour != null) {
    // A timer that fires a little early finds the same date and arms a short
    // one for the rest; a late one (the device slept) finds the new date.
    final timer = Timer(
      _nextDayStart(now, hour).difference(now),
      ref.invalidateSelf,
    );
    ref.onDispose(timer.cancel);
  }
  return dayStartHour.whenData((hour) => LocalDate.todayFor(now, hour));
}

/// The first moment after [now] (local time) when the clock shows
/// [dayStartHour]:00.
DateTime _nextDayStart(DateTime now, int dayStartHour) {
  final sameDay = DateTime(now.year, now.month, now.day, dayStartHour);
  if (sameDay.isAfter(now)) return sameDay;
  // Built from calendar fields, not by adding 24 hours: a DST switch must not
  // move the boundary.
  return DateTime(now.year, now.month, now.day + 1, dayStartHour);
}

/// Active tasks that cannot be completed until the next day: their series
/// counts from completion and was already completed today (T-710,
/// `Planner.pausedToday`). Empty until the inputs have arrived.
@Riverpod(keepAlive: true)
Set<String> pausedTaskIds(Ref ref) {
  final tasks = ref.watch(allTasksProvider).value;
  final settings = ref.watch(settingsProvider).value;
  final today = ref.watch(todayProvider).value;
  if (tasks == null || settings == null || today == null) return const {};
  return Planner.pausedToday(
    tasks,
    today: today,
    dayStartHour: settings.dayStartHour,
  );
}

/// Done tasks that cannot be taken back: older completions of a series
/// (T-713, `Series.olderCompletions`). Empty until the tasks have arrived.
@Riverpod(keepAlive: true)
Set<String> olderCompletionIds(Ref ref) {
  final tasks = ref.watch(allTasksProvider).value;
  if (tasks == null) return const {};
  return Series.olderCompletions(tasks);
}

/// The day the waiting of the tasks is processed up to (D24, ADR-26); null
/// before the first day rollover pass.
@Riverpod(keepAlive: true)
Stream<LocalDate?> agingAsOf(Ref ref) =>
    ref.watch(waitingRepositoryProvider).watchAgingAsOf();

/// The day rollover pass of turns by waiting (D24, ADR-26, T-1203): runs at
/// start, when the day changes and when the processed day goes back (a
/// restore), until [agingAsOfProvider] is today or later. The plan watches
/// it, so whatever needs the plan starts it.
@Riverpod(keepAlive: true)
Future<void> waitingPass(Ref ref) async {
  final today = ref.watch(todayProvider).value;
  final processed = ref.watch(agingAsOfProvider);
  if (today == null || !processed.hasValue) return;
  final asOf = processed.value;
  if (asOf != null && asOf >= today) return;
  await ref.read(waitingRepositoryProvider).rollover(today);
}

/// Whether the waiting of the tasks is processed up to [today] (D24): the
/// plan, and so the widget cache and the notifications, wait for it, so no
/// frame shows the order of a day that has passed.
bool _waitingReady(LocalDate? asOf, LocalDate today) =>
    asOf != null && asOf >= today;

/// The plan (ADR-1: derived, never stored). Recomputed when tasks, settings,
/// overrides or the day change; loading until all four have arrived and the
/// day rollover pass of turns by waiting has run for the day (D24).
@Riverpod(keepAlive: true)
AsyncValue<Plan> plan(Ref ref) {
  final tasks = ref.watch(allTasksProvider);
  final settings = ref.watch(settingsProvider);
  final overrides = ref.watch(dayOverridesProvider);
  final today = ref.watch(todayProvider);
  final pass = ref.watch(waitingPassProvider);
  final processed = ref.watch(agingAsOfProvider);

  // An input that failed after it had a value keeps that value.
  for (final AsyncValue<Object?> input in [
    tasks,
    settings,
    overrides,
    today,
    pass,
    processed,
  ]) {
    if (input.hasError && !input.hasValue) {
      return AsyncError(input.error!, input.stackTrace!);
    }
  }
  final allTasks = tasks.value;
  final currentSettings = settings.value;
  final currentOverrides = overrides.value;
  final currentDay = today.value;
  if (allTasks == null ||
      currentSettings == null ||
      currentOverrides == null ||
      currentDay == null ||
      !_waitingReady(processed.value, currentDay)) {
    return const AsyncLoading();
  }

  return AsyncData(
    const Planner().plan(
      activeTasks: [...allTasks.where((task) => !task.isDone)],
      settings: currentSettings,
      overrides: currentOverrides,
      today: currentDay,
      // Completions from today's list leave their slot empty (D3, D19).
      completedTodayWeight: Planner.completedTodayWeightOf(
        allTasks,
        today: currentDay,
        settings: currentSettings,
      ),
    ),
  );
}

/// The plan as it is seen outside the app (D2, D24): today as planned, each
/// later day as the app will show it on that day if nothing more is done
/// (`daysIfUntouched`), for eight days (the morning notification of the
/// seventh day may fall on the eighth plan day before the day start). The
/// home-screen widget and the morning notification take their days from it,
/// so the widget does not change when the app is opened on a new day.
/// Null while the plan is loading.
@Riverpod(keepAlive: true)
Plan? untouchedPlan(Ref ref) {
  final plan = ref.watch(planProvider).value;
  final tasks = ref.watch(allTasksProvider).value;
  final settings = ref.watch(settingsProvider).value;
  final overrides = ref.watch(dayOverridesProvider).value;
  if (plan == null || tasks == null || settings == null || overrides == null) {
    return null;
  }
  return plan.copyWith(
    days: daysIfUntouched(
      plan: plan,
      tasks: tasks,
      settings: settings,
      overrides: overrides,
      days: 8,
    ),
  );
}
